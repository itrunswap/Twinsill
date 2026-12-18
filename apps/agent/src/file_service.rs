use std::{
    sync::{
        Arc, Mutex,
        atomic::{AtomicBool, Ordering},
    },
    time::Duration,
};

use nexdesk_files::{
    FileError, FileReply, FileRequest, Opened, Outgoing, RelativePath, Root, TransferMode,
    TransferStore,
};
use nexdesk_media::ControlPipe;
use nexdesk_session::collaboration::{Capabilities, decode, encode};
use serde_json::json;
use tokio::{
    sync::{oneshot, watch},
    task::JoinHandle,
    time::Instant,
};

use crate::desktop_host::report;

type FileResult = Result<(FileReply, Vec<u8>), FileError>;

struct FileJob {
    id: u64,
    worker: JoinHandle<FileResult>,
    canceled: Arc<AtomicBool>,
    activity: ActivityRequest,
}

impl FileJob {
    async fn reply(&mut self) -> (u64, FileResult) {
        (
            self.id,
            (&mut self.worker).await.unwrap_or(Err(FileError::Io)),
        )
    }

    fn cancel(&self) {
        self.canceled.store(true, Ordering::Release);
    }
}

impl Drop for FileJob {
    fn drop(&mut self) {
        self.cancel();
        self.worker.abort();
    }
}

enum Input {
    Packet(Option<Vec<u8>>),
    Opened((u64, FileResult)),
    Opening(Option<u64>),
    Committed((u64, FileResult)),
    Abort,
}

#[derive(Default)]
enum ActivityRequest {
    ReadOpen(RelativePath, bool),
    ReadBlock,
    WriteOpen(u64, RelativePath, u64),
    WriteBlock(u64),
    Commit(u64),
    Suspend(u64),
    Cancel(u64),
    #[default]
    Other,
}

impl From<&FileRequest> for ActivityRequest {
    fn from(request: &FileRequest) -> Self {
        match request {
            FileRequest::ReadOpen { path, expected } => {
                Self::ReadOpen(path.clone(), expected.is_some())
            }
            FileRequest::ReadBlock { .. } => Self::ReadBlock,
            FileRequest::WriteOpen {
                id, path, stamp, ..
            } => Self::WriteOpen(*id, path.clone(), stamp.size),
            FileRequest::WriteBlock { id, .. } => Self::WriteBlock(*id),
            FileRequest::Commit { id } => Self::Commit(*id),
            FileRequest::Suspend { id } => Self::Suspend(*id),
            FileRequest::Cancel { id } => Self::Cancel(*id),
            _ => Self::Other,
        }
    }
}

struct Activity {
    id: u64,
    path: RelativePath,
    bytes: u64,
    size: u64,
    resume_read: bool,
    last_report: Instant,
}

impl Activity {
    fn new(id: u64, path: RelativePath, bytes: u64, size: u64) -> Self {
        Self {
            id,
            path,
            bytes,
            size,
            resume_read: false,
            last_report: Instant::now(),
        }
    }
}

type ActivityReporter<'a> = &'a (dyn Fn(&Activity, bool, &str) + Sync);

struct SessionFiles<'a> {
    reading: Option<Activity>,
    writing: Option<Activity>,
    canceled_read: bool,
    canceled_write: Option<u64>,
    report: ActivityReporter<'a>,
}

impl<'a> SessionFiles<'a> {
    fn new(report: ActivityReporter<'a>) -> Self {
        Self {
            reading: None,
            writing: None,
            canceled_read: false,
            canceled_write: None,
            report,
        }
    }

    fn was_canceled(&self, request: &ActivityRequest) -> bool {
        match request {
            ActivityRequest::ReadBlock => self.canceled_read,
            ActivityRequest::WriteOpen(id, ..)
            | ActivityRequest::WriteBlock(id)
            | ActivityRequest::Commit(id)
            | ActivityRequest::Suspend(id @ 1..) => self.canceled_write == Some(*id),
            _ => false,
        }
    }

    fn finish_activity(&mut self, incoming: bool, phase: &str, published: Option<&str>) {
        let activity = if incoming {
            self.writing.take()
        } else {
            self.reading.take()
        };
        if let Some(mut file) = activity {
            if phase == "complete" {
                file.bytes = file.size;
            }
            if let Some(name) = published
                && let Some(filename) = file.path.0.last_mut()
            {
                *filename = name.into();
            }
            (self.report)(&file, incoming, phase);
        }
    }

    fn progress(&mut self, incoming: bool, bytes: u64) {
        let activity = if incoming {
            self.writing.as_mut()
        } else {
            self.reading.as_mut()
        };
        if let Some(file) = activity {
            file.bytes = file.bytes.max(bytes).min(file.size);
            let now = Instant::now();
            if now.duration_since(file.last_report) >= Duration::from_millis(200) {
                file.last_report = now;
                (self.report)(file, incoming, "progress");
            }
        }
    }
}

impl Drop for SessionFiles<'_> {
    fn drop(&mut self) {
        self.finish_activity(false, "canceled", None);
        self.finish_activity(true, "canceled", None);
    }
}

pub(crate) struct FileService {
    pub mode: TransferMode,
    pub peer_identity: Option<String>,
    pub quick: Option<Arc<crate::quick_files::QuickSession>>,
    pub scope: Option<(Arc<Root>, Arc<Mutex<TransferStore>>)>,
    pub capabilities: Capabilities,
    pub allow_file_changes: bool,
    pub revoked: watch::Receiver<u64>,
    pub shutdown: watch::Receiver<bool>,
    pub session_id: u64,
    pub peer_label: String,
    pub peer_code: String,
    pub abort_file: watch::Receiver<u64>,
}

trait FilePipe {
    async fn recv(&mut self) -> Option<Vec<u8>>;
    async fn send_wait(&self, packet: &[u8]) -> bool;
}

