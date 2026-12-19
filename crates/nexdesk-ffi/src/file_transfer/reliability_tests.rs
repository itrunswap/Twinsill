use std::fs;

use nexdesk_files::TransferStore;
use tempfile::TempDir;

use super::{pipeline_tests::wait_phase, *};
use crate::rpc::test_pipe::{TestPeer, pair};

type TestResult = Result<(), Box<dyn std::error::Error>>;

#[tokio::test(start_paused = true)]
async fn stat_times_out_at_fifteen_seconds_but_commit_has_two_minutes() -> TestResult {
    let (context, _commands) = Context::new(None);
    let (pipe, _peer) = pair(2);
    for (request, seconds) in [
        (
            FileRequest::Stat {
                path: RelativePath(vec!["one".into()]),
            },
            15,
        ),
        (FileRequest::Commit { id: 2 }, 120),
    ] {
        let started = Instant::now();
        assert!(matches!(
            call(&context, &pipe, &request, Vec::new()).await,
            Err(TransferError::File(FileError::Timeout))
        ));
        assert_eq!(started.elapsed(), Duration::from_secs(seconds));
    }
    Ok(())
}

struct Fixture {
    context: Arc<Context>,
    v2: bool,
    peer: TestPeer,
    store: TransferStore,
    root: Root,
    local: TempDir,
    remote: TempDir,
}

impl Fixture {
    async fn new(v2: bool) -> Result<Self, FileError> {
        Self::with_target(v2, None).await
    }

    async fn with_target(v2: bool, target: Option<Target>) -> Result<Self, FileError> {
        let local = tempfile::tempdir()?;
        let remote = tempfile::tempdir()?;
        let root = Root::open(remote.path())?;
        let (context, _commands) = Context::new(target);
        let (pipe, peer) = pair(PIPELINE_DEPTH);
        context.set_test_file_profile(
            pipe,
            Capabilities::FILE_READ.with(Capabilities::FILE_WRITE),
            v2,
        );
        context
            .files
            .set_root(local.path().to_string_lossy().into_owned())
            .await?;
        Ok(Self {
            context,
            v2,
            peer,
            store: TransferStore::default(),
            root,
            local,
            remote,
        })
    }

    async fn delivery(entries: &[(String, Option<u64>)]) -> Result<Self, FileError> {
        let mut f = Self::new(true).await?;
        let (pipe, peer) = pair(PIPELINE_DEPTH);
        f.peer = peer;
        f.context.set_test_files(pipe, Capabilities::FILE_DROP);
        f.root = Root::open_inbox(f.remote.path().to_str().ok_or(FileError::Invalid)?)?;
        f.store.bind_delivery(entries)?;
        Ok(f)
    }

    async fn send_path(&self, name: &str) -> Result<u64, FileError> {
        self.context
            .files
            .upload_path(
                self.context.clone(),
                self.local.path().join(name).to_string_lossy().into_owned(),
                RelativePath::default(),
                Conflict::KeepBoth,
            )
            .await
    }

    async fn reconnect(&mut self, job: u64, grant: Capabilities) {
        let (pipe, peer) = pair(PIPELINE_DEPTH);
        self.peer = peer;
        wait_phase(&self.context, job, Phase::Reconnecting).await;
        self.context.set_test_files(pipe, grant);
    }

    fn start(&self, direction: Direction, names: &[&str]) -> Result<u64, FileError> {
        self.start_with(direction, names, Conflict::Skip)
    }

    fn start_with(
        &self,
        direction: Direction,
        names: &[&str],
        conflict: Conflict,
    ) -> Result<u64, FileError> {
        self.context.files.start(
            self.context.clone(),
            TransferSpec {
                direction,
                source: RelativePath::default(),
                destination: RelativePath::default(),
                items: names.iter().map(|name| (*name).to_owned()).collect(),
                conflict,
                replace_indices: None,
            },
        )
    }

    async fn respond(&mut self, packet: (u64, FileRequest, Vec<u8>)) -> Result<(), FileError> {
        let (id, request, bytes) = packet;
        if self
            .context
            .link()
            .is_some_and(|link| link.capabilities == Capabilities::FILE_DROP)
        {
            assert!(
                matches!(
                    request,
                    FileRequest::Directory {
                        conflict: Conflict::KeepBoth | Conflict::Skip,
                        ..
                    } | FileRequest::WriteOpen {
                        conflict: Conflict::KeepBoth | Conflict::Skip,
                        ..
                    } | FileRequest::WriteBlock { .. }
                        | FileRequest::Commit { .. }
                        | FileRequest::Cancel { id: 1.. }
                        | FileRequest::Suspend { id: 1.. }
                ),
                "unexpected delivery request: {request:?}"
            );
        }
        if !self.v2 {
            assert!(!matches!(
                request,
                FileRequest::Stat { .. } | FileRequest::Suspend { .. }
            ));
        }
        let (reply, data) = self.store.execute(&self.root, request, &bytes, || false)?;
        self.peer
            .respond(id, &Ok::<_, FileError>(reply), data)
            .await;
        Ok(())
    }

    async fn drive(&mut self, id: u64, phase: Phase) -> Result<Progress, FileError> {
        let context = self.context.clone();
        let done = wait_phase(&context, id, phase);
        tokio::pin!(done);
        loop {
            tokio::select! {
                status = &mut done => return Ok(status),
                packet = self.peer.request::<FileRequest>() => self.respond(packet).await?,
            }
        }
    }

    async fn next_read(&mut self) -> Result<(u64, FileRequest, Vec<u8>), FileError> {
        loop {
            let packet = self.peer.request::<FileRequest>().await;
            if matches!(packet.1, FileRequest::ReadBlock { .. }) {
                return Ok(packet);
            }
            self.respond(packet).await?;
        }
    }

    async fn next_commit(&mut self) -> Result<(u64, FileRequest, Vec<u8>), FileError> {
        loop {
            let packet = self.peer.request::<FileRequest>().await;
            if matches!(packet.1, FileRequest::Commit { .. }) {
                return Ok(packet);
            }
            self.respond(packet).await?;
        }
    }
}

pub(super) async fn verify_upload_after_history(
    target: Target,
    wait_for_history: impl FnOnce() -> TestResult,
) -> TestResult {
    let mut f = Fixture::with_target(true, Some(target.clone())).await?;
    fs::write(f.local.path().join("published.txt"), b"published")?;
    let id = f.start(Direction::Upload, &["published.txt"])?;
    f.drive(id, Phase::Complete).await?;
    wait_for_history()?;

    // A late failure or session teardown must not republish the terminal job.
    let files = &f.context.files;
    let job = files.jobs.lock().unwrap()[&id].clone();
    assert!(job.finish(Some(FileError::Io), Some(&target)).is_none());
    files.cancel_all();
    let status = &files.snapshot()[0];
    assert_eq!(status.phase, Phase::Complete);
    assert_eq!(status.error, None);
    assert_eq!(status.verified_files, 1);
    assert_eq!(
        fs::read(f.remote.path().join("published.txt"))?,
        b"published"
    );
    Ok(())
}