impl FilePipe for ControlPipe {
    async fn recv(&mut self) -> Option<Vec<u8>> {
        ControlPipe::recv(self).await
    }
    async fn send_wait(&self, packet: &[u8]) -> bool {
        ControlPipe::send_wait(self, packet).await
    }
}

impl FileService {
    pub async fn run(self, pipe: ControlPipe, stopped: watch::Receiver<bool>) {
        let scope = self.scope.clone();
        let quick = self.quick.clone();
        self.serve(pipe, stopped, None).await;
        let scopes = [scope, quick.and_then(|q| q.destination())];
        let _ = tokio::task::spawn_blocking(move || {
            for (_, store) in scopes.into_iter().flatten() {
                if let Ok(mut transfers) = store.lock() {
                    transfers.disconnect();
                }
            }
        })
        .await;
    }

    async fn serve(
        mut self,
        mut pipe: impl FilePipe,
        mut stopped: watch::Receiver<bool>,
        mut committing: Option<(u64, FileJob)>,
    ) {
        let decode_request = if self.mode == TransferMode::NativeV3 {
            nexdesk_session::envelope::decode_native_file::<FileRequest>
        } else {
            decode::<FileRequest>
        };
        let encode_reply = if self.mode == TransferMode::NativeV3 {
            nexdesk_session::envelope::encode_native_file::<Result<FileReply, FileError>>
        } else {
            encode::<Result<FileReply, FileError>>
        };
        let mut opening: Option<FileJob> = None;
        let mut opening_size: Option<oneshot::Receiver<u64>> = None;
        let mut deferred = None;
        let root = self.scope.as_ref().map(|(root, _)| root.clone());
        let quick = self.quick.clone();
        let session_id = self.session_id;
        let peer_label = &self.peer_label;
        let peer_code = &self.peer_code;
        let emit_activity = |file: &Activity, incoming, phase: &str| {
            let root = root.clone().or_else(|| {
                if incoming {
                    quick.as_ref()?.destination().map(|s| s.0)
                } else {
                    None
                }
            });
            // The opaque copy id is not a path. Never expose a previous
            // selection's directory or offer an invalid "open folder" action.
            if root.is_none() && quick.is_none() {
                return;
            }
            report(json!({
                "event": "file_transfer_activity",
                "session": session_id,
                "transfer": file.id,
                "direction": if incoming { "incoming" } else { "outgoing" },
                "phase": phase,
                "peer": peer_label,
                "peer_code": peer_code,
                "file_name": file.path.0.last(),
                "host_path": root.as_ref().map(|root|root.display_path(&file.path)).unwrap_or_default(),
                "host_directory": root.as_ref().map(|root|root.display_parent(&file.path)).unwrap_or_default(),
                "bytes": file.bytes,
                "size": file.size,
            }));
        };
        let mut files = SessionFiles::new(&emit_activity);
        'requests: loop {
            let event = tokio::select! {
                biased;
                _ = self.revoked.changed() => break,
                _ = self.shutdown.changed() => break,
                _ = stopped.changed() => break,
                changed = self.abort_file.changed() => {
                    if changed.is_err() { break }
                    Input::Abort
                },
                size = async {
                    opening_size.as_mut().expect("opening size").await.ok()
                }, if opening_size.is_some() => Input::Opening(size),
                result = async {
                    opening.as_mut().expect("opening worker").reply().await
                }, if opening.is_some() => Input::Opened(result),
                result = async {
                    committing.as_mut().expect("commit worker").1.reply().await
                }, if committing.is_some() => Input::Committed(result),
                packet = async {
                    match deferred.take() {
                        Some(packet) => Some(packet),
                        None => pipe.recv().await,
                    }
                }, if deferred.is_none() || committing.is_none() => Input::Packet(packet),
            };
            let (id, activity, result) = match event {
                Input::Abort => {
                    self.abort_transfers(&mut files, opening.as_ref(), committing.as_ref())
                        .await;
                    continue;
                }
                Input::Opening(size) => {
                    opening_size = None;
                    if let (Some(size), Some(job)) = (size, &opening)
                        && !job.canceled.load(Ordering::Acquire)
                        && let ActivityRequest::ReadOpen(path, resumed) = &job.activity
                    {
                        files.open_reader(job.id, path.clone(), size, *resumed);
                    }
                    continue;
                }
                Input::Opened((id, result)) => {
                    opening_size = None;
                    let mut job = opening.take().expect("opening worker");
                    let result = if job.canceled.load(Ordering::Acquire) {
                        Err(FileError::Canceled)
                    } else {
                        result
                    };
                    (id, std::mem::take(&mut job.activity), result)
                }
                Input::Committed((id, result)) => {
                    let Some((_, mut job)) = committing.take_if(|(_, job)| job.id == id) else {
                        continue;
                    };
                    (id, std::mem::take(&mut job.activity), result)
                }
                Input::Packet(packet) => {
                    let Some((id, request, bytes)) = packet.as_deref().and_then(decode_request)
                    else {
                        break;
                    };
                    if bytes.len() > self.mode.block_size() || !self.allows(&request) {
                        (id, ActivityRequest::Other, Err(FileError::Denied))
                    } else if self.scope.is_some() || self.quick.is_some() {
                        let scope = self.scope.clone();
                        // A canceled worker can outlive its store ticket. Park just this
                        // packet until select! drains its reply (or the session ends).
                        let needs_writer = matches!(
                            request,
                            FileRequest::WriteOpen { .. } | FileRequest::Commit { .. }
                        );
                        if needs_writer
                            && committing
                                .as_ref()
                                .is_some_and(|(_, job)| job.canceled.load(Ordering::Acquire))
                        {
                            deferred = packet;
                            continue;
                        }
                        // Only new streams need space for lifecycle notices.
                        // Blocks, commits, cancellation and metadata never
                        // wait for the consumer of the agent's event stream.
                        if matches!(request, FileRequest::ReadOpen { .. })
                            || (matches!(request, FileRequest::WriteOpen { .. })
                                && committing.is_none())
                        {
                            tokio::select! {
                                biased;
                                _ = self.revoked.changed() => break,
                                _ = self.shutdown.changed() => break,
                                _ = stopped.changed() => break,
                                _ = crate::desktop_host::events::ready() => {}
                            }
                        }
                        let read_pending = matches!(
                            request,
                            FileRequest::ReadOpen { .. } | FileRequest::ReadBlock { .. }
                        ) && opening.is_some();
                        let commit_id = match request {
                            FileRequest::Commit { id } => Some(id),
                            _ => None,
                        };
                        let activity = ActivityRequest::from(&request);
                        if files.was_canceled(&activity) {
                            (id, ActivityRequest::Other, Err(FileError::Canceled))
                        } else if read_pending || needs_writer && committing.is_some() {
                            (id, ActivityRequest::Other, Err(FileError::Limit))
                        } else {
                            let (size_send, size_receive) =
                                if matches!(activity, ActivityRequest::ReadOpen(..)) {
                                    let (sender, receiver) = oneshot::channel();
                                    files.canceled_read = false;
                                    (Some(sender), Some(receiver))
                                } else {
                                    (None, None)
                                };
                            if let FileRequest::Cancel { id: transfer } = request
                                && bytes.is_empty()
                            {
                                if transfer == 0
                                    && let Some(active) = &opening
                                {
                                    active.cancel();
                                }
                                if let Some((pending, active)) = &committing
                                    && *pending == transfer
                                {
                                    active.cancel();
                                }
                            }
                            let mut job =
                                self.worker(id, scope, stopped.clone(), request, bytes, size_send);
                            if let Some(size) = size_receive {
                                opening_size = Some(size);
                                opening = Some(job);
                                continue;
                            }
                            if let Some(transfer) = commit_id {
                                committing = Some((transfer, job));
                                continue;
                            }
                            let (_, result) = tokio::select! {
                                biased;
                                _ = self.revoked.changed() => break,
                                _ = self.shutdown.changed() => break,
                                _ = stopped.changed() => break,
                                response = job.reply() => response,
                            };
                            (id, activity, result)
                        }
                    } else {
                        (id, ActivityRequest::Other, Err(FileError::Denied))
                    }
                }
            };
            if self.revoked.has_changed().unwrap_or(true)
                || self.shutdown.has_changed().unwrap_or(true)
                || stopped.has_changed().unwrap_or(true)
            {
                break;
            }
            let (mut reply, block) = match result {
                Ok((reply, block)) => (Ok(reply), block),
                Err(error) => (Err(error), Vec::new()),
            };
            let reading = matches!(
                activity,
                ActivityRequest::ReadOpen(..) | ActivityRequest::ReadBlock
            );
            let block_len = block.len() as u64;
            // A published upload is durable even if its acknowledgement is lost.
            if !reading {
                files.observe(id, &activity, reply.as_ref().ok(), block_len);
            }
            let packet = encode_reply(id, &reply, block)
                .or_else(|| encode(id, &Err::<FileReply, _>(FileError::Limit), Vec::new()));
            let Some(mut packet) = packet else { break };
            let deadline = Instant::now() + Duration::from_secs(10);
            loop {
                let sent = tokio::select! {
                    biased;
                    _ = self.revoked.changed() => break 'requests,
                    _ = self.shutdown.changed() => break 'requests,
                    _ = stopped.changed() => break 'requests,
                    changed = self.abort_file.changed() => {
                        if changed.is_err() { break 'requests }
                        None
                    }
                    sent = tokio::time::timeout_at(deadline, pipe.send_wait(&packet)) => Some(sent.unwrap_or(false)),
                };
                match sent {
                    Some(true) => break,
                    Some(false) => break 'requests,
                    None => {
                        self.abort_transfers(&mut files, opening.as_ref(), committing.as_ref())
                            .await;
                        if matches!(activity, ActivityRequest::ReadOpen(..))
                            || files.was_canceled(&activity)
                        {
                            reply = Err(FileError::Canceled);
                            let Some(canceled) = encode(id, &reply, Vec::new()) else {
                                break 'requests;
                            };
                            packet = canceled;
                        }
                    }
                }
            }
            if reading {
                files.observe(id, &activity, reply.as_ref().ok(), block_len);
            }
        }
    }