#[tokio::test]
async fn file_drop_upload_path_delivers_without_browsing_or_overwriting() -> TestResult {
    let mut f = Fixture::delivery(&[
        ("reports".into(), None),
        ("one.txt".into(), Some(3)),
        ("new.txt".into(), Some(4)),
    ])
    .await?;
    let local = f.local.path();
    let remote = f.remote.path().to_owned();
    fs::create_dir_all(local.join("reports").join("nested"))?;
    fs::write(local.join("reports").join("nested").join("data"), b"inside")?;
    fs::write(local.join("one.txt"), b"new")?;
    fs::write(local.join("new.txt"), b"more")?;
    fs::create_dir(remote.join("reports"))?;
    fs::write(remote.join("reports").join("keep"), b"untouched")?;
    fs::write(remote.join("one.txt"), b"old")?;
    let files = &f.context.files;
    let path = RelativePath(vec!["one.txt".into()]);
    let other = RelativePath(vec!["other".into()]);
    assert!(matches!(
        files
            .list(&f.context, true, RelativePath::default(), None)
            .await,
        Err(FileError::Denied)
    ));
    assert_eq!(
        files
            .target_conflicts(&f.context, true, RelativePath::default(), path.0.clone())
            .await,
        Err(FileError::Denied)
    );
    assert_eq!(
        files
            .create_directory(&f.context, true, other.clone(), Conflict::KeepBoth)
            .await,
        Err(FileError::Denied)
    );
    assert_eq!(
        files
            .rename_remote(&f.context, path.clone(), other.clone())
            .await,
        Err(FileError::Denied)
    );
    assert_eq!(
        files.delete_remote(&f.context, path).await,
        Err(FileError::Denied)
    );
    assert_eq!(
        f.start(Direction::Download, &["one.txt"]),
        Err(FileError::Denied)
    );
    assert_eq!(
        f.start(Direction::Upload, &["one.txt"]),
        Err(FileError::Denied)
    );
    for (destination, conflict) in [
        (other, Conflict::KeepBoth),
        (RelativePath::default(), Conflict::Replace),
    ] {
        assert_eq!(
            files
                .upload_path(
                    f.context.clone(),
                    local.join("one.txt").to_string_lossy().into_owned(),
                    destination,
                    conflict
                )
                .await,
            Err(FileError::Denied)
        );
    }
    assert!(f.peer.requests.try_recv().is_err());

    for name in ["reports", "one.txt", "new.txt"] {
        let job = f.send_path(name).await?;
        let status = f.drive(job, Phase::Complete).await?;
        assert_eq!(status.verified_files, 1);
        if name == "one.txt" {
            assert_eq!(status.label, "one (2).txt");
        }
    }
    assert_eq!(fs::read(remote.join("reports").join("keep"))?, b"untouched");
    assert_eq!(
        fs::read(remote.join("reports (2)").join("nested").join("data"))?,
        b"inside"
    );
    assert_eq!(fs::read(remote.join("one.txt"))?, b"old");
    assert_eq!(fs::read(remote.join("one (2).txt"))?, b"new");
    assert_eq!(fs::read(remote.join("new.txt"))?, b"more");
    assert_eq!(fs::read_dir(remote)?.count(), 5);
    Ok(())
}

#[tokio::test]
async fn file_drop_resumes_at_verified_offset_and_recovers_a_lost_publish_ack() -> TestResult {
    let data = vec![35; BLOCK + 17];
    let manifest = [("one".into(), Some(data.len() as u64))];
    let mut f = Fixture::delivery(&manifest).await?;
    fs::write(f.local.path().join("one"), &data)?;
    let job = f.send_path("one").await?;
    let open = f.peer.request::<FileRequest>().await;
    let FileRequest::WriteOpen { id, .. } = open.1 else {
        panic!("expected write open")
    };
    f.respond(open).await?;
    let (_, block, bytes) = f.peer.request::<FileRequest>().await;
    assert!(matches!(block, FileRequest::WriteBlock { offset: 0, .. }));
    f.store.execute(&f.root, block, &bytes, || false)?;
    f.reconnect(job, Capabilities::FILE_DROP).await;
    f.store.bind_delivery(&manifest)?;
    let open = f.peer.request::<FileRequest>().await;
    assert!(matches!(open.1, FileRequest::WriteOpen {id: same, ..} if same == id));
    f.respond(open).await?;
    let block = f.peer.request::<FileRequest>().await;
    assert!(matches!(block.1, FileRequest::WriteBlock {offset, ..} if offset == BLOCK as u64));
    f.respond(block).await?;
    let (_, commit, bytes) = f.next_commit().await?;
    f.store.execute(&f.root, commit, &bytes, || false)?;
    f.reconnect(job, Capabilities::FILE_DROP).await;
    f.store.bind_delivery(&manifest)?;
    let done = f.drive(job, Phase::Complete).await?;
    assert_eq!((done.verified_files, done.bytes), (1, data.len() as u64));
    assert_eq!(fs::read_dir(f.remote.path())?.count(), 1);
    assert_eq!(fs::read(f.remote.path().join("one"))?, data);
    Ok(())
}

#[tokio::test]
async fn file_drop_retry_reopens_the_same_claim_after_cancel() -> TestResult {
    let mut f = Fixture::delivery(&[("one".into(), Some(3))]).await?;
    fs::write(f.local.path().join("one"), b"new")?;
    let job = f.send_path("one").await?;
    let open = f.peer.request::<FileRequest>().await;
    let FileRequest::WriteOpen { id, .. } = open.1 else {
        panic!("expected write open")
    };
    f.respond(open).await?;
    let (_, block, _) = f.peer.request::<FileRequest>().await;
    assert!(matches!(block, FileRequest::WriteBlock { .. }));
    f.context.files.control(job, Control::Cancel)?;
    let cancel = f.peer.request::<FileRequest>().await;
    assert!(matches!(cancel.1, FileRequest::Cancel { id: same } if same == id));
    f.respond(cancel).await?;
    wait_phase(&f.context, job, Phase::Canceled).await;
    assert_eq!(fs::read_dir(f.remote.path())?.count(), 0);
    let retry = f.context.files.retry(f.context.clone(), job)?;
    let open = f.peer.request::<FileRequest>().await;
    assert!(matches!(open.1, FileRequest::WriteOpen { id: same, .. } if same == id));
    f.respond(open).await?;
    let done = f.drive(retry, Phase::Complete).await?;
    assert_eq!((done.verified_files, done.bytes), (1, 3));
    assert_eq!(fs::read(f.remote.path().join("one"))?, b"new");
    Ok(())
}

#[tokio::test]
async fn file_drop_never_reopens_or_cancels_a_writer_on_the_manager_link() -> TestResult {
    let mut f = Fixture::delivery(&[("one".into(), Some(3))]).await?;
    fs::write(f.local.path().join("one"), b"new")?;
    let job = f.send_path("one").await?;
    let (_, open, _) = f.peer.request::<FileRequest>().await;
    assert!(matches!(open, FileRequest::WriteOpen { .. }));
    f.reconnect(job, Capabilities::FILE_WRITE).await;
    assert_eq!(
        wait_phase(&f.context, job, Phase::Failed).await.error,
        Some(FileError::Denied)
    );
    assert!(f.peer.requests.try_recv().is_err());
    Ok(())
}

#[tokio::test]
async fn file_drop_retries_only_under_the_original_grant_and_delivery_claim() -> TestResult {
    let mut f = Fixture::delivery(&[("folder".into(), None)]).await?;
    fs::create_dir(f.local.path().join("folder"))?;
    let job = f.send_path("folder").await?;
    let (_, request, bytes) = f.peer.request::<FileRequest>().await;
    let FileRequest::Directory { id, .. } = request else {
        panic!("expected directory")
    };
    f.store.execute(&f.root, request, &bytes, || false)?;
    // A desktop file manager grants write access, but targets another root.
    f.reconnect(job, Capabilities::FILE_WRITE).await;
    assert_eq!(
        wait_phase(&f.context, job, Phase::Failed).await.error,
        Some(FileError::Denied)
    );
    assert_eq!(
        f.context.files.retry(f.context.clone(), job),
        Err(FileError::Denied)
    );
    assert!(f.peer.requests.try_recv().is_err());

    let (pipe, peer) = pair(PIPELINE_DEPTH);
    f.peer = peer;
    f.context.set_test_files(pipe, Capabilities::FILE_DROP);
    let retry = f.context.files.retry(f.context.clone(), job)?;
    let packet = f.peer.request::<FileRequest>().await;
    assert!(matches!(packet.1, FileRequest::Directory {id: same, ..} if same == id));
    f.respond(packet).await?;
    wait_phase(&f.context, retry, Phase::Complete).await;
    assert!(f.remote.path().join("folder").is_dir());
    assert_eq!(fs::read_dir(f.remote.path())?.count(), 1);
    Ok(())
}

#[tokio::test]
async fn late_cancel_accounts_for_replaced_file_from_either_ack_and_stops_before_next() -> TestResult
{
    for (commit_first, batch) in [(false, false), (true, false), (false, true)] {
        let mut f = Fixture::new(true).await?;
        fs::write(f.local.path().join("first"), b"new")?;
        fs::write(f.local.path().join("second"), b"next")?;
        fs::write(f.remote.path().join("first"), b"original")?;
        let names: &[&str] = if batch {
            &["first", "second"]
        } else {
            &["first"]
        };
        let job = f.start_with(Direction::Upload, names, Conflict::Replace)?;
        let (seq, commit, bytes) = f.next_commit().await?;
        let (ack, data) = f.store.execute(&f.root, commit, &bytes, || false)?;
        assert_eq!(fs::read(f.remote.path().join("first"))?, b"new");
        f.context.files.control(job, Control::Cancel)?;
        let cancel = f.peer.request::<FileRequest>().await;
        assert!(matches!(cancel.1, FileRequest::Cancel { id: 1.. }));
        // Withhold the other response entirely.
        if commit_first {
            f.peer.respond(seq, &Ok::<_, FileError>(ack), data).await;
        } else {
            f.respond(cancel).await?;
        }
        let phase = if batch {
            Phase::Canceled
        } else {
            Phase::Complete
        };
        let status = wait_phase(&f.context, job, phase).await;
        assert_eq!(
            (status.completed, status.verified_files, status.bytes),
            (1, 1, 3)
        );
        assert!(!f.remote.path().join("second").exists());
        assert!(!f.context.files.has_pending_cancels());
        assert!(f.peer.requests.try_recv().is_err());
    }
    Ok(())
}