    async fn abort_transfers(
        &self,
        files: &mut SessionFiles<'_>,
        opening: Option<&FileJob>,
        committing: Option<&(u64, FileJob)>,
    ) {
        if let Some(opening) = opening {
            opening.cancel();
        }
        if let Some((_, job)) = committing {
            job.cancel();
        }
        if let Some(q) = self.quick.clone() {
            let _ = tokio::task::spawn_blocking(move || q.abort_read()).await;
        }
        let writer = if let Some((_, store)) = self
            .scope
            .clone()
            .or_else(|| self.quick.as_ref()?.destination())
        {
            let store = store.clone();
            let pending = committing.map(|(id, _)| *id);
            tokio::task::spawn_blocking(move || store.lock().ok()?.abort_active(pending))
                .await
                .ok()
                .flatten()
        } else {
            None
        };
        files.canceled_read = true;
        files.finish_activity(false, "canceled", None);
        if let Some(id) = writer {
            files.canceled_write = Some(id);
            if files.writing.as_ref().is_some_and(|file| file.id == id) {
                files.finish_activity(true, "canceled", None);
            }
        }
    }
}

impl SessionFiles<'_> {
    fn open_reader(&mut self, id: u64, path: RelativePath, size: u64, resumed: bool) {
        if self.reading.as_ref().is_some_and(|file| file.id == id) {
            return;
        }
        self.finish_activity(false, "canceled", None);
        let mut file = Activity::new(id, path, 0, size);
        file.resume_read = resumed;
        (self.report)(&file, false, "open");
        self.reading = Some(file);
    }

    fn observe(
        &mut self,
        request_id: u64,
        request: &ActivityRequest,
        reply: Option<&FileReply>,
        block_len: u64,
    ) {
        match (request, reply) {
            (ActivityRequest::ReadOpen(path, resumed), Some(FileReply::Source { stamp })) => {
                self.open_reader(request_id, path.clone(), stamp.size, *resumed);
                if stamp.size == 0 {
                    self.finish_activity(false, "complete", None);
                }
            }
            (ActivityRequest::ReadOpen(..), None)
                if self
                    .reading
                    .as_ref()
                    .is_some_and(|file| file.id == request_id) =>
            {
                self.finish_activity(false, "canceled", None);
            }
            (
                ActivityRequest::ReadBlock,
                Some(FileReply::Block { offset } | FileReply::FinalBlock { offset, .. }),
            ) => {
                let Some(file) = self.reading.as_mut() else {
                    return;
                };
                if *offset > file.bytes && !file.resume_read {
                    return;
                }
                file.resume_read = false;
                let bytes = offset.saturating_add(block_len);
                if bytes >= file.size {
                    self.finish_activity(false, "complete", None);
                } else {
                    self.progress(false, bytes);
                }
            }
            (ActivityRequest::ReadBlock, None) => {
                self.finish_activity(false, "canceled", None);
            }
            (
                ActivityRequest::WriteOpen(id, path, size),
                Some(FileReply::Destination {
                    status: Opened::Writing { offset },
                }),
            ) => {
                if self.writing.as_ref().is_none_or(|file| file.id != *id) {
                    let file = Activity::new(*id, path.clone(), *offset, *size);
                    (self.report)(&file, true, "open");
                    self.writing = Some(file);
                }
            }
            (ActivityRequest::WriteBlock(id), Some(FileReply::Written { offset }))
                if self.writing.as_ref().is_some_and(|file| file.id == *id) =>
            {
                self.progress(true, *offset);
            }
            (ActivityRequest::Commit(id), reply)
            | (ActivityRequest::Cancel(id), reply @ Some(FileReply::Complete { .. }))
                if self.writing.as_ref().is_some_and(|file| file.id == *id) =>
            {
                match reply {
                    Some(FileReply::Complete { name: Some(name) }) => {
                        self.finish_activity(true, "complete", Some(name));
                    }
                    _ => self.finish_activity(true, "canceled", None),
                }
            }
            (ActivityRequest::Suspend(id), Some(FileReply::Suspended)) => {
                if *id == 0 {
                    self.finish_activity(false, "paused", None);
                } else if self.writing.as_ref().is_some_and(|file| file.id == *id) {
                    self.finish_activity(true, "paused", None);
                }
            }
            (ActivityRequest::Cancel(id), Some(FileReply::Canceled)) => {
                if *id == 0 {
                    self.finish_activity(false, "canceled", None);
                }
                if self.writing.as_ref().is_some_and(|file| file.id == *id) {
                    self.finish_activity(true, "canceled", None);
                }
            }
            _ => {}
        }
    }
}

impl FileService {
    fn worker(
        &self,
        id: u64,
        scope: Option<crate::quick_files::Scope>,
        stopped: watch::Receiver<bool>,
        request: FileRequest,
        bytes: Vec<u8>,
        opened: Option<oneshot::Sender<u64>>,
    ) -> FileJob {
        let revoked = self.revoked.clone();
        let shutdown = self.shutdown.clone();
        let canceled = Arc::new(AtomicBool::new(false));
        let cancellation = canceled.clone();
        let activity = ActivityRequest::from(&request);
        let quick = self.quick.clone();
        let mode = self.mode;
        let open = matches!(
            request,
            FileRequest::ReadOpen { .. } | FileRequest::WriteOpen { .. }
        );
        let peer = if open {
            self.peer_identity.clone()
        } else {
            None
        };
        let worker = tokio::task::spawn_blocking(move || {
            let mut request = request;
            let exporting = matches!(
                request,
                FileRequest::Stat { .. }
                    | FileRequest::List { .. }
                    | FileRequest::ReadOpen { .. }
                    | FileRequest::ReadBlock { .. }
            );
            let interrupted = || {
                quick.as_ref().is_some_and(|q| exporting && !q.can_export())
                    || revoked.has_changed().unwrap_or(true)
                    || shutdown.has_changed().unwrap_or(true)
                    || stopped.has_changed().unwrap_or(true)
                    || quick.as_ref().is_some_and(|q| !q.active())
            };
            if interrupted() || cancellation.load(Ordering::Acquire) {
                return Err(FileError::Canceled);
            }
            let (root, transfers) = match (&quick, scope) {
                (None, Some(scope)) => scope,
                (Some(q), None) => q.resolve(&mut request)?,
                _ => return Err(FileError::Denied),
            };
            if !root.shared_path_is_current() {
                return Err(FileError::Denied);
            }
            if open {
                transfers
                    .lock()
                    .map_err(|_| FileError::Io)?
                    .configure(mode, peer)?;
            }
            execute_with_open(
                &root,
                &transfers,
                request,
                &bytes,
                &cancellation,
                interrupted,
                |size| {
                    if let Some(opened) = opened {
                        let _ = opened.send(size);
                    }
                },
            )
        });
        FileJob {
            id,
            worker,
            canceled,
            activity,
        }
    }