#[tokio::test]
async fn cancel_before_publish_preserves_original_and_cleans_staging() -> TestResult {
    for submitted in [false, true] {
        let mut f = Fixture::new(true).await?;
        fs::write(f.local.path().join("one"), b"new")?;
        fs::write(f.remote.path().join("one"), b"original")?;
        let job = f.start_with(Direction::Upload, &["one"], Conflict::Replace)?;
        if submitted {
            let _unpublished = f.next_commit().await?;
        } else {
            let open = f.peer.request::<FileRequest>().await;
            f.respond(open).await?;
            let (_, block, _) = f.peer.request::<FileRequest>().await;
            assert!(matches!(block, FileRequest::WriteBlock { .. }));
        }
        f.context.files.control(job, Control::Cancel)?;
        let cancel = f.peer.request::<FileRequest>().await;
        assert!(matches!(cancel.1, FileRequest::Cancel { id: 1.. }));
        f.respond(cancel).await?;
        let status = wait_phase(&f.context, job, Phase::Canceled).await;
        assert_eq!((status.completed, status.verified_files), (0, 0));
        assert_eq!(fs::read(f.remote.path().join("one"))?, b"original");
        assert_eq!(fs::read_dir(f.remote.path())?.count(), 1);
    }
    Ok(())
}

#[tokio::test]
async fn lost_or_legacy_commit_confirmation_never_claims_canceled() -> TestResult {
    for v2 in [false, true] {
        let mut f = Fixture::new(v2).await?;
        fs::write(f.local.path().join("one"), b"new")?;
        let job = f.start(Direction::Upload, &["one"])?;
        let (_, request, data) = f.next_commit().await?;
        f.store.execute(&f.root, request, &data, || false)?;
        f.context.files.control(job, Control::Cancel)?;
        let (seq, request, _) = f.peer.request::<FileRequest>().await;
        let FileRequest::Cancel { id } = request else {
            return Err(FileError::Invalid.into());
        };
        if v2 {
            let (_pipe, peer) = pair(PIPELINE_DEPTH);
            f.peer = peer;
        } else {
            f.peer
                .respond(seq, &Ok::<_, FileError>(FileReply::Canceled), vec![])
                .await;
            tokio::time::pause();
            tokio::time::advance(Duration::from_secs(3)).await;
            tokio::time::resume();
        }
        let status = wait_phase(&f.context, job, Phase::Failed).await;
        assert_eq!(serde_json::to_value(&status)?["commit_unconfirmed"], true);
        assert!(matches!(
            status.error,
            Some(FileError::Timeout | FileError::Disconnected)
        ));
        assert!(
            f.context
                .files
                .pending_cancels
                .lock()
                .is_ok_and(|ids| ids.contains(&id))
        );
        let (pipe, peer) = pair(PIPELINE_DEPTH);
        f.peer = peer;
        f.context.set_test_files(pipe, Capabilities::FILE_WRITE);
        let retry = f.peer.request::<FileRequest>().await;
        assert!(matches!(retry.1, FileRequest::Cancel { id: pending } if pending == id));
        f.respond(retry).await?;
        f.context
            .files
            .flush_pending_cancels_on_link(&f.context)
            .await?;
        assert!(!f.context.files.has_pending_cancels());
    }
    Ok(())
}

#[tokio::test]
async fn legacy_cancel_ack_cannot_override_a_late_success() -> TestResult {
    let mut f = Fixture::new(false).await?;
    fs::write(f.local.path().join("one"), b"abc")?;
    let job = f.start(Direction::Upload, &["one"])?;
    let commit = f.next_commit().await?;
    let (ack, bytes) = f.store.execute(&f.root, commit.1, &commit.2, || false)?;
    f.context.files.control(job, Control::Cancel)?;
    let (serial, request, _) = f.peer.request::<FileRequest>().await;
    assert!(matches!(request, FileRequest::Cancel { .. }));
    f.peer
        .respond(serial, &Ok::<_, FileError>(FileReply::Canceled), vec![])
        .await;
    tokio::task::yield_now().await;
    f.peer
        .respond(commit.0, &Ok::<_, FileError>(ack), bytes)
        .await;
    assert_eq!(
        wait_phase(&f.context, job, Phase::Complete)
            .await
            .verified_files,
        1
    );
    Ok(())
}

#[tokio::test]
async fn broken_link_after_publish_replays_same_id_or_reports_uncertainty() -> TestResult {
    for cancel in [false, true] {
        let mut f = Fixture::new(true).await?;
        fs::write(f.local.path().join("one"), b"abc")?;
        let job = f.start_with(Direction::Upload, &["one"], Conflict::KeepBoth)?;
        let (_, request, data) = f.next_commit().await?;
        f.store.execute(&f.root, request, &data, || false)?;
        let (pipe, peer) = pair(PIPELINE_DEPTH);
        f.peer = peer;
        wait_phase(&f.context, job, Phase::Reconnecting).await;
        if cancel {
            f.context.files.control(job, Control::Cancel)?;
            let status = wait_phase(&f.context, job, Phase::Failed).await;
            assert_eq!(status.error, Some(FileError::Disconnected));
            assert!(f.context.files.has_pending_cancels());
        } else {
            f.context.set_test_files(pipe, Capabilities::FILE_WRITE);
            let status = f.drive(job, Phase::Complete).await?;
            assert_eq!(status.verified_files, 1);
        }
        assert_eq!(fs::read_dir(f.remote.path())?.count(), 1);
        assert_eq!(fs::read(f.remote.path().join("one"))?, b"abc");
    }
    Ok(())
}

#[tokio::test]
async fn cancel_during_suspend_does_not_wait_for_a_missing_reply() -> TestResult {
    let mut f = Fixture::new(true).await?;
    fs::write(f.local.path().join("one"), b"content")?;
    let job = f.start(Direction::Upload, &["one"])?;
    let open = f.peer.request::<FileRequest>().await;
    f.context.files.control(job, Control::Pause)?;
    f.respond(open).await?;
    let (_, suspend, _) = f.peer.request::<FileRequest>().await;
    assert!(matches!(suspend, FileRequest::Suspend { .. }));
    f.context.files.control(job, Control::Cancel)?;
    let cancel = f.peer.request::<FileRequest>().await;
    assert!(matches!(cancel.1, FileRequest::Cancel { .. }));
    f.respond(cancel).await?;
    wait_phase(&f.context, job, Phase::Canceled).await;
    assert_eq!(fs::read_dir(f.remote.path())?.count(), 0);
    Ok(())
}

#[tokio::test]
async fn published_download_wins_over_cancellation_before_worker_returns() -> TestResult {
    let mut f = Fixture::new(true).await?;
    fs::write(f.remote.path().join("one"), b"new")?;
    fs::write(f.local.path().join("one"), b"old")?;
    f.context.files.cancel_after_publish.store(true, Relaxed);
    let job = f.start_with(Direction::Download, &["one"], Conflict::Replace)?;
    let status = f.drive(job, Phase::Complete).await?;
    assert_eq!(
        (status.completed, status.verified_files, status.bytes),
        (1, 1, 3)
    );
    assert_eq!(fs::read(f.local.path().join("one"))?, b"new");
    assert!(!f.context.files.cancel_after_publish.load(Relaxed));
    Ok(())
}