    fn allows(&self, request: &FileRequest) -> bool {
        if let Some(q) = &self.quick {
            return q.allows(request);
        }
        if self.capabilities == Capabilities::FILE_DROP {
            use nexdesk_files::Conflict::{KeepBoth, Skip};
            return matches!(
                request,
                FileRequest::Directory {
                    conflict: KeepBoth | Skip,
                    ..
                } | FileRequest::WriteOpen {
                    conflict: KeepBoth | Skip,
                    ..
                } | FileRequest::WriteBlock { .. }
                    | FileRequest::Commit { .. }
                    | FileRequest::Cancel { id: 1.. }
                    | FileRequest::Suspend { id: 1.. }
            );
        }
        match request {
            FileRequest::Stat { .. } | FileRequest::List { .. } | FileRequest::Cancel { .. } => {
                self.capabilities.any_files()
            }
            FileRequest::ReadOpen { .. }
            | FileRequest::ReadBlock { .. }
            | FileRequest::Suspend { id: 0 } => self.capabilities.includes(Capabilities::FILE_READ),
            FileRequest::Rename { .. }
            | FileRequest::Delete { .. }
            | FileRequest::Directory {
                conflict: nexdesk_files::Conflict::Replace,
                ..
            }
            | FileRequest::WriteOpen {
                conflict: nexdesk_files::Conflict::Replace,
                ..
            } => self.allow_file_changes && self.capabilities.includes(Capabilities::FILE_WRITE),
            FileRequest::Directory { .. }
            | FileRequest::WriteOpen { .. }
            | FileRequest::WriteBlock { .. }
            | FileRequest::Commit { .. }
            | FileRequest::Suspend { .. } => self.capabilities.includes(Capabilities::FILE_WRITE),
        }
    }
}

#[cfg(test)]
fn execute(
    root: &Root,
    transfers: &Mutex<TransferStore>,
    request: FileRequest,
    bytes: &[u8],
    cancellation: &Arc<AtomicBool>,
    interrupted: impl Fn() -> bool,
) -> FileResult {
    execute_with_open(
        root,
        transfers,
        request,
        bytes,
        cancellation,
        interrupted,
        |_| {},
    )
}

fn execute_with_open(
    root: &Root,
    transfers: &Mutex<TransferStore>,
    request: FileRequest,
    bytes: &[u8],
    cancellation: &Arc<AtomicBool>,
    interrupted: impl Fn() -> bool,
    opened: impl FnOnce(u64),
) -> FileResult {
    if let FileRequest::Commit { id } = request {
        if !matches!(bytes.len(), 0 | 32) {
            return Err(FileError::Invalid);
        }
        let reply = TransferStore::commit_shared_with_digest(
            transfers,
            id,
            cancellation,
            interrupted,
            bytes,
        )?;
        return Ok((reply, Vec::new()));
    }
    let canceled = || cancellation.load(Ordering::Acquire) || interrupted();
    if let FileRequest::ReadOpen { path, expected } = request {
        if !bytes.is_empty() {
            return Err(FileError::Invalid);
        }
        let mode = transfers.lock().map_err(|_| FileError::Io)?.mode();
        let reader = Outgoing::open_for(root, &path, expected.as_ref(), canceled, opened, mode)?;
        let mut store = transfers.lock().map_err(|_| FileError::Io)?;
        if canceled() {
            return Err(FileError::Canceled);
        }
        return Ok((store.install_reader(reader), Vec::new()));
    }
    transfers
        .lock()
        .map_err(|_| FileError::Io)?
        .execute(root, request, bytes, canceled)
}

#[cfg(test)]
mod tests {
    use nexdesk_files::BLOCK;
    use std::cell::Cell;

    use super::*;
    use nexdesk_files::{Conflict, Opened, RelativePath, Stamp};

    #[test]
    fn cancel_after_publish_finishes_the_matching_activity_exactly_once() {
        let reports = std::sync::atomic::AtomicUsize::new(0);
        let report = |file: &Activity, incoming: bool, phase: &str| {
            assert!(incoming);
            assert_eq!(phase, "complete");
            assert_eq!(file.path.0, ["data (2).txt"]);
            reports.fetch_add(1, Ordering::Relaxed);
        };
        let mut files = SessionFiles::new(&report);
        files.writing = Some(Activity::new(
            3,
            RelativePath(vec!["data.txt".into()]),
            1,
            2,
        ));
        let reply = FileReply::Complete {
            name: Some("data (2).txt".into()),
        };
        files.observe(1, &ActivityRequest::Cancel(2), Some(&reply), 0);
        assert!(files.writing.is_some());
        files.observe(2, &ActivityRequest::Cancel(3), Some(&reply), 0);
        assert!(files.writing.is_none());
        files.observe(3, &ActivityRequest::Commit(3), Some(&reply), 0);
        assert_eq!(reports.load(Ordering::Relaxed), 1);
    }

    #[test]
    fn suspend_observes_only_the_aborted_upload() {
        let mut files = SessionFiles::new(&|_, _, _| {});
        files.canceled_write = Some(7);
        assert!(files.was_canceled(&ActivityRequest::Suspend(7)));
        assert!(!files.was_canceled(&ActivityRequest::Suspend(8)));
        assert!(!files.was_canceled(&ActivityRequest::Suspend(0)));
    }

    #[tokio::test]
    async fn aborted_file_task_reports_only_still_active_transfers() {
        let (reports, mut received) = tokio::sync::mpsc::unbounded_channel();
        let (ready, started) = oneshot::channel();
        let task = tokio::spawn(async move {
            let report = |file: &Activity, incoming, phase: &str| {
                reports.send((file.id, incoming, phase.to_owned())).unwrap();
            };
            let mut files = SessionFiles::new(&report);
            files.writing = Some(Activity::new(
                1,
                RelativePath(vec!["finished.txt".into()]),
                10,
                10,
            ));
            files.finish_activity(true, "complete", None);
            files.reading = Some(Activity::new(
                2,
                RelativePath(vec!["outgoing.txt".into()]),
                4,
                10,
            ));
            files.writing = Some(Activity::new(
                3,
                RelativePath(vec!["incoming.txt".into()]),
                6,
                10,
            ));
            ready.send(()).unwrap();
            std::future::pending::<()>().await;
        });
        started.await.unwrap();
        task.abort();
        assert!(task.await.unwrap_err().is_cancelled());

        let mut events = Vec::new();
        while let Ok(event) = received.try_recv() {
            events.push(event);
        }
        assert_eq!(
            events,
            [
                (1, true, "complete".into()),
                (2, false, "canceled".into()),
                (3, true, "canceled".into()),
            ]
        );
    }

    #[test]
    fn file_management_requires_write_even_when_listing_and_reading_are_allowed() {
        let (_revoke, revoked) = watch::channel(0);
        let (_stop, shutdown) = watch::channel(false);
        let (_abort, abort_file) = watch::channel(0);
        let mut service = FileService {
            quick: None,
            scope: None,
            mode: TransferMode::Legacy,
            peer_identity: None,
            allow_file_changes: true,
            capabilities: Capabilities::FILE_READ,
            revoked,
            shutdown,
            session_id: 1,
            peer_label: "viewer".into(),
            peer_code: String::new(),
            abort_file,
        };
        let path = RelativePath(vec!["name".into()]);
        let rename = FileRequest::Rename {
            from: path.clone(),
            to: RelativePath(vec!["renamed".into()]),
        };
        let delete = FileRequest::Delete { path: path.clone() };
        let stat = FileRequest::Stat { path: path.clone() };
        assert!(service.allows(&stat));
        assert!(service.allows(&FileRequest::Suspend { id: 0 }));
        assert!(!service.allows(&FileRequest::Suspend { id: 1 }));
        assert!(service.allows(&FileRequest::List { path, after: None }));
        assert!(!service.allows(&rename));
        assert!(!service.allows(&delete));
        service.capabilities = Capabilities::FILE_WRITE;
        assert!(service.allows(&stat));
        assert!(!service.allows(&FileRequest::Suspend { id: 0 }));
        assert!(service.allows(&FileRequest::Suspend { id: 1 }));
        assert!(service.allows(&rename));
        assert!(service.allows(&delete));
        service.allow_file_changes = false;
        assert!(!service.allows(&delete));
        assert!(!service.allows(&rename));
        let create = |conflict| FileRequest::Directory {
            id: 1,
            path: RelativePath(vec!["name".into()]),
            conflict,
        };
        assert!(!service.allows(&create(nexdesk_files::Conflict::Replace)));
        assert!(service.allows(&create(nexdesk_files::Conflict::KeepBoth)));
        assert!(service.allows(&create(nexdesk_files::Conflict::Skip)));
        service.capabilities = Capabilities::default();
        assert!(!service.allows(&stat));
    }

    #[test]
    fn the_file_hash_is_cancelable_without_holding_the_shared_store() {
        let directory = tempfile::tempdir().unwrap();
        std::fs::write(directory.path().join("example.txt"), vec![42; 256 * 1024]).unwrap();
        let root = Root::open(directory.path()).unwrap();
        let transfers = Mutex::new(TransferStore::default());
        let cancellation = Arc::new(AtomicBool::new(false));
        let result = execute(
            &root,
            &transfers,
            FileRequest::ReadOpen {
                path: RelativePath(vec!["example.txt".into()]),
                expected: None,
            },
            &[],
            &cancellation,
            || {
                assert!(transfers.try_lock().is_ok());
                true
            },
        );
        assert!(matches!(result, Err(FileError::Canceled)));
        let result = execute(
            &root,
            &transfers,
            FileRequest::ReadBlock { offset: 0 },
            &[],
            &cancellation,
            || false,
        );
        assert!(matches!(result, Err(FileError::Invalid)));
    }

    fn stage_upload(
        root: &Root,
        store: &mut TransferStore,
        id: u64,
        bytes: &[u8],
        conflict: Conflict,
    ) -> Stamp {
        let stamp = Stamp {
            size: bytes.len() as u64,
            sha256: ring::digest::digest(&ring::digest::SHA256, bytes)
                .as_ref()
                .try_into()
                .unwrap(),
        };
        let opened = store.execute(
            root,
            FileRequest::WriteOpen {
                id,
                path: RelativePath(vec!["upload.bin".into()]),
                stamp: stamp.clone(),
                conflict,
            },
            &[],
            || false,
        );
        assert!(matches!(
            opened,
            Ok((
                FileReply::Destination {
                    status: Opened::Writing { offset: 0 }
                },
                _
            ))
        ));
        for (index, block) in bytes.chunks(BLOCK).enumerate() {
            store
                .execute(
                    root,
                    FileRequest::WriteBlock {
                        id,
                        offset: (index * BLOCK) as u64,
                    },
                    block,
                    || false,
                )
                .unwrap();
        }
        stamp
    }

    struct TestPipe {
        requests: tokio::sync::mpsc::Receiver<Vec<u8>>,
        replies: tokio::sync::mpsc::Sender<Vec<u8>>,
    }

    impl FilePipe for TestPipe {
        async fn recv(&mut self) -> Option<Vec<u8>> {
            self.requests.recv().await
        }

        async fn send_wait(&self, packet: &[u8]) -> bool {
            self.replies.send(packet.to_vec()).await.is_ok()
        }
    }