#[tokio::test]
async fn keep_both_publishes_the_actual_name_in_snapshot_and_history() -> TestResult {
    for direction in [Direction::Upload, Direction::Download] {
        let mut f = Fixture::new(true).await?;
        let (from, to) = if direction.is_download() {
            (f.remote.path(), f.local.path().to_owned())
        } else {
            (f.local.path(), f.remote.path().to_owned())
        };
        fs::write(from.join("data.txt"), b"new")?;
        fs::write(to.join("data.txt"), b"old")?;
        let id = f.start_with(direction, &["data.txt"], Conflict::KeepBoth)?;
        let status = f.drive(id, Phase::Complete).await?;
        assert_eq!(status.label, "data (2).txt");
        assert_eq!(fs::read(to.join(&status.label))?, b"new");
        assert_eq!(fs::read(to.join("data.txt"))?, b"old");
        let target = Target::Lan("127.0.0.1:53980".parse()?);
        let jobs = f.context.files.jobs.lock().map_err(|_| FileError::Io)?;
        let record = jobs[&id].history_record(&status, &target, status.outcome(None).1);
        let db = Store::open_in_memory()?;
        db.append_transfer_history(&record)?;
        assert_eq!(
            db.list_transfer_history(None, 1)?[0].record.file_name,
            "data (2).txt"
        );
    }
    Ok(())
}

#[tokio::test]
async fn cancel_in_flight_stat_and_legacy_page_releases_gate_immediately() -> TestResult {
    for v2 in [true, false] {
        let mut f = Fixture::new(v2).await?;
        let id = f.start(Direction::Download, &["missing"])?;
        let (_, request, _) = f.peer.request::<FileRequest>().await;
        assert!(matches!(
            (v2, request),
            (true, FileRequest::Stat { .. }) | (false, FileRequest::List { .. })
        ));
        f.context.files.control(id, Control::Cancel)?;
        let status = tokio::time::timeout(
            Duration::from_millis(500),
            wait_phase(&f.context, id, Phase::Canceled),
        )
        .await?;
        assert_eq!(status.error, Some(FileError::Canceled));
        assert_eq!(f.context.files.gate.available_permits(), 1);
    }
    Ok(())
}

#[tokio::test]
async fn reconnect_without_new_upload_cleans_staging_before_directory_rename() -> TestResult {
    let mut f = Fixture::new(true).await?;
    fs::create_dir(f.remote.path().join("before"))?;
    fs::write(f.local.path().join("one"), b"content")?;
    let job = f.start(Direction::Upload, &["one"])?;
    let open = f.peer.request::<FileRequest>().await;
    f.respond(open).await?;
    let (_, block, _) = f.peer.request::<FileRequest>().await;
    assert!(matches!(block, FileRequest::WriteBlock { .. }));
    let (pipe, peer) = pair(PIPELINE_DEPTH);
    f.peer = peer;
    wait_phase(&f.context, job, Phase::Reconnecting).await;
    f.context.files.control(job, Control::Cancel)?;
    wait_phase(&f.context, job, Phase::Canceled).await;
    f.context.set_test_files(pipe, Capabilities::FILE_WRITE);
    let cleanup = f.peer.request::<FileRequest>().await;
    assert!(matches!(cleanup.1, FileRequest::Cancel { id: 1.. }));
    let context = f.context.clone();
    let rename = tokio::spawn(async move {
        context
            .files
            .rename_remote(
                &context,
                RelativePath(vec!["before".into()]),
                RelativePath(vec!["after".into()]),
            )
            .await
    });
    tokio::task::yield_now().await;
    assert!(f.peer.requests.try_recv().is_err());
    f.respond(cleanup).await?;
    assert_eq!(fs::read_dir(f.remote.path())?.count(), 1);
    let request = f.peer.request::<FileRequest>().await;
    assert!(matches!(request.1, FileRequest::Rename { .. }));
    f.respond(request).await?;
    rename.await??;
    assert!(f.remote.path().join("after").is_dir());
    assert!(!f.context.files.has_pending_cancels());
    Ok(())
}

#[tokio::test]
async fn selected_file_round_trips_in_large_parents_but_a_large_subtree_is_rejected() -> TestResult
{
    let mut f = Fixture::new(true).await?;
    let name = "z-last.bin";
    for dir in [f.local.path(), f.remote.path()] {
        for i in 0..MAX_ITEMS {
            fs::write(dir.join(format!("f{i:04}")), [])?;
        }
    }
    let local = f.local.path().join(name);
    fs::write(&local, b"ok")?;
    let upload = f.start(Direction::Upload, &[name])?;
    let status = f.drive(upload, Phase::Complete).await?;
    assert_eq!((status.items, status.bytes, status.skipped), (1, 2, 0));
    assert_eq!(fs::read(f.remote.path().join(name))?, b"ok");
    fs::remove_file(&local)?;
    let download = f.start(Direction::Download, &[name])?;
    let packet = f.peer.request::<FileRequest>().await;
    assert!(matches!(&packet.1, FileRequest::Stat { path } if path.0 == [name]));
    f.respond(packet).await?;
    let status = f.drive(download, Phase::Complete).await?;
    assert_eq!(
        (status.items, status.bytes, status.verified_files),
        (1, 2, 1)
    );
    assert_eq!(fs::read(&local)?, b"ok");

    fs::create_dir(f.remote.path().join("dest"))?;
    let picked = f
        .context
        .files
        .upload_path(
            f.context.clone(),
            local.to_string_lossy().into_owned(),
            RelativePath(vec!["dest".into()]),
            Conflict::Skip,
        )
        .await?;
    let status = f.drive(picked, Phase::Complete).await?;
    assert_eq!((status.items, status.bytes), (1, 2));
    assert_eq!(fs::read(f.remote.path().join("dest").join(name))?, b"ok");

    // upload_path pins the selected folder's parent, independent of the browser root.
    let id = f
        .context
        .files
        .upload_path(
            f.context.clone(),
            f.local.path().to_string_lossy().into_owned(),
            RelativePath(vec!["dest".into()]),
            Conflict::Skip,
        )
        .await?;
    let status = wait_phase(&f.context, id, Phase::Failed).await;
    assert_eq!(status.error, Some(FileError::Limit));
    assert!(f.peer.requests.try_recv().is_err());
    Ok(())
}

#[tokio::test]
async fn legacy_listing_only_counts_selected_entries_even_on_page_65() -> TestResult {
    let mut f = Fixture::new(false).await?;
    #[cfg(windows)]
    fs::write(f.remote.path().join(format!("{}.txt", "界".repeat(86))), [])?;
    for i in 0..MAX_ITEMS {
        fs::write(f.remote.path().join(format!("f{i:04}")), [])?;
    }
    fs::write(f.remote.path().join("z"), b"ok")?;
    let id = f.start(Direction::Download, &["z"])?;
    for _ in 0..=MAX_ITEMS / 64 {
        let packet = f.peer.request::<FileRequest>().await;
        assert!(matches!(packet.1, FileRequest::List { .. }));
        f.respond(packet).await?;
    }
    let status = f.drive(id, Phase::Complete).await?;
    assert_eq!((status.items, status.bytes), (1, 2));
    assert_eq!(status.outcome(None), (Phase::Complete, "complete"));
    assert!(serde_json::to_value(&status)?.get("omitted").is_none());
    assert_eq!(fs::read(f.local.path().join("z"))?, b"ok");
    Ok(())
}

#[tokio::test]
async fn queued_cancel_finishes_while_another_job_is_paused_and_the_gate_is_busy() -> TestResult {
    let f = Fixture::new(true).await?;
    let gate = f.context.files.gate.clone().acquire_owned().await?;
    let a = f.start(Direction::Upload, &["a"])?;
    f.context.files.control(a, Control::Pause)?;
    wait_phase(&f.context, a, Phase::Paused).await;
    let b = f.start(Direction::Upload, &["b"])?;
    tokio::task::yield_now().await;
    f.context.files.control(b, Control::Cancel)?;
    let canceled = tokio::time::timeout(
        Duration::from_secs(1),
        wait_phase(&f.context, b, Phase::Canceled),
    )
    .await?;
    assert_eq!(canceled.error, Some(FileError::Canceled));
    assert!(canceled.started.is_none());
    assert!(f.context.files.busy());
    f.context.files.control(a, Control::Cancel)?;
    wait_phase(&f.context, a, Phase::Canceled).await;
    assert!(!f.context.files.busy());
    drop(gate);
    Ok(())
}

#[tokio::test]
async fn reconnect_cleans_the_previous_writer_before_opening_another_upload() -> TestResult {
    let mut f = Fixture::new(true).await?;
    fs::write(f.local.path().join("a"), b"first")?;
    fs::write(f.local.path().join("b"), b"second")?;
    let a = f.start(Direction::Upload, &["a"])?;
    let open = f.peer.request::<FileRequest>().await;
    let FileRequest::WriteOpen { id: writer, .. } = open.1 else {
        return Err(FileError::Invalid.into());
    };
    f.respond(open).await?;
    let (_, request, bytes) = f.peer.request::<FileRequest>().await;
    assert!(matches!(request, FileRequest::WriteBlock { .. }));
    f.store.execute(&f.root, request, &bytes, || false)?;
    let (pipe, peer) = pair(PIPELINE_DEPTH);
    f.peer = peer; // Drop the link before acknowledging the block.
    wait_phase(&f.context, a, Phase::Reconnecting).await;
    f.context.files.control(a, Control::Cancel)?;
    wait_phase(&f.context, a, Phase::Canceled).await;
    f.context.files.clear_finished(false)?;
    assert_eq!(fs::read_dir(f.remote.path())?.count(), 1);

    f.context.set_test_files(pipe, Capabilities::FILE_WRITE);
    let b = f.start(Direction::Upload, &["b"])?;
    // A second disconnect during cleanup must not lose the pending ID.
    let cancel = f.peer.request::<FileRequest>().await;
    assert!(matches!(cancel.1, FileRequest::Cancel { id } if id == writer));
    let (pipe, peer) = pair(PIPELINE_DEPTH);
    f.peer = peer;
    wait_phase(&f.context, b, Phase::Reconnecting).await;
    f.context.set_test_files(pipe, Capabilities::FILE_WRITE);
    let retry = f.peer.request::<FileRequest>().await;
    assert!(matches!(retry.1, FileRequest::Cancel { id } if id == writer));
    f.respond(retry).await?;
    assert_eq!(fs::read_dir(f.remote.path())?.count(), 0);
    let status = f.drive(b, Phase::Complete).await?;
    assert_eq!(status.error, None);
    assert_eq!(fs::read(f.remote.path().join("b"))?, b"second");
    assert_eq!(fs::read_dir(f.remote.path())?.count(), 1);
    assert!(
        f.context
            .files
            .pending_cancels
            .lock()
            .is_ok_and(|ids| ids.is_empty())
    );
    Ok(())
}

#[tokio::test]
async fn suspended_upload_cleanup_requires_a_cancel_ack() -> TestResult {
    for timeout in [false, true] {
        let mut f = Fixture::new(true).await?;
        fs::write(f.local.path().join("a"), b"first")?;
        let a = f.start(Direction::Upload, &["a"])?;
        let open = f.peer.request::<FileRequest>().await;
        f.context.files.control(a, Control::Pause)?;
        f.respond(open).await?;
        f.drive(a, Phase::Paused).await?;
        f.context.files.control(a, Control::Cancel)?;
        let (seq, request, _) = f.peer.request::<FileRequest>().await;
        let FileRequest::Cancel { id: writer } = request else {
            return Err(FileError::Invalid.into());
        };
        if timeout {
            tokio::time::pause();
            tokio::time::advance(Duration::from_secs(3)).await;
            tokio::time::resume();
        } else {
            f.peer
                .respond(seq, &Ok::<_, FileError>(FileReply::Suspended), vec![])
                .await;
        }
        wait_phase(&f.context, a, Phase::Canceled).await;
        let b = f.start(Direction::Upload, &["a"])?;
        let retry = f.peer.request::<FileRequest>().await;
        assert!(matches!(retry.1, FileRequest::Cancel { id } if id == writer && id != 0));
        f.respond(retry).await?;
        assert_eq!(fs::read_dir(f.remote.path())?.count(), 0);
        f.drive(b, Phase::Complete).await?;
    }
    Ok(())
}

#[tokio::test]
async fn failed_cleanup_keeps_only_unacknowledged_writers_and_blocks_new_opens() -> TestResult {
    let mut f = Fixture::new(true).await?;
    fs::write(f.local.path().join("file"), b"ok")?;
    let pending = &f.context.files.pending_cancels;
    pending
        .lock()
        .map_err(|_| FileError::Io)?
        .extend([101, 102]);
    let first = f.start(Direction::Upload, &["file"])?;
    let (seq, request, _) = f.peer.request::<FileRequest>().await;
    assert!(matches!(request, FileRequest::Cancel { id: 101 }));
    f.peer
        .respond(seq, &Err::<FileReply, _>(FileError::Io), vec![])
        .await;
    let (seq, request, _) = f.peer.request::<FileRequest>().await;
    assert!(matches!(request, FileRequest::Cancel { id: 102 }));
    f.peer
        .respond(seq, &Ok::<_, FileError>(FileReply::Canceled), vec![])
        .await;
    let failed = wait_phase(&f.context, first, Phase::Failed).await;
    assert_eq!(failed.error, Some(FileError::Io));
    assert!(
        pending
            .lock()
            .is_ok_and(|ids| *ids == BTreeSet::from([101]))
    );
    assert!(f.peer.requests.try_recv().is_err());

    let retry = f.start(Direction::Upload, &["file"])?;
    let cancel = f.peer.request::<FileRequest>().await;
    assert!(matches!(cancel.1, FileRequest::Cancel { id: 101 }));
    f.respond(cancel).await?;
    f.drive(retry, Phase::Complete).await?;
    assert_eq!(fs::read(f.remote.path().join("file"))?, b"ok");
    Ok(())
}

#[tokio::test]
async fn cancellation_during_download_cleanup_wins_and_never_replays_reader_id() -> TestResult {
    let mut f = Fixture::new(true).await?;
    fs::write(f.remote.path().join("a"), b"first")?;
    let a = f.start(Direction::Download, &["a"])?;
    let (seq, _, _) = f.next_read().await?;
    f.peer
        .respond(seq, &Err::<FileReply, _>(FileError::Changed), vec![])
        .await;
    let (seq, request, _) = f.peer.request::<FileRequest>().await;
    assert!(matches!(request, FileRequest::Cancel { id: 0 }));
    f.context.files.control(a, Control::Cancel)?;
    f.peer
        .respond(seq, &Err::<FileReply, _>(FileError::Io), vec![])
        .await;
    let done = wait_phase(&f.context, a, Phase::Canceled).await;
    assert_eq!(done.error, Some(FileError::Canceled));
    assert!(
        f.context
            .files
            .pending_cancels
            .lock()
            .is_ok_and(|ids| ids.is_empty())
    );
    Ok(())
}

#[tokio::test]
async fn paused_upload_yields_to_local_edits_and_second_upload_then_resumes_at_ack() -> TestResult {
    check_upload_pause(true).await
}

#[tokio::test]
async fn legacy_pause_frees_the_writer_and_restarts_only_the_current_file() -> TestResult {
    check_upload_pause(false).await
}

async fn check_upload_pause(v2: bool) -> TestResult {
    let mut f = Fixture::new(v2).await?;
    let data = vec![7; (PIPELINE_DEPTH + 1) * BLOCK];
    fs::write(f.local.path().join("a"), &data)?;
    fs::write(f.local.path().join("before"), b"next")?;
    let a = f.start(Direction::Upload, &["a"])?;
    let packet = f.peer.request::<FileRequest>().await;
    let FileRequest::WriteOpen { id: original, .. } = packet.1 else {
        return Err(FileError::Invalid.into());
    };
    f.respond(packet).await?;
    let first = f.peer.request::<FileRequest>().await;
    assert!(matches!(first.1, FileRequest::WriteBlock { offset: 0, .. }));
    f.context.files.control(a, Control::Pause)?;
    f.respond(first).await?;
    let paused = f.drive(a, Phase::Paused).await?;
    assert!(paused.bytes > 0 && paused.bytes < data.len() as u64);
    fs::create_dir(f.local.path().join("folder"))?;
    let rename_folder = || FileRequest::Rename {
        from: RelativePath(vec!["folder".into()]),
        to: RelativePath(vec!["moved".into()]),
    };
    assert_eq!(
        f.context
            .files
            .modify_local(f.context.clone(), rename_folder())
            .await,
        Err(FileError::Busy)
    );
    assert!(f.local.path().join("folder").is_dir());
    f.context
        .files
        .modify_local(
            f.context.clone(),
            FileRequest::Rename {
                from: RelativePath(vec!["before".into()]),
                to: RelativePath(vec!["b".into()]),
            },
        )
        .await?;
    let b = f.start(Direction::Upload, &["b"])?;
    f.drive(b, Phase::Complete).await?;
    assert_eq!(fs::read(f.remote.path().join("b"))?, b"next");
    f.context
        .files
        .modify_local(
            f.context.clone(),
            FileRequest::Delete {
                path: RelativePath(vec!["b".into()]),
            },
        )
        .await?;
    f.context.files.control(a, Control::Resume)?;
    let reopen = f.peer.request::<FileRequest>().await;
    assert!(matches!(reopen.1, FileRequest::WriteOpen { id, .. } if id == original));
    f.respond(reopen).await?;
    let next = f.peer.request::<FileRequest>().await;
    let expected = if v2 { paused.bytes } else { 0 };
    assert!(matches!(next.1, FileRequest::WriteBlock { offset, .. } if offset == expected));
    f.respond(next).await?;
    f.drive(a, Phase::Complete).await?;
    f.context
        .files
        .modify_local(f.context.clone(), rename_folder())
        .await?;
    assert!(f.local.path().join("moved").is_dir());
    assert_eq!(fs::read(f.remote.path().join("a"))?, data);
    assert_eq!(fs::read_dir(f.remote.path())?.count(), 2);
    Ok(())
}