    #[tokio::test]
    async fn video_pipe_delivery_requires_consent_keeps_copies_and_stops_on_revocation()
    -> Result<(), Box<dyn std::error::Error>> {
        use nexdesk_session::collaboration::QuickFiles;
        let directory = tempfile::tempdir()?;
        let name = "测试 文件.txt";
        std::fs::write(directory.path().join(name), b"original")?;
        let (_inbox, inbox) = watch::channel(directory.path().to_str().unwrap().to_owned());
        let (_policy, policy) = watch::channel(Some(crate::desktop_host::FilePolicy::Ask));
        let quick = Arc::new(crate::quick_files::QuickSession::new(
            1,
            QuickFiles::Off,
            QuickFiles::Receive,
            inbox,
            policy,
        ));
        let (_revoke, revoked) = watch::channel(0);
        let (_shutdown, shutdown) = watch::channel(false);
        let (_abort, abort_file) = watch::channel(0);
        let (stop, stopped) = watch::channel(false);
        let service = FileService {
            quick: Some(quick.clone()),
            scope: None,
            mode: TransferMode::Legacy,
            peer_identity: None,
            allow_file_changes: true,
            capabilities: Capabilities::CLIPBOARD,
            revoked,
            shutdown,
            abort_file,
            session_id: 1,
            peer_label: "test".into(),
            peer_code: String::new(),
        };
        let (send, requests) = tokio::sync::mpsc::channel(1);
        let (replies, mut receive) = tokio::sync::mpsc::channel(1);
        let server = tokio::spawn(service.serve(TestPipe { requests, replies }, stopped, None));
        let mut seq = 0;
        let mut call = async |request: FileRequest, body: Vec<u8>| {
            seq += 1;
            send.send(encode(seq, &request, body).unwrap())
                .await
                .unwrap();
            let bytes = tokio::time::timeout(Duration::from_secs(5), receive.recv())
                .await
                .unwrap()
                .unwrap();
            let (returned, result, _) = decode::<Result<FileReply, FileError>>(&bytes).unwrap();
            assert_eq!(returned, seq);
            result
        };
        let payload = b"transfer body";
        let open = |id, conflict| FileRequest::WriteOpen {
            id,
            path: RelativePath(vec![name.into()]),
            stamp: Stamp {
                size: payload.len() as u64,
                sha256: ring::digest::digest(&ring::digest::SHA256, payload)
                    .as_ref()
                    .try_into()
                    .unwrap(),
            },
            conflict,
        };
        assert!(matches!(
            call(open(1, Conflict::KeepBoth), vec![]).await,
            Err(FileError::Denied)
        ));
        assert!(quick.destination().is_none());
        assert!(quick.ask().is_ok() && quick.change(QuickFiles::Receive));
        assert!(matches!(
            call(open(1, Conflict::Replace), vec![]).await,
            Err(FileError::Denied)
        ));
        assert!(matches!(
            call(
                FileRequest::Stat {
                    path: RelativePath(vec![name.into()])
                },
                vec![]
            )
            .await,
            Err(FileError::Denied)
        ));
        for id in 1..=2 {
            assert!(matches!(
                call(open(id, Conflict::KeepBoth), vec![]).await?,
                FileReply::Destination {
                    status: Opened::Writing { offset: 0 }
                }
            ));
            call(FileRequest::WriteBlock { id, offset: 0 }, payload.to_vec()).await?;
            let FileReply::Complete { name: Some(saved) } =
                call(FileRequest::Commit { id }, vec![]).await?
            else {
                panic!("missing receipt")
            };
            assert_ne!(saved, name);
            assert_eq!(std::fs::read(directory.path().join(saved))?, payload);
        }
        assert!(quick.change(QuickFiles::Off));
        assert!(matches!(
            call(open(3, Conflict::KeepBoth), vec![]).await,
            Err(FileError::Denied)
        ));
        stop.send(true)?;
        server.await?;
        assert_eq!(std::fs::read(directory.path().join(name))?, b"original");
        assert_eq!(std::fs::read_dir(directory.path())?.count(), 3);
        Ok(())
    }

    #[tokio::test]
    async fn canceled_commit_drains_before_another_writer_is_admitted()
    -> Result<(), Box<dyn std::error::Error>> {
        let directory = tempfile::tempdir()?;
        let root = Arc::new(Root::open(directory.path())?);
        let mut store = TransferStore::default();
        let stamp = stage_upload(&root, &mut store, 1, b"", Conflict::KeepBoth);
        let (_revoke, revoked) = watch::channel(0);
        let (_shutdown, shutdown) = watch::channel(false);
        let (_abort, abort_file) = watch::channel(0);
        let (stop, stopped) = watch::channel(false);
        let service = FileService {
            quick: None,
            scope: Some((root, Arc::new(Mutex::new(store)))),
            mode: TransferMode::Legacy,
            peer_identity: None,
            allow_file_changes: true,
            capabilities: Capabilities::FILE_WRITE,
            revoked,
            shutdown,
            abort_file,
            session_id: 1,
            peer_label: "test".into(),
            peer_code: String::new(),
        };
        let (release, delayed) = oneshot::channel();
        let active = FileJob {
            id: 10,
            activity: ActivityRequest::Commit(1),
            canceled: Arc::new(AtomicBool::new(false)),
            worker: tokio::spawn(async move {
                let _ = delayed.await;
                Err(FileError::Canceled)
            }),
        };
        let (send, requests) = tokio::sync::mpsc::channel(1);
        let (replies, mut receive) = tokio::sync::mpsc::channel(4);
        let server =
            tokio::spawn(service.serve(TestPipe { requests, replies }, stopped, Some((1, active))));
        let open = |id| FileRequest::WriteOpen {
            id,
            path: RelativePath(vec![format!("{id}.txt")]),
            stamp: stamp.clone(),
            conflict: Conflict::KeepBoth,
        };
        let packet =
            |seq, request: FileRequest| encode(seq, &request, vec![]).ok_or(FileError::Invalid);
        let reply = |bytes: Vec<u8>| {
            decode::<Result<FileReply, FileError>>(&bytes).ok_or(FileError::Invalid)
        };
        tokio::time::timeout(Duration::from_secs(5), async {
            for (seq, request) in [(11, open(2)), (12, FileRequest::Commit { id: 2 })] {
                send.send(packet(seq, request)?)
                    .await
                    .map_err(|_| FileError::Io)?;
                assert!(matches!(
                    reply(receive.recv().await.ok_or(FileError::Io)?)?.1,
                    Err(FileError::Limit)
                ));
            }
            send.send(packet(13, FileRequest::Cancel { id: 1 })?)
                .await
                .map_err(|_| FileError::Io)?;
            assert!(matches!(
                reply(receive.recv().await.ok_or(FileError::Io)?)?.1?,
                FileReply::Canceled
            ));
            send.send(packet(20, open(2))?)
                .await
                .map_err(|_| FileError::Io)?;
            // Capacity is one. Once reserved, the service has consumed B.
            drop(send.reserve().await.map_err(|_| FileError::Io)?);
            assert!(receive.try_recv().is_err());
            release.send(()).map_err(|_| FileError::Io)?;
            assert!(matches!(
                reply(receive.recv().await.ok_or(FileError::Io)?)?,
                (10, Err(FileError::Canceled), _)
            ));
            for id in 2..=4 {
                if id != 2 {
                    send.send(packet(id * 10, open(id))?)
                        .await
                        .map_err(|_| FileError::Io)?;
                }
                let (opened, result, _) = reply(receive.recv().await.ok_or(FileError::Io)?)?;
                assert_eq!(opened, id * 10);
                assert!(matches!(
                    result?,
                    FileReply::Destination {
                        status: Opened::Writing { offset: 0 }
                    }
                ));
                send.send(packet(id * 10 + 1, FileRequest::Commit { id })?)
                    .await
                    .map_err(|_| FileError::Io)?;
                assert!(matches!(
                    reply(receive.recv().await.ok_or(FileError::Io)?)?.1?,
                    FileReply::Complete { name: Some(_) }
                ));
                assert!(directory.path().join(format!("{id}.txt")).is_file());
            }
            Ok::<_, FileError>(())
        })
        .await??;
        stop.send(true)?;
        server.await?;
        assert_eq!(std::fs::read_dir(directory.path())?.count(), 3);
        Ok(())
    }