#[tokio::test]
async fn canceling_a_paused_download_does_not_close_the_next_reader() -> TestResult {
    let mut f = Fixture::new(true).await?;
    fs::write(
        f.remote.path().join("a"),
        vec![7; (PIPELINE_DEPTH + 1) * BLOCK],
    )?;
    fs::write(f.remote.path().join("b"), b"second")?;
    let a = f.start(Direction::Download, &["a"])?;
    let first = f.next_read().await?;
    f.context.files.control(a, Control::Pause)?;
    f.respond(first).await?;
    f.drive(a, Phase::Paused).await?;
    let b = f.start(Direction::Download, &["b"])?;
    let second = f.next_read().await?;
    f.context.files.control(a, Control::Cancel)?;
    wait_phase(&f.context, a, Phase::Canceled).await;
    assert!(f.peer.requests.try_recv().is_err());
    f.respond(second).await?;
    f.drive(b, Phase::Complete).await?;
    assert_eq!(fs::read(f.local.path().join("b"))?, b"second");
    assert_eq!(fs::read_dir(f.local.path())?.count(), 1);
    Ok(())
}

#[tokio::test]
async fn replacement_stays_scoped_to_confirmed_items_in_both_directions() -> TestResult {
    for direction in [Direction::Upload, Direction::Download] {
        let mut f = Fixture::new(true).await?;
        let (from, to) = if direction.is_download() {
            (f.remote.path().to_owned(), f.local.path().to_owned())
        } else {
            (f.local.path().to_owned(), f.remote.path().to_owned())
        };
        fs::write(from.join("one"), b"new")?;
        fs::write(from.join("two"), b"next")?;
        fs::write(to.join("one"), b"old")?;
        let context = f.context.clone();
        let names = vec!["one".to_owned(), "two".to_owned()];
        let check = context.files.target_conflicts(
            &context,
            !direction.is_download(),
            RelativePath::default(),
            names.clone(),
        );
        let serve = async {
            if !direction.is_download() {
                for _ in 0..2 {
                    let packet = f.peer.request::<FileRequest>().await;
                    assert!(matches!(packet.1, FileRequest::Stat { .. }));
                    let seq = packet.0;
                    if let Err(error) = f.respond(packet).await {
                        f.peer
                            .respond(seq, &Err::<FileReply, _>(error), vec![])
                            .await;
                    }
                }
            }
            Ok::<(), FileError>(())
        };
        let (indices, ()) = tokio::try_join!(check, serve)?;
        assert_eq!(indices, Some(vec![0]));
        fs::write(to.join("two"), b"created during confirmation")?;
        let id = context.files.start(
            context.clone(),
            TransferSpec {
                direction,
                source: RelativePath::default(),
                destination: RelativePath::default(),
                items: names,
                conflict: Conflict::Replace,
                replace_indices: indices.map(|v| v.into_iter().collect()),
            },
        )?;
        f.drive(id, Phase::Complete).await?;
        assert_eq!(fs::read(to.join("one"))?, b"new");
        assert_eq!(fs::read(to.join("two"))?, b"created during confirmation");
        assert_eq!(fs::read(to.join("two (2)"))?, b"next");
    }
    let mut old = Fixture::new(false).await?;
    assert_eq!(
        old.context
            .files
            .target_conflicts(
                &old.context,
                true,
                RelativePath::default(),
                vec!["one".into()]
            )
            .await?,
        None
    );
    assert!(old.peer.requests.try_recv().is_err());
    Ok(())
}

#[tokio::test]
async fn conflict_skip_is_terminal_and_distinct_from_verified_empty_files() -> TestResult {
    for direction in [Direction::Upload, Direction::Download] {
        let mut f = Fixture::new(true).await?;
        let (from, to) = if direction.is_download() {
            (f.remote.path().to_owned(), f.local.path().to_owned())
        } else {
            (f.local.path().to_owned(), f.remote.path().to_owned())
        };
        fs::write(from.join("one"), b"new")?;
        fs::write(to.join("one"), b"old")?;
        let id = f.start(direction, &["one"])?;
        let status = f.drive(id, Phase::Skipped).await?;
        assert_eq!((status.items, status.completed, status.skipped), (1, 0, 1));
        assert_eq!((status.bytes, status.verified_files), (0, 0));
        assert_eq!(status.outcome(None), (Phase::Skipped, "skipped"));
        let json = serde_json::to_value(&status)?;
        assert_eq!(json["phase"], "skipped");
        assert_eq!(json["skipped"], 1);
        assert!(!f.context.files.busy());

        fs::write(from.join("empty"), [])?;
        let id = f.start(direction, &["one", "empty"])?;
        let status = f.drive(id, Phase::Complete).await?;
        assert_eq!((status.items, status.completed, status.skipped), (2, 1, 1));
        assert_eq!((status.bytes, status.verified_files), (0, 1));
        assert_eq!(status.outcome(None), (Phase::Complete, "partial"));
        assert_eq!(fs::read(to.join("one"))?, b"old");
        assert_eq!(fs::metadata(to.join("empty"))?.len(), 0);
        f.context.files.clear_finished(true)?;
        assert!(f.context.files.snapshot().is_empty());
    }
    Ok(())
}

#[tokio::test]
async fn skipped_directory_counts_its_descendants_without_writing_them() -> TestResult {
    let mut f = Fixture::new(true).await?;
    for root in [f.local.path(), f.remote.path()] {
        fs::create_dir(root.join("same"))?;
    }
    fs::write(f.local.path().join("same/child"), b"ok")?;
    let id = f.start(Direction::Upload, &["same"])?;
    let status = f.drive(id, Phase::Skipped).await?;
    assert_eq!((status.items, status.completed, status.skipped), (2, 0, 2));
    assert!(!f.remote.path().join("same/child").exists());
    Ok(())
}

#[tokio::test]
async fn rejected_commit_releases_its_writer_before_following_uploads() -> TestResult {
    for error in [FileError::Limit, FileError::Io, FileError::Changed] {
        let mut f = Fixture::new(true).await?;
        for name in ["a", "b", "c", "d"] {
            fs::write(f.local.path().join(name), name)?;
        }
        let a = f.start(Direction::Upload, &["a"])?;
        let _delayed = f.next_commit().await?;
        f.context.files.control(a, Control::Cancel)?;
        f.drive(a, Phase::Canceled).await?;

        // Simulate a host that rejected Commit before taking B's writer.
        let b = f.start(Direction::Upload, &["b"])?;
        let (seq, FileRequest::Commit { id }, _) = f.next_commit().await? else {
            return Err(FileError::Invalid.into());
        };
        f.peer
            .respond(seq, &Err::<FileReply, _>(error), vec![])
            .await;
        let cleanup = f.peer.request::<FileRequest>().await;
        assert!(matches!(cleanup.1, FileRequest::Cancel { id: old } if old == id));
        f.respond(cleanup).await?;
        let failed = wait_phase(&f.context, b, Phase::Failed).await;
        assert_eq!(failed.error, Some(error));
        assert!(!failed.commit_unconfirmed);
        assert!(!f.context.files.has_pending_cancels());
        assert_eq!(fs::read_dir(f.remote.path())?.count(), 0);

        let again = f.context.files.retry(f.context.clone(), b)?;
        f.drive(again, Phase::Complete).await?;
        for name in ["c", "d"] {
            let job = f.start(Direction::Upload, &[name])?;
            f.drive(job, Phase::Complete).await?;
        }
        for name in ["b", "c", "d"] {
            assert_eq!(fs::read_to_string(f.remote.path().join(name))?, name);
        }
        assert_eq!(fs::read_dir(f.remote.path())?.count(), 3);
        assert!(!f.context.files.has_pending_cancels());
    }
    Ok(())
}

#[tokio::test]
async fn retry_keeps_user_edits_and_reuses_the_published_directory() -> TestResult {
    for policy in [Conflict::KeepBoth, Conflict::Replace] {
        for folder in [false, true] {
            let mut f = Fixture::new(true).await?;
            let mut source = f.local.path().to_owned();
            let mut target = f.remote.path().to_owned();
            let names: &[&str] = if folder {
                source.push("reports");
                fs::create_dir(&source)?;
                fs::create_dir(target.join("reports"))?;
                target.push(if policy == Conflict::KeepBoth {
                    "reports (2)"
                } else {
                    "reports"
                });
                &["reports"]
            } else {
                &["first.txt", "second.txt"]
            };
            fs::write(source.join("first.txt"), b"abc")?;
            fs::write(source.join("second.txt"), b"next")?;
            let id = f.start_with(Direction::Upload, names, policy)?;
            let (_, request, data) = f.next_commit().await?;
            f.store.execute(&f.root, request, &data, || false)?;
            f.context.files.control(id, Control::Cancel)?;
            let cancel = f.peer.request::<FileRequest>().await;
            f.respond(cancel).await?;
            let stopped = wait_phase(&f.context, id, Phase::Canceled).await;
            assert_eq!(stopped.verified_files, 1);
            assert_eq!(fs::read(target.join("first.txt"))?, b"abc");
            fs::write(target.join("first.txt"), b"new local edit")?;
            let retry = f.context.files.retry(f.context.clone(), id)?;
            let next = f.peer.request::<FileRequest>().await;
            assert!(matches!(&next.1, FileRequest::WriteOpen { path, .. }
                    if path.0.last().is_some_and(|name| name == "second.txt")));
            f.respond(next).await?;
            let done = f.drive(retry, Phase::Complete).await?;
            assert_eq!((done.verified_files, done.bytes), (2, 7));
            assert_eq!(fs::read(target.join("first.txt"))?, b"new local edit");
            assert_eq!(fs::read(target.join("second.txt"))?, b"next");
            assert_eq!(fs::read_dir(&target)?.count(), 2);
            assert!(!f.remote.path().join("reports (3)").exists());
        }
    }
    Ok(())
}

#[tokio::test]
async fn recursive_omissions_are_partial_or_failed_but_never_count_siblings() -> TestResult {
    for direction in [Direction::Upload, Direction::Download] {
        for visible in [true, false] {
            let mut f = Fixture::new(true).await?;
            let (from, to) = if direction.is_download() {
                (f.remote.path(), f.local.path())
            } else {
                (f.local.path(), f.remote.path())
            };
            let src = from.join("batch");
            let dst = to.join("batch");
            fs::create_dir(&src)?;
            #[cfg(windows)]
            let invalid = format!("{}.txt", "界".repeat(86));
            #[cfg(not(windows))]
            let invalid = "con.txt";
            fs::write(src.join(&invalid), b"hidden")?;
            fs::write(from.join(&invalid), b"sibling")?;
            if visible {
                fs::write(src.join("visible.txt"), b"abc")?;
            }
            let id = f.start(direction, &["batch"])?;
            let expected = if visible {
                Phase::Complete
            } else {
                Phase::Failed
            };
            let result = f.drive(id, expected).await?;
            assert_eq!(result.omitted, 1);
            assert_eq!(serde_json::to_value(&result)?["omitted"], 1);
            assert_eq!(result.verified_files, u64::from(visible));
            let status = if visible { "partial" } else { "failed" };
            assert_eq!(result.outcome(None), (expected, status));
            if visible {
                assert_eq!(fs::read(dst.join("visible.txt"))?, b"abc");
            } else {
                assert_eq!(result.error, Some(FileError::Invalid));
            }
            let target = Target::Lan("127.0.0.1:53980".parse()?);
            let jobs = f.context.files.jobs.lock().map_err(|_| FileError::Io)?;
            let record = jobs[&id].history_record(&result, &target, result.outcome(result.error).1);
            assert_eq!(record.status, status);
        }
    }
    Ok(())
}

#[tokio::test]
async fn retry_uses_original_tree_and_sizes_even_when_confirmed_sources_change() -> TestResult {
    for direction in [Direction::Upload, Direction::Download] {
        for deleted in [true, false] {
            let mut f = Fixture::new(true).await?;
            let (src, dst) = if direction.is_download() {
                (
                    f.remote.path().join("reports"),
                    f.local.path().join("reports"),
                )
            } else {
                (
                    f.local.path().join("reports"),
                    f.remote.path().join("reports"),
                )
            };
            fs::create_dir(&src)?;
            fs::create_dir(&dst)?;
            fs::write(src.join("first.txt"), b"abc")?;
            fs::write(src.join("second.txt"), b"next")?;
            fs::write(dst.join("later.txt"), b"original")?;
            let id = f.start_with(direction, &["reports"], Conflict::Replace)?;
            if direction.is_download() {
                f.context.files.cancel_after_publish.store(true, Relaxed);
            } else {
                let (_, request, data) = f.next_commit().await?;
                f.store.execute(&f.root, request, &data, || false)?;
                f.context.files.control(id, Control::Cancel)?;
            }
            let stopped = f.drive(id, Phase::Canceled).await?;
            assert_eq!((stopped.items, stopped.verified_files), (3, 1));
            fs::write(src.join("later.txt"), b"added")?;
            if deleted {
                fs::remove_file(src.join("first.txt"))?;
            } else {
                fs::write(src.join("first.txt"), b"changed after cancel")?;
            }
            let retry = f.context.files.retry(f.context.clone(), id)?;
            let done = f.drive(retry, Phase::Complete).await?;
            assert_eq!(
                (done.items, done.verified_files, done.bytes, done.size),
                (3, 2, 7, 7)
            );
            assert_eq!(fs::read(dst.join("first.txt"))?, b"abc");
            assert_eq!(fs::read(dst.join("second.txt"))?, b"next");
            assert_eq!(fs::read(dst.join("later.txt"))?, b"original");
        }
    }
    Ok(())
}

#[tokio::test]
async fn canceling_queued_retry_retains_confirmed_or_unresolved_publication() -> TestResult {
    for confirmed in [true, false] {
        let mut f = Fixture::new(confirmed).await?;
        fs::write(f.local.path().join("x.txt"), b"abc")?;
        let id = f.start(Direction::Upload, &["x.txt"])?;
        let (_, request, data) = f.next_commit().await?;
        f.store.execute(&f.root, request, &data, || false)?;
        tokio::time::pause();
        tokio::time::advance(Duration::from_secs(121)).await;
        tokio::time::resume();
        let cleanup = f.peer.request::<FileRequest>().await;
        if confirmed {
            f.respond(cleanup).await?;
        } else {
            f.peer
                .respond(cleanup.0, &Ok::<_, FileError>(FileReply::Canceled), vec![])
                .await;
        }
        wait_phase(&f.context, id, Phase::Failed).await;
        let _permit = f.context.files.gate.clone().acquire_owned().await?;
        f.context
            .files
            .confirmed_uploads
            .lock()
            .map_err(|_| FileError::Io)?
            .clear();
        let retry = f.context.files.retry(f.context.clone(), id)?;
        f.context.files.control(retry, Control::Cancel)?;
        let phase = if confirmed {
            Phase::Complete
        } else {
            Phase::Failed
        };
        let result = wait_phase(&f.context, retry, phase).await;
        assert_eq!(result.commit_unconfirmed, !confirmed);
        assert_eq!(result.verified_files, u64::from(confirmed));
        assert_eq!(result.bytes, if confirmed { 3 } else { 0 });
        assert!(f.peer.requests.try_recv().is_err());
    }
    Ok(())
}