    #[test]
    fn listing_and_cancellation_can_run_during_commit_verification() {
        let directory = tempfile::tempdir().unwrap();
        let existing = directory.path().join("upload.bin");
        std::fs::write(&existing, b"existing").unwrap();
        let root = Root::open(directory.path()).unwrap();
        let mut store = TransferStore::default();
        stage_upload(&root, &mut store, 1, &[42; 256 * 1024], Conflict::Replace);
        let transfers = Mutex::new(store);
        let cancellation = Arc::new(AtomicBool::new(false));
        let first_check = Cell::new(true);
        let result = execute(
            &root,
            &transfers,
            FileRequest::Commit { id: 1 },
            &[],
            &cancellation,
            || {
                // Skip the check before reserving the writer. The next check
                // runs inside the chunked hash with the store unlocked.
                if first_check.replace(false) {
                    return false;
                }
                let mut store = transfers
                    .try_lock()
                    .expect("verification holds the store lock");
                let listed = store.execute(
                    &root,
                    FileRequest::List {
                        path: RelativePath(vec![]),
                        after: None,
                    },
                    &[],
                    || false,
                );
                assert!(matches!(listed, Ok((FileReply::Page { .. }, _))));
                store
                    .execute(&root, FileRequest::Cancel { id: 2 }, &[], || false)
                    .unwrap();
                assert!(!cancellation.load(Ordering::Acquire));
                store
                    .execute(&root, FileRequest::Cancel { id: 1 }, &[], || false)
                    .unwrap();
                assert!(cancellation.load(Ordering::Acquire));
                false
            },
        );
        assert!(matches!(result, Err(FileError::Canceled)));
        assert_eq!(std::fs::read(&existing).unwrap(), b"existing");
        assert_eq!(std::fs::read_dir(directory.path()).unwrap().count(), 1);
    }

    #[test]
    fn receiver_abort_cancels_commit_and_cleans_the_staged_upload() {
        let directory = tempfile::tempdir().unwrap();
        let root = Root::open(directory.path()).unwrap();
        let mut store = TransferStore::default();
        let stamp = stage_upload(&root, &mut store, 1, b"data", Conflict::KeepBoth);
        let transfers = Mutex::new(store);
        let cancellation = Arc::new(AtomicBool::new(false));
        let before_hash = Cell::new(true);
        let result = TransferStore::commit_shared(&transfers, 1, &cancellation, || {
            if !before_hash.replace(false) {
                let mut store = transfers
                    .try_lock()
                    .expect("verification holds the store lock");
                assert_eq!(store.abort_active(Some(1)), Some(1));
            }
            false
        });
        assert!(matches!(result, Err(FileError::Canceled)));
        assert_eq!(std::fs::read_dir(directory.path()).unwrap().count(), 0);
        let mut store = transfers.into_inner().unwrap();
        let reopened = store.execute(
            &root,
            FileRequest::WriteOpen {
                id: 1,
                path: RelativePath(vec!["upload.bin".into()]),
                stamp,
                conflict: Conflict::KeepBoth,
            },
            &[],
            || false,
        );
        assert!(matches!(reopened, Err(FileError::Canceled)));
        stage_upload(&root, &mut store, 2, b"next file", Conflict::KeepBoth);
    }

    #[test]
    fn a_completed_upload_replays_the_same_name_after_reconnecting() {
        let directory = tempfile::tempdir().unwrap();
        let root = Root::open(directory.path()).unwrap();
        let mut store = TransferStore::default();
        let content = b"uploaded";
        let stamp = stage_upload(&root, &mut store, 1, content, Conflict::KeepBoth);
        let transfers = Mutex::new(store);
        for _ in 0..2 {
            let cancellation = Arc::new(AtomicBool::new(false));
            let result = execute(
                &root,
                &transfers,
                FileRequest::Commit { id: 1 },
                &[],
                &cancellation,
                || false,
            );
            assert!(
                matches!(result, Ok((FileReply::Complete { name: Some(name) }, _)) if name == "upload.bin")
            );
        }
        let opened = transfers.lock().unwrap().execute(
            &root,
            FileRequest::WriteOpen {
                id: 1,
                path: RelativePath(vec!["upload.bin".into()]),
                stamp,
                conflict: Conflict::KeepBoth,
            },
            &[],
            || false,
        );
        assert!(
            matches!(opened, Ok((FileReply::Destination { status: Opened::Complete { name: Some(name) } }, _)) if name == "upload.bin")
        );
        assert_eq!(
            std::fs::read(directory.path().join("upload.bin")).unwrap(),
            content
        );
        assert_eq!(std::fs::read_dir(directory.path()).unwrap().count(), 1);
    }
}