#[tokio::test]
async fn retry_resolves_old_commit_before_opening_a_new_writer() -> TestResult {
    for publish in [true, false] {
        let mut f = Fixture::new(true).await?;
        fs::write(f.local.path().join("x.txt"), b"abc")?;
        let id = f.start_with(Direction::Upload, &["x.txt"], Conflict::KeepBoth)?;
        let (_, request, data) = f.next_commit().await?;
        let FileRequest::Commit { id: old } = request else {
            return Err(FileError::Invalid.into());
        };
        if publish {
            f.store.execute(&f.root, request, &data, || false)?;
        }
        tokio::time::pause();
        tokio::time::advance(Duration::from_secs(121)).await;
        tokio::time::resume();
        let cleanup = f.peer.request::<FileRequest>().await;
        assert!(matches!(cleanup.1, FileRequest::Cancel { id } if id == old));
        f.respond(cleanup).await?;
        let failed = wait_phase(&f.context, id, Phase::Failed).await;
        assert_eq!(failed.error, Some(FileError::Timeout));
        assert!(failed.commit_unconfirmed);
        assert!(!f.context.files.has_pending_cancels());
        if publish {
            fs::remove_file(f.local.path().join("x.txt"))?;
        }
        let retry = f.context.files.retry(f.context.clone(), id)?;
        let done = if publish {
            let done = wait_phase(&f.context, retry, Phase::Complete).await;
            assert!(f.peer.requests.try_recv().is_err());
            done
        } else {
            let probe = f.peer.request::<FileRequest>().await;
            assert!(matches!(probe.1, FileRequest::Cancel { id } if id == old));
            f.respond(probe).await?;
            f.drive(retry, Phase::Complete).await?
        };
        assert_eq!(done.label, "x.txt");
        assert_eq!((done.verified_files, done.bytes), (1, 3));
        assert!(!done.commit_unconfirmed);
        assert_eq!(fs::read(f.remote.path().join("x.txt"))?, b"abc");
        assert_eq!(fs::read_dir(f.remote.path())?.count(), 1);
    }
    Ok(())
}

#[tokio::test]
async fn cleanup_registered_after_reconnect_runs_on_an_idle_link() -> TestResult {
    let mut f = Fixture::new(true).await?;
    fs::write(f.local.path().join("x"), b"abc")?;
    let a = f.start(Direction::Upload, &["x"])?;
    let (_, FileRequest::Commit { id }, _) = f.next_commit().await? else {
        return Err(FileError::Invalid.into());
    };
    let (pipe, peer) = pair(PIPELINE_DEPTH);
    f.peer = peer;
    wait_phase(&f.context, a, Phase::Reconnecting).await;
    f.context.files.control(a, Control::Cancel)?;
    // No yield: install the replacement before the canceled job can register its ID.
    f.context.set_test_files(pipe, Capabilities::FILE_WRITE);
    assert!(!f.context.files.has_pending_cancels());
    let status = wait_phase(&f.context, a, Phase::Failed).await;
    assert!(status.commit_unconfirmed);
    assert_eq!(fs::read_dir(f.remote.path())?.count(), 1);
    let cleanup = f.peer.request::<FileRequest>().await;
    assert!(matches!(cleanup.1, FileRequest::Cancel { id: old } if old == id));
    f.respond(cleanup).await?;
    tokio::time::timeout(Duration::from_secs(2), async {
        while f.context.files.flush_state.load(Acquire) != IDLE {
            tokio::task::yield_now().await;
        }
    })
    .await?;
    assert!(!f.context.files.has_pending_cancels());
    assert!(f.peer.requests.try_recv().is_err());
    assert_eq!(fs::read_dir(f.remote.path())?.count(), 0);
    Ok(())
}

#[tokio::test]
async fn cleanup_reply_survives_a_later_commit_and_preserves_the_actual_name() -> TestResult {
    let mut f = Fixture::new(true).await?;
    fs::write(f.local.path().join("x.txt"), b"new")?;
    fs::write(f.remote.path().join("x.txt"), b"original")?;
    fs::write(f.local.path().join("other"), b"other")?;
    let job = f.start_with(Direction::Upload, &["x.txt"], Conflict::KeepBoth)?;
    let (_, request, data) = f.next_commit().await?;
    f.store.execute(&f.root, request, &data, || false)?;
    let (pipe, peer) = pair(PIPELINE_DEPTH);
    f.peer = peer;
    wait_phase(&f.context, job, Phase::Reconnecting).await;
    f.context.files.control(job, Control::Cancel)?;
    let failed = wait_phase(&f.context, job, Phase::Failed).await;
    assert!(failed.commit_unconfirmed);
    f.context.set_test_files(pipe, Capabilities::FILE_WRITE);
    let cleanup = f.peer.request::<FileRequest>().await;
    assert!(matches!(cleanup.1, FileRequest::Cancel { .. }));
    f.respond(cleanup).await?;
    // The host remembers only the last commit. A different task now replaces it.
    let next = f.start(Direction::Upload, &["other"])?;
    f.drive(next, Phase::Complete).await?;
    assert!(!f.context.files.has_pending_cancels());
    let retry = f.context.files.retry(f.context.clone(), job)?;
    let result = wait_phase(&f.context, retry, Phase::Complete).await;
    assert_eq!(result.label, "x (2).txt");
    assert_eq!((result.verified_files, result.bytes), (1, 3));
    assert!(f.peer.requests.try_recv().is_err());
    assert_eq!(fs::read_dir(f.remote.path())?.count(), 3);
    Ok(())
}

#[tokio::test]
async fn cleanup_ignores_missing_runtime_and_checks_shutdown_after_waiting() -> TestResult {
    let mut f = Fixture::new(true).await?;
    let ctx = f.context.clone();
    ctx.files
        .pending_cancels
        .lock()
        .map_err(|_| FileError::Io)?
        .insert(7);
    let outside = ctx.clone();
    std::thread::spawn(move || outside.files.schedule_pending_cancel_flush(&outside))
        .join()
        .map_err(|_| FileError::Io)?;
    assert_eq!(ctx.files.flush_state.load(Acquire), IDLE);
    let gate = ctx.files.gate.clone().acquire_owned().await?;
    let cleanup = ctx.files.flush_pending_cancels_on_link(&ctx);
    tokio::pin!(cleanup);
    assert!(futures_util::poll!(&mut cleanup).is_pending());
    ctx.ended.store(true, Relaxed);
    assert_eq!(
        ctx.files.flush_pending_cancels_on_link(&ctx).await,
        Err(FileError::Disconnected)
    );
    drop(gate);
    assert_eq!(cleanup.await, Err(FileError::Disconnected));
    assert!(f.peer.requests.try_recv().is_err());
    Ok(())
}

#[tokio::test]
async fn cleanup_wakes_are_coalesced_and_failure_does_not_spin() -> TestResult {
    let mut f = Fixture::new(true).await?;
    let context = f.context.clone();
    let files = &context.files;
    files
        .pending_cancels
        .lock()
        .map_err(|_| FileError::Io)?
        .insert(7);
    files.schedule_pending_cancel_flush(&f.context);
    let old = f.peer.request::<FileRequest>().await;
    assert!(matches!(old.1, FileRequest::Cancel { id: 7 }));
    files
        .pending_cancels
        .lock()
        .map_err(|_| FileError::Io)?
        .insert(8);
    for _ in 0..10 {
        files.schedule_pending_cancel_flush(&f.context);
    }
    f.respond(old).await?;
    let (seq, next, _) = f.peer.request::<FileRequest>().await;
    assert!(matches!(next, FileRequest::Cancel { id: 8 }));
    f.peer
        .respond(seq, &Err::<FileReply, _>(FileError::Io), vec![])
        .await;
    tokio::time::timeout(Duration::from_secs(1), async {
        while files.flush_state.load(Acquire) != IDLE {
            tokio::task::yield_now().await;
        }
    })
    .await?;
    assert!(files.has_pending_cancels());
    assert!(f.peer.requests.try_recv().is_err());
    Ok(())
}

#[tokio::test]
async fn retry_does_not_revisit_an_explicitly_skipped_file() -> TestResult {
    let mut f = Fixture::new(true).await?;
    fs::write(f.local.path().join("skip"), b"source")?;
    fs::write(f.remote.path().join("skip"), b"original")?;
    fs::write(f.local.path().join("send"), b"new")?;
    let id = f.start(Direction::Upload, &["skip", "send"])?;
    let _commit = f.next_commit().await?;
    f.context.files.control(id, Control::Cancel)?;
    let stopped = f.drive(id, Phase::Canceled).await?;
    assert_eq!(stopped.skipped, 1);
    fs::remove_file(f.remote.path().join("skip"))?;
    let retry = f.context.files.retry(f.context.clone(), id)?;
    let done = f.drive(retry, Phase::Complete).await?;
    assert_eq!((done.skipped, done.verified_files), (1, 1));
    assert!(!f.remote.path().join("skip").exists());
    assert_eq!(fs::read(f.remote.path().join("send"))?, b"new");
    Ok(())
}
