use std::{
    collections::{BTreeMap, BTreeSet},
    ffi::CString,
    path::PathBuf,
    sync::{
        Arc, Mutex,
        atomic::{
            AtomicBool, AtomicU8,
            Ordering::{AcqRel, Acquire, Relaxed},
        },
    },
    time::{Duration, SystemTime, UNIX_EPOCH},
};

use futures_util::{
    StreamExt,
    stream::{self, FuturesOrdered},
};
use nexdesk_files::{
    Conflict, Entry, EntryKind, FileError, FileReply, FileRequest, Incoming, MAX_DIRECTORY_ENTRIES,
    MAX_ITEMS, MAX_TRANSFER_TASKS, Opened, Outgoing, Page, RelativePath, Root, Stamp, TransferMode,
};
use nexdesk_session::collaboration::Capabilities;
use nexdesk_store::{Store, TransferHistoryRecord};
use serde::{Deserialize, Serialize};
use tokio::{
    runtime::Handle,
    sync::{OwnedSemaphorePermit, Semaphore, watch},
    time::Instant,
};

use crate::{
    collaboration::{Context, FileFeatures, Link},
    cursor::{Post, post_integer, post_string},
    desktop::Target,
    rpc::{CallError, PendingReply, Rpc},
};

const RECONNECT: Duration = Duration::from_secs(22);
pub(crate) const METADATA_REQUEST: Duration = Duration::from_secs(15);
const TRANSFER_REQUEST: Duration = Duration::from_secs(120);
const MAX_PORTS: usize = 16;
pub(crate) const PIPELINE_DEPTH: usize = 16;
pub(crate) fn window(mode: TransferMode) -> usize {
    match mode {
        TransferMode::Legacy => PIPELINE_DEPTH,
        TransferMode::NativeV3 => 64.min(8 * 1024 * 1024 / nexdesk_core::NATIVE_FILE_PACKET_LIMIT),
    }
}

#[cfg(test)]
use nexdesk_files::BLOCK;

type Ports = Mutex<Vec<(i64, Post)>>;
static DOWNLOAD_PORTS: Ports = Mutex::new(Vec::new());
static DOWNLOAD_ROOT_PORTS: Ports = Mutex::new(Vec::new());
static TRANSFER_HISTORY_PORTS: Ports = Mutex::new(Vec::new());

/// # Safety
/// A non-null callback must be the process-lifetime Dart_PostCObject VM entry.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn nexdesk_m3_download_directory_port(port: i64, send: Option<Post>) -> bool {
    crate::ffi_guard(false, || register_port(&DOWNLOAD_PORTS, port, send))
}

/// # Safety
/// A non-null callback must be the process-lifetime Dart_PostCObject VM entry.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn nexdesk_m3_download_root_port(port: i64, send: Option<Post>) -> bool {
    crate::ffi_guard(false, || register_port(&DOWNLOAD_ROOT_PORTS, port, send))
}

/// # Safety
/// A non-null callback must be the process-lifetime Dart_PostCObject VM entry.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn nexdesk_m3_transfer_history_port(port: i64, send: Option<Post>) -> bool {
    crate::ffi_guard(false, || register_port(&TRANSFER_HISTORY_PORTS, port, send))
}

fn register_port(ports: &Ports, port: i64, send: Option<Post>) -> bool {
    let Ok(mut listeners) = ports.lock() else {
        return false;
    };
    if port <= 0 {
        return false;
    }
    listeners.retain(|(registered, _)| *registered != port);
    if let Some(send) = send {
        if listeners.len() == MAX_PORTS {
            listeners.remove(0);
        }
        listeners.push((port, send));
    }
    true
}

fn notify_ports(ports: &Ports, once: bool, send: impl Fn(i64, Post) -> bool) {
    let Ok(listeners) = ports.lock().map(|ports| ports.clone()) else {
        return;
    };
    for (port, post) in listeners.into_iter().rev() {
        if send(port, post) {
            if once {
                break;
            }
        } else if let Ok(mut listeners) = ports.lock() {
            listeners.retain(|&(p, _)| p != port);
        }
    }
}

pub(crate) fn notify_download_root(root: &str) {
    if let Ok(path) = CString::new(root) {
        notify_ports(&DOWNLOAD_ROOT_PORTS, false, |port, send| {
            post_string(port, send, &path)
        });
    }
}

pub(crate) fn notify_transfer_history() {
    notify_ports(&TRANSFER_HISTORY_PORTS, false, |port, send| {
        post_integer(port, send, 1)
    });
}

async fn notify_download_completed(directory: PathBuf) {
    // The preference can change during a download, including when the window
    // that submitted it has been closed.
    let _ = tokio::task::spawn_blocking(move || {
        if Store::open()
            .and_then(|store| store.workspace_preferences())
            .is_ok_and(|settings| settings.auto_open_download_dir)
            && let Some(text) = directory.to_str()
            && let Ok(path) = CString::new(text)
        {
            notify_ports(&DOWNLOAD_PORTS, true, |port, send| {
                post_string(port, send, &path)
            });
        }
    })
    .await;
}

pub(crate) struct Files {
    pub(crate) revision: crate::Revision,
    local: Mutex<Option<(String, Arc<Root>)>>,
    jobs: Mutex<BTreeMap<u64, Arc<Job>>>,
    pending_cancels: Mutex<BTreeSet<u64>>,
    confirmed_uploads: Mutex<BTreeMap<u64, Option<String>>>,
    flush_state: AtomicU8,
    #[cfg(test)]
    cancel_after_publish: std::sync::atomic::AtomicBool,
    gate: Arc<Semaphore>,
    target: Option<Target>,
}

// One cleanup worker per session, independent of the lifetime of any one link.
const IDLE: u8 = 0;
const RUNNING: u8 = 1;
const RERUN: u8 = 2;

struct FlushGuard(Arc<Context>);

impl Drop for FlushGuard {
    fn drop(&mut self) {
        let files = &self.0.files;
        // Only retry on a new registration or link, never just because a peer
        // failed to acknowledge the previous request.
        if files.flush_state.swap(IDLE, AcqRel) == RERUN {
            files.schedule_pending_cancel_flush(&self.0);
        }
    }
}

impl Files {
    pub fn new(target: Option<Target>) -> Self {
        static CLEANUP: std::sync::Once = std::sync::Once::new();
        CLEANUP.call_once(|| {
            let _ = std::thread::Builder::new()
                .name("transfer-cleanup".into())
                .spawn(nexdesk_files::cleanup_stale_transfers);
        });
        Self {
            revision: Default::default(),
            local: Mutex::new(None),
            jobs: Mutex::new(BTreeMap::new()),
            pending_cancels: Mutex::new(BTreeSet::new()),
            confirmed_uploads: Mutex::default(),
            flush_state: AtomicU8::new(IDLE),
            #[cfg(test)]
            cancel_after_publish: Default::default(),
            gate: Arc::new(Semaphore::new(1)),
            target,
        }
    }
}

#[derive(Clone, Copy, Debug, Deserialize, Serialize)]
#[serde(rename_all = "snake_case")]
pub(crate) enum Direction {
    Upload,
    Download,
}

impl Direction {
    fn as_str(self) -> &'static str {
        match self {
            Self::Upload => "upload",
            Self::Download => "download",
        }
    }

    fn permitted(self, grant: Capabilities, drop_only: bool) -> bool {
        if drop_only {
            return grant == Capabilities::FILE_DROP && matches!(self, Self::Upload);
        }
        match self {
            Self::Upload => grant.includes(Capabilities::FILE_WRITE),
            Self::Download => grant.includes(Capabilities::FILE_READ),
        }
    }

    fn permitted_on(self, link: &Link, drop_only: bool) -> bool {
        self.permitted(link.capabilities, drop_only)
            || matches!(
                (self, drop_only, link.quick_files.load(Relaxed)),
                (Self::Upload, true, 1 | 3) | (Self::Download, false, 3)
            )
    }

    fn is_download(self) -> bool {
        matches!(self, Self::Download)
    }
}

#[derive(Clone, Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct TransferSpec {
    direction: Direction,
    source: RelativePath,
    destination: RelativePath,
    items: Vec<String>,
    conflict: Conflict,
    // Indices in the original selection, not the directory listing. A v1
    // caller can still supply a single policy for its entire selection.
    #[serde(default)]
    replace_indices: Option<BTreeSet<usize>>,
}

impl TransferSpec {
    fn conflict_for(&self, name: &str) -> Conflict {
        if self.conflict == Conflict::Replace
            && let Some(confirmed) = &self.replace_indices
            && !confirmed
                .iter()
                .any(|&i| self.items.get(i).is_some_and(|item| item == name))
        {
            return Conflict::KeepBoth;
        }
        self.conflict
    }
}

#[derive(Clone, Copy, Deserialize, PartialEq)]
#[serde(rename_all = "snake_case")]
pub(crate) enum Control {
    Pause,
    Resume,
    Cancel,
}

#[derive(Clone, Copy, Debug, PartialEq, Serialize)]
#[serde(rename_all = "snake_case")]
enum Phase {
    Queued,
    Scanning,
    Transferring,
    Paused,
    Reconnecting,
    Complete,
    Skipped,
    Failed,
    Canceled,
}

impl Phase {
    fn terminal(self) -> bool {
        matches!(
            self,
            Self::Complete | Self::Skipped | Self::Failed | Self::Canceled
        )
    }
}

#[derive(Clone, Serialize)]
pub(crate) struct Progress {
    id: u64,
    direction: Direction,
    label: String,
    phase: Phase,
    error: Option<FileError>,
    bytes: u64,
    size: u64,
    completed: usize,
    skipped: u64,
    #[serde(default, skip_serializing_if = "is_zero")]
    omitted: u64,
    verified_files: u64,
    items: usize,
    local_directory: String,
    elapsed_secs: u64,
    #[serde(skip)]
    started: Option<Instant>,
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    commit_unconfirmed: bool,
}

fn is_zero(value: &u64) -> bool {
    *value == 0
}

impl Progress {
    // The label changes only when a completed item is recorded. Avoid
    // cloning path strings for every 12 KiB progress increment.
    fn counters(&self) -> (Phase, u64, u64, usize, u64, u64, usize, bool, bool) {
        (
            self.phase,
            self.bytes,
            self.size,
            self.completed,
            self.skipped,
            self.omitted,
            self.items,
            self.commit_unconfirmed,
            self.started.is_some(),
        )
    }

    fn set_plan(&mut self, plan: &FrozenPlan) {
        self.items = plan.items.len();
        self.size = plan.size;
        self.omitted = plan.omitted;
    }

    fn record(&mut self, outcome: &ItemOutcome, bytes: u64) {
        let skipped = matches!(outcome, ItemOutcome::Skipped);
        self.completed += usize::from(!skipped);
        self.skipped += u64::from(skipped);
        self.bytes = bytes;
        if let ItemOutcome::Written { size, name } = outcome {
            self.bytes = bytes.saturating_add(*size);
            self.verified_files += 1;
            if self.items == 1 {
                self.label.clone_from(name);
            }
        }
    }

    fn outcome(&self, error: Option<FileError>) -> (Phase, &'static str) {
        match error {
            None if self.omitted > 0 && self.verified_files == 0 => (Phase::Failed, "failed"),
            None if self.omitted > 0 => (Phase::Complete, "partial"),
            None if self.skipped > 0
                && self.skipped >= self.items as u64
                && self.verified_files == 0 =>
            {
                (Phase::Skipped, "skipped")
            }
            None if self.skipped > 0 => (Phase::Complete, "partial"),
            None => (Phase::Complete, "complete"),
            Some(FileError::Canceled) => (Phase::Canceled, "canceled"),
            Some(_) => (Phase::Failed, "failed"),
        }
    }
}

#[derive(Clone)]
enum ItemOutcome {
    Directory(RelativePath),
    Written { size: u64, name: String },
    Skipped,
}

#[derive(Clone)]
struct PendingUpload {
    source: RelativePath,
    id: u64,
    size: u64,
}

// One ledger per original selection, shared by its retry attempts. Directory
// outcomes store the actual destination, including any KeepBoth suffix.
#[derive(Default)]
struct ResumeState {
    plan: Option<Arc<FrozenPlan>>,
    confirmed: BTreeMap<Vec<String>, ItemOutcome>,
    unconfirmed: Option<PendingUpload>,
}

impl ResumeState {
    fn confirm(&mut self, id: u64, name: Option<&str>) {
        if let Some(previous) = self.unconfirmed.take_if(|pending| pending.id == id) {
            let outcome = match name {
                Some(name) => ItemOutcome::Written {
                    size: previous.size,
                    name: name.to_owned(),
                },
                None => ItemOutcome::Skipped,
            };
            self.confirmed.insert(previous.source.0, outcome);
        }
    }
}

struct Job {
    revision: crate::Revision,
    // A delivery to the inbox must not resume in the file manager's share.
    quick_link: Option<Arc<AtomicU8>>,
    drop_only: bool,
    resume: Arc<Mutex<ResumeState>>,
    progress: Mutex<Progress>,
    action: watch::Sender<Control>,
    discard_partial: Arc<AtomicBool>,
    spec: TransferSpec,
    root: Arc<Root>,
    local_base: PathBuf,
}

impl Job {
    fn update(&self, apply: impl FnOnce(&mut Progress)) {
        if let Ok(mut state) = self.progress.lock() {
            let before = state.counters();
            apply(&mut state);
            if before != state.counters() {
                self.revision.changed();
            }
        }
    }

    fn phase(&self, phase: Phase) {
        self.update(|state| {
            if !state.phase.terminal() {
                state.phase = phase;
            }
        });
    }

    fn finish(
        &self,
        error: Option<FileError>,
        target: Option<&Target>,
    ) -> Option<TransferHistoryRecord> {
        let resume = self.resume.lock().ok()?;
        let mut progress = self.progress.lock().ok()?;
        if progress.phase.terminal() {
            return None;
        }
        let mut error = error;
        // A queued retry can be canceled before it gets a slot to reconcile
        // the previous attempt. Preserve every known publication in that case.
        if progress.items == 0
            && let Some(plan) = &resume.plan
        {
            progress.set_plan(plan);
            for outcome in resume.confirmed.values() {
                let bytes = progress.bytes;
                progress.record(outcome, bytes);
            }
            progress.commit_unconfirmed = resume.unconfirmed.is_some();
            if progress.commit_unconfirmed && error == Some(FileError::Canceled) {
                error = Some(FileError::Disconnected);
            } else if resume.confirmed.len() == plan.items.len() {
                error = None;
            }
        }
        let (phase, status) = progress.outcome(error);
        progress.phase = phase;
        self.revision.changed();
        progress.error = error.or_else(|| (phase == Phase::Failed).then_some(FileError::Invalid));
        progress.commit_unconfirmed &= matches!(
            error,
            Some(FileError::Disconnected | FileError::Timeout | FileError::Invalid)
        );
        progress.elapsed_secs = progress
            .started
            .map_or(0, |started| started.elapsed().as_secs());
        Some(self.history_record(&progress, target?, status))
    }

    fn history_record(
        &self,
        progress: &Progress,
        target: &Target,
        status: &str,
    ) -> TransferHistoryRecord {
        let device_id = target.history_device_id();
        let remote = if progress.direction.is_download() {
            &self.spec.source
        } else {
            &self.spec.destination
        };
        TransferHistoryRecord {
            timestamp_secs: SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .unwrap_or_default()
                .as_secs(),
            direction: progress.direction.as_str().to_owned(),
            file_name: progress.label.clone(),
            device_label: device_id.clone(),
            device_id,
            size_bytes: if progress.error.is_none() {
                progress.bytes
            } else {
                progress.size
            },
            elapsed_secs: progress.elapsed_secs,
            status: status.into(),
            local_path: progress.local_directory.clone(),
            remote_path: remote.0.join("/"),
        }
    }

    fn canceled(&self, context: &Context) -> bool {
        *self.action.borrow() == Control::Cancel
            || context.ended.load(Relaxed)
            || self.quick_link.as_ref().is_some_and(|pinned| {
                !context.link().is_some_and(|link| {
                    Arc::ptr_eq(pinned, &link.quick_files)
                        && self.spec.direction.permitted_on(&link, self.drop_only)
                })
            })
    }

    fn committing(&self) -> bool {
        self.progress
            .lock()
            .is_ok_and(|status| status.commit_unconfirmed)
    }

    fn dispatching(&self, context: &Context) -> bool {
        let running = *self.action.borrow() == Control::Resume;
        running && !self.canceled(context)
    }

    fn cancel(&self) {
        self.action.send_replace(Control::Cancel);
    }

    async fn wait_canceled(&self, context: &Context) {
        let mut action = self.action.subscribe();
        let _ = action
            .wait_for(|action| *action == Control::Cancel || context.ended.load(Relaxed))
            .await;
    }

    // Only for work that can be dropped before publication.
    async fn interruptible<T, E: From<FileError>>(
        &self,
        context: &Context,
        work: impl Future<Output = Result<T, E>>,
    ) -> Result<T, E> {
        tokio::select! {
            biased;
            _ = self.wait_canceled(context) => Err(FileError::Canceled.into()),
            result = work => result,
        }
    }

    // Pausing a file stream is safe only after all in-flight replies are drained.
    fn check_stream(&self, context: &Context) -> Result<(), TransferError> {
        if self.canceled(context) {
            return Err(FileError::Canceled.into());
        }
        if *self.action.borrow() == Control::Pause {
            return Err(TransferError::Paused);
        }
        Ok(())
    }
}

impl Files {
    pub fn retry(&self, context: Arc<Context>, id: u64) -> Result<u64, FileError> {
        let job = self
            .jobs
            .lock()
            .map_err(|_| FileError::Io)?
            .get(&id)
            .cloned()
            .ok_or(FileError::Missing)?;
        let phase = job.progress.lock().map_err(|_| FileError::Io)?.phase;
        if job.quick_link.as_ref().is_some_and(|pinned| {
            !context
                .link()
                .is_some_and(|link| Arc::ptr_eq(pinned, &link.quick_files))
        }) {
            return Err(FileError::Disconnected);
        }
        if !matches!(phase, Phase::Failed | Phase::Canceled) {
            return Err(FileError::Denied);
        }
        self.start_at(
            context,
            job.spec.clone(),
            job.root.clone(),
            job.local_base.clone(),
            job.resume.clone(),
            job.drop_only,
        )
    }

    pub async fn set_root(&self, path: String) -> Result<(), FileError> {
        self.pin_root(path, false).await
    }

    pub async fn set_inbox_root(&self, path: String) -> Result<(), FileError> {
        self.pin_root(path, true).await
    }

    async fn pin_root(&self, path: String, default_inbox: bool) -> Result<(), FileError> {
        if path.is_empty() || path.len() > 2048 {
            return Err(FileError::Invalid);
        }
        let selected = PathBuf::from(&path);
        let root = disk(move || {
            if default_inbox {
                Root::open_default_inbox(Some(&selected))
            } else {
                Root::open(&selected)
            }
        })
        .await?;
        let mut local = self.local.lock().map_err(|_| FileError::Io)?;
        let changed = local.as_ref().is_none_or(|(label, _)| *label != path);
        *local = Some((path, Arc::new(root)));
        if changed {
            self.revision.changed();
        }
        Ok(())
    }

    pub fn root_label(&self) -> Option<String> {
        self.local
            .lock()
            .ok()?
            .as_ref()
            .map(|(label, _)| label.clone())
    }

    fn root(&self) -> Result<Arc<Root>, FileError> {
        self.local
            .lock()
            .map_err(|_| FileError::Io)?
            .as_ref()
            .map(|(_, root)| root.clone())
            .ok_or(FileError::Denied)
    }

    pub async fn list(
        &self,
        context: &Context,
        remote: bool,
        path: RelativePath,
        after: Option<String>,
    ) -> Result<Page, FileError> {
        if remote {
            let link = context
                .link()
                .filter(|link| {
                    link.capabilities.any_files() && link.capabilities != Capabilities::FILE_DROP
                })
                .ok_or(FileError::Denied)?;
            let pipe = link.files.ok_or(FileError::Disconnected)?;
            let root = path.0.is_empty() && after.is_none();
            let page = page(context, &pipe, path, after)
                .await
                .map_err(TransferError::file)?;
            if root {
                *link.remote_upload.lock().map_err(|_| FileError::Io)? = default_upload(&page);
            }
            Ok(page)
        } else {
            let root = self.root()?;
            disk(move || root.page(&path, after.as_deref())).await
        }
    }

    // A partial listing cannot establish which selected names already exist.
    // Use the negotiated stat operation and never walk a large directory here.
    pub async fn target_conflicts(
        &self,
        context: &Context,
        remote: bool,
        path: RelativePath,
        items: Vec<String>,
    ) -> Result<Option<Vec<usize>>, FileError> {
        if items.is_empty() || items.len() > 128 {
            return Err(FileError::Limit);
        }
        let children = items
            .into_iter()
            .map(|name| path.child(name))
            .collect::<Result<Vec<_>, _>>()?;
        if !remote {
            let root = self.root()?;
            return disk(move || {
                let mut found = Vec::new();
                for (index, child) in children.iter().enumerate() {
                    match root.stat(child) {
                        Ok(_) => found.push(index),
                        Err(FileError::Missing) => {}
                        Err(error) => return Err(error),
                    }
                }
                Ok(Some(found))
            })
            .await;
        }
        let link = context
            .link()
            .filter(|link| {
                link.capabilities.any_files() && link.capabilities != Capabilities::FILE_DROP
            })
            .ok_or(FileError::Denied)?;
        if !link.file_features.stat_and_suspend {
            // Never send an unknown request variant to an older peer.
            return Ok(None);
        }
        let pipe = &link.files.ok_or(FileError::Disconnected)?;
        let mut calls = stream::iter(children.into_iter().enumerate().map(
            |(index, child)| async move {
                let request = FileRequest::Stat {
                    path: child.clone(),
                };
                let found = match call(context, pipe, &request, Vec::new()).await {
                    Ok((FileReply::Stat { entry }, _)) if child.0.last() == Some(&entry.name) => {
                        true
                    }
                    Ok(_) => return Err(FileError::Invalid),
                    Err(TransferError::File(FileError::Missing)) => false,
                    Err(error) => return Err(error.file()),
                };
                Ok(found.then_some(index))
            },
        ))
        .buffered(PIPELINE_DEPTH);
        let mut found = Vec::new();
        while let Some(result) = calls.next().await {
            found.extend(result?);
        }
        Ok(Some(found))
    }

    pub async fn create_directory(
        &self,
        context: &Context,
        remote: bool,
        path: RelativePath,
        conflict: Conflict,
    ) -> Result<Option<String>, FileError> {
        path.validate()?;
        if !remote {
            let root = self.root()?;
            return disk(move || root.create_directory(&path, conflict)).await;
        }
        match Self::modify_remote(
            context,
            FileRequest::Directory {
                id: context.next(),
                path,
                conflict,
            },
        )
        .await?
        {
            FileReply::Directory { name } => Ok(name),
            _ => Err(FileError::Invalid),
        }
    }

    pub async fn rename_remote(
        &self,
        context: &Context,
        from: RelativePath,
        to: RelativePath,
    ) -> Result<(), FileError> {
        from.validate()?;
        to.validate()?;
        match Self::modify_remote(context, FileRequest::Rename { from, to }).await? {
            FileReply::Renamed => Ok(()),
            _ => Err(FileError::Invalid),
        }
    }

    pub async fn delete_remote(
        &self,
        context: &Context,
        path: RelativePath,
    ) -> Result<(), FileError> {
        path.validate()?;
        match Self::modify_remote(context, FileRequest::Delete { path }).await? {
            FileReply::Deleted => Ok(()),
            _ => Err(FileError::Invalid),
        }
    }

    async fn modify_remote(
        context: &Context,
        request: FileRequest,
    ) -> Result<FileReply, FileError> {
        context.files.flush_pending_cancels_on_link(context).await?;
        let link = context
            .link()
            .filter(|link| link.capabilities.includes(Capabilities::FILE_WRITE))
            .ok_or(FileError::Denied)?;
        if !link.file_features.file_changes
            && !matches!(
                &request,
                FileRequest::Directory {
                    conflict: Conflict::KeepBoth | Conflict::Skip,
                    ..
                }
            )
        {
            return Err(FileError::Denied);
        }
        let pipe = link.files.ok_or(FileError::Disconnected)?;
        let (reply, _) = call(context, &pipe, &request, Vec::new())
            .await
            .map_err(TransferError::file)?;
        Ok(reply)
    }

    pub async fn modify_local(
        &self,
        context: Arc<Context>,
        request: FileRequest,
    ) -> Result<(), FileError> {
        let root = self.root()?;
        let permit = self
            .gate
            .clone()
            .try_acquire_owned()
            .map_err(|_| FileError::Busy)?;
        // Paused jobs release the gate but still depend on their planned paths.
        let directory_allowed = !self.busy();
        disk(move || {
            let _permit = permit;
            let canceled = || context.ended.load(Relaxed);
            match request {
                FileRequest::Rename { from, to } => {
                    root.rename(&from, &to, directory_allowed, canceled)
                }
                FileRequest::Delete { path } => root.delete(&path, canceled),
                _ => Err(FileError::Invalid),
            }
        })
        .await
    }

    pub fn snapshot(&self) -> Vec<Progress> {
        self.jobs
            .lock()
            .map(|jobs| {
                jobs.values()
                    .filter_map(|job| {
                        let mut view = job.progress.lock().ok()?.clone();
                        if !view.phase.terminal()
                            && let Some(started) = view.started
                        {
                            view.elapsed_secs = started.elapsed().as_secs();
                        }
                        Some(view)
                    })
                    .collect()
            })
            .unwrap_or_default()
    }

    pub fn clear_finished(&self, complete_only: bool) -> Result<(), FileError> {
        let mut jobs = self.jobs.lock().map_err(|_| FileError::Io)?;
        let before = jobs.len();
        jobs.retain(|_, job| {
            !job.progress.lock().is_ok_and(|task| {
                if complete_only {
                    matches!(task.phase, Phase::Complete | Phase::Skipped)
                } else {
                    task.phase.terminal()
                }
            })
        });
        if before != jobs.len() {
            self.revision.changed();
        }
        Ok(())
    }

    pub fn has_pending_cancels(&self) -> bool {
        !self
            .pending_cancels
            .lock()
            .is_ok_and(|pending| pending.is_empty())
    }

    pub fn schedule_pending_cancel_flush(&self, context: &Arc<Context>) {
        if context.ended.load(Relaxed)
            || !self.has_pending_cancels()
            || context
                .link()
                .and_then(|link| link.files)
                .is_none_or(|pipe| pipe.closed())
        {
            return;
        }
        let Ok(runtime) = Handle::try_current() else {
            return;
        };
        // Claim the worker or request its next pass in one modification order.
        if self.flush_state.fetch_update(AcqRel, Acquire, |state| {
            Some(if state == IDLE { RUNNING } else { RERUN })
        }) != Ok(IDLE)
        {
            return;
        }
        let guard = FlushGuard(context.clone());
        runtime.spawn(async move {
            let context = &guard.0;
            let _ = context.files.flush_pending_cancels_on_link(context).await;
            drop(guard);
        });
    }

    pub async fn flush_pending_cancels_on_link(&self, context: &Context) -> Result<(), FileError> {
        if context.ended.load(Relaxed) {
            return Err(FileError::Disconnected);
        }
        if !self.has_pending_cancels() {
            return Ok(());
        }
        let _permit = self
            .gate
            .acquire()
            .await
            .map_err(|_| FileError::Disconnected)?;
        if context.ended.load(Relaxed) {
            return Err(FileError::Disconnected);
        }
        if !self.has_pending_cancels() {
            return Ok(());
        }
        let pipe = context
            .link()
            .and_then(|link| link.files)
            .filter(|pipe| !pipe.closed())
            .ok_or(FileError::Disconnected)?;
        self.flush_pending_cancels(context, &pipe)
            .await
            .map_err(TransferError::file)
    }

    async fn send_cancel(
        &self,
        context: &Context,
        pipe: &Rpc,
        id: u64,
    ) -> Result<(), TransferError> {
        match request_cancel(context, pipe, id).await? {
            FileReply::Complete { name } if id != 0 => {
                // A cleanup may learn the result before the user chooses Retry.
                let mut confirmed = self.confirmed_uploads.lock().map_err(|_| FileError::Io)?;
                if confirmed.len() >= MAX_TRANSFER_TASKS * 4 && !confirmed.contains_key(&id) {
                    confirmed.pop_first();
                }
                confirmed.insert(id, name.clone());
                drop(confirmed);
                let jobs = self.jobs.lock().map_err(|_| FileError::Io)?;
                for job in jobs.values() {
                    job.resume
                        .lock()
                        .map_err(|_| FileError::Io)?
                        .confirm(id, name.as_deref());
                }
            }
            FileReply::Canceled => {}
            _ => return Err(FileError::Invalid.into()),
        }
        if id != 0 {
            self.pending_cancels
                .lock()
                .map_err(|_| FileError::Io)?
                .remove(&id);
        }
        Ok(())
    }

    async fn flush_pending_cancels(
        &self,
        context: &Context,
        pipe: &Rpc,
    ) -> Result<(), TransferError> {
        let ids = self
            .pending_cancels
            .lock()
            .map_err(|_| FileError::Io)?
            .iter()
            .copied()
            .collect::<Vec<_>>();
        // One invalid acknowledgement must not strand other parked writers.
        let mut result = Ok(());
        for id in ids {
            match self.send_cancel(context, pipe, id).await {
                Err(TransferError::Lost) => return Err(TransferError::Lost),
                Err(error) if result.is_ok() => result = Err(error),
                _ => {}
            }
        }
        result
    }

    pub fn busy(&self) -> bool {
        !self.jobs.lock().is_ok_and(|jobs| {
            jobs.values()
                .all(|job| job.progress.lock().is_ok_and(|task| task.phase.terminal()))
        })
    }

    // A paused job waits on its action channel, not on transport updates.
    // Wake just the affected jobs. Independent deliveries and managers have
    // their own reconnect semantics, and 3 -> 1 still permits uploads.
    pub(crate) fn retire_revoked_quick(&self, link: &Link) {
        if let Ok(jobs) = self.jobs.lock() {
            for job in jobs.values() {
                if job
                    .quick_link
                    .as_ref()
                    .is_some_and(|owner| Arc::ptr_eq(owner, &link.quick_files))
                    && !job.spec.direction.permitted_on(link, job.drop_only)
                {
                    job.cancel();
                }
            }
        }
    }

    pub fn cancel_all(&self) {
        let mut records = Vec::new();
        if let Ok(jobs) = self.jobs.lock() {
            records.extend(jobs.values().filter_map(|job| {
                // When the session itself is torn down, no further reply is
                // guaranteed. A pending publish cannot be reported as undone.
                let error = if *job.action.borrow() == Control::Cancel && !job.committing() {
                    FileError::Canceled
                } else {
                    FileError::Disconnected
                };
                job.cancel();
                job.finish(Some(error), self.target.as_ref())
            }));
        }
        if let Some(target) = &self.target {
            persist_history(target.clone(), records);
        }
    }

    pub fn control(&self, id: u64, control: Control) -> Result<(), FileError> {
        let jobs = self.jobs.lock().map_err(|_| FileError::Io)?;
        let job = jobs.get(&id).ok_or(FileError::Missing)?;
        if control == Control::Cancel {
            job.discard_partial.store(true, Relaxed);
        }
        job.action.send_if_modified(|action| {
            if *action == Control::Cancel || *action == control {
                return false;
            }
            *action = control;
            true
        });
        Ok(())
    }

    pub fn start(&self, context: Arc<Context>, spec: TransferSpec) -> Result<u64, FileError> {
        let (label, root) = self
            .local
            .lock()
            .map_err(|_| FileError::Io)?
            .clone()
            .ok_or(FileError::Denied)?;
        // A pane-relative selection never represents an approved delivery.
        self.start_at(
            context,
            spec,
            root,
            PathBuf::from(label),
            Arc::default(),
            false,
        )
    }

    // Staging for a shell paste must not change the viewer's usual local
    // directory (or be redirected by a simultaneous manual download).
    pub async fn stage_download(
        &self,
        context: Arc<Context>,
        spec: TransferSpec,
        path: String,
    ) -> Result<u64, FileError> {
        let link = context.link().ok_or(FileError::Disconnected)?;
        if path.len() > 2048 || !spec.direction.is_download() || link.quick_files.load(Relaxed) != 3
        {
            return Err(FileError::Denied);
        }
        let base = PathBuf::from(path);
        if !base.is_absolute() {
            return Err(FileError::Invalid);
        }
        let selected = base.clone();
        let root = disk(move || Root::open(&selected)).await?;
        if !context
            .link()
            .is_some_and(|current| Arc::ptr_eq(&current.quick_files, &link.quick_files))
        {
            return Err(FileError::Disconnected);
        }
        self.start_at(context, spec, Arc::new(root), base, Arc::default(), false)
    }

    pub async fn upload_path(
        &self,
        context: Arc<Context>,
        path: String,
        destination: RelativePath,
        conflict: Conflict,
    ) -> Result<u64, FileError> {
        let link = context.link().ok_or(FileError::Denied)?;
        let drop_only =
            link.capabilities == Capabilities::FILE_DROP || link.quick_files.load(Relaxed) != 0;
        if !Direction::Upload.permitted_on(&link, drop_only) {
            return Err(FileError::Denied);
        }
        let (parent, name) = picked_path(path)?;
        let destination = if drop_only {
            if !destination.0.is_empty() || conflict == Conflict::Replace {
                return Err(FileError::Denied);
            }
            destination
        } else if destination.0.is_empty() {
            let known = link
                .remote_upload
                .lock()
                .map_err(|_| FileError::Io)?
                .clone();
            if let Some(known) = known {
                known
            } else {
                let pipe = link.files.as_ref().ok_or(FileError::Disconnected)?;
                let root = page(&context, pipe, RelativePath::default(), None)
                    .await
                    .map_err(TransferError::file)?;
                let known = default_upload(&root).ok_or(FileError::ChooseDirectory)?;
                *link.remote_upload.lock().map_err(|_| FileError::Io)? = Some(known.clone());
                known
            }
        } else {
            destination
        };
        let selected = parent.clone();
        let root = Arc::new(disk(move || Root::open(&selected)).await?);
        if !context
            .link()
            .is_some_and(|current| Arc::ptr_eq(&current.remote_upload, &link.remote_upload))
        {
            return Err(FileError::Disconnected);
        }
        let spec = TransferSpec {
            direction: Direction::Upload,
            source: RelativePath::default(),
            destination,
            items: vec![name],
            conflict,
            replace_indices: None,
        };
        self.start_at(context, spec, root, parent, Arc::default(), drop_only)
    }

    fn start_at(
        &self,
        context: Arc<Context>,
        spec: TransferSpec,
        root: Arc<Root>,
        local_base: PathBuf,
        resume: Arc<Mutex<ResumeState>>,
        drop_only: bool,
    ) -> Result<u64, FileError> {
        spec.source.validate()?;
        spec.destination.validate()?;
        let first = spec.items.first().ok_or(FileError::Invalid)?;
        if spec.items.len() > 128
            || spec.replace_indices.as_ref().is_some_and(|indices| {
                spec.conflict != Conflict::Replace || indices.iter().any(|&i| i >= spec.items.len())
            })
            || spec.items.iter().collect::<BTreeSet<_>>().len() != spec.items.len()
        {
            return Err(FileError::Invalid);
        }
        for item in &spec.items {
            spec.source.child(item.clone())?;
        }
        let link = context.link().ok_or(FileError::Disconnected)?;
        if (!spec.direction.is_download()
            && spec.conflict == Conflict::Replace
            && !link.file_features.file_changes)
            || !spec.direction.permitted_on(&link, drop_only)
        {
            return Err(FileError::Denied);
        }
        let quick_link = (link.quick_files.load(Relaxed) != 0).then(|| link.quick_files.clone());
        if quick_link.is_some()
            && (spec.conflict != Conflict::KeepBoth
                || !spec.destination.0.is_empty()
                || spec.items.len() > 32
                || (spec.direction.is_download()
                    && !matches!(spec.source.0.as_slice(),[key] if key.starts_with("copy-"))))
        {
            return Err(FileError::Denied);
        }
        let mut directory = local_base.clone();
        if spec.direction.is_download() {
            directory.extend(&spec.destination.0);
        } else {
            directory.extend(&spec.source.0);
        }
        let download_directory = spec.direction.is_download().then(|| directory.clone());
        let mut jobs = self.jobs.lock().map_err(|_| FileError::Io)?;
        if context.ended.load(Relaxed) {
            return Err(FileError::Disconnected);
        }
        if jobs.values().any(|job| {
            Arc::ptr_eq(&job.resume, &resume)
                && !job.progress.lock().is_ok_and(|p| p.phase.terminal())
        }) {
            return Err(FileError::Busy);
        }
        if jobs.len() >= MAX_TRANSFER_TASKS {
            let oldest = jobs
                .iter()
                .find(|(_, job)| {
                    job.progress
                        .lock()
                        .is_ok_and(|status| status.phase.terminal())
                })
                .map(|(id, _)| *id)
                .ok_or(FileError::Limit)?;
            jobs.remove(&oldest);
        }
        let id = context.next();
        let commit_unconfirmed = resume
            .lock()
            .map_err(|_| FileError::Io)?
            .unconfirmed
            .is_some();
        let job = Arc::new(Job {
            revision: self.revision.clone(),
            quick_link,
            drop_only,
            resume,
            progress: Mutex::new(Progress {
                id,
                direction: spec.direction,
                label: first.clone(),
                phase: Phase::Queued,
                error: None,
                bytes: 0,
                size: 0,
                completed: 0,
                skipped: 0,
                omitted: 0,
                verified_files: 0,
                items: 0,
                local_directory: directory.to_string_lossy().into_owned(),
                elapsed_secs: 0,
                started: None,
                commit_unconfirmed,
            }),
            action: watch::Sender::new(Control::Resume),
            discard_partial: Arc::default(),
            spec: spec.clone(),
            root: root.clone(),
            local_base,
        });
        jobs.insert(id, job.clone());
        self.revision.changed();
        let target = self.target.clone();
        tokio::spawn(async move {
            let result = Work {
                context,
                job: job.clone(),
                root,
                spec,
                slot: None,
            }
            .run()
            .await;
            // finish is the sole terminal transition, also for a queued cancellation.
            if let Some(record) = job.finish(result.err(), target.as_ref())
                && let Some(target) = target
            {
                persist_history(target, vec![record]);
            }
            if let (Ok(true), Some(directory)) = (result, download_directory)
                && job
                    .progress
                    .lock()
                    .is_ok_and(|p| p.phase == Phase::Complete)
            {
                notify_download_completed(directory).await;
            }
        });
        Ok(id)
    }
}

fn persist_history(target: Target, records: Vec<TransferHistoryRecord>) {
    if records.is_empty() {
        return;
    }
    let Ok(runtime) = Handle::try_current() else {
        return;
    };
    // Keep SQLite off the connection loop. Blocking jobs finish even if the viewer runtime closes.
    runtime.spawn_blocking(move || {
        let Ok(store) = Store::open() else { return };
        let label = target.history_device_label(&store, &records[0].device_id);
        append_history(&store, records, label);
    });
}

fn append_history(store: &Store, records: Vec<TransferHistoryRecord>, label: Option<String>) {
    let label = label.filter(|label| !label.is_empty());
    let mut changed = false;
    for mut record in records {
        if let Some(label) = &label {
            record.device_label.clone_from(label);
        }
        changed |= store.append_transfer_history(&record).is_ok();
    }
    if changed {
        notify_transfer_history();
    }
}

fn default_upload(page: &Page) -> Option<RelativePath> {
    if page.scope == Some(nexdesk_files::FileAccessScope::FullSystem) {
        page.default_upload.clone()
    } else {
        Some(RelativePath::default())
    }
}

fn picked_path(path: String) -> Result<(PathBuf, String), FileError> {
    if path.len() > 2048 {
        return Err(FileError::Invalid);
    }
    let path = PathBuf::from(path);
    if !path.is_absolute() {
        return Err(FileError::Invalid);
    }
    let name = path
        .file_name()
        .and_then(|name| name.to_str())
        .ok_or(FileError::Invalid)?;
    let parent = path.parent().ok_or(FileError::Invalid)?;
    RelativePath::default().child(name.to_owned())?;
    Ok((parent.to_owned(), name.to_owned()))
}

enum UploadStep<'a> {
    Complete(Option<String>),
    Committing(PendingReply<'a>),
}

struct Work {
    context: Arc<Context>,
    job: Arc<Job>,
    root: Arc<Root>,
    spec: TransferSpec,
    slot: Option<OwnedSemaphorePermit>,
}

struct FrozenPlan {
    items: Vec<Item>,
    omitted: u64,
    size: u64,
}

struct Item {
    // A delivery claim is consumed once per approved item. Retrying an
    // interrupted job must reuse the ID from its frozen selection.
    delivery_id: Option<u64>,
    source: RelativePath,
    entry: Entry,
    parent: Option<usize>,
    conflict: Conflict,
}

impl Work {
    async fn ready(&mut self, phase: Phase) -> Result<(), FileError> {
        if self.slot.is_some() && self.job.dispatching(&self.context) {
            self.job.phase(phase);
            return Ok(());
        }
        let mut action = self.job.action.subscribe();
        loop {
            let current = *action.borrow_and_update();
            if current == Control::Cancel || self.job.canceled(&self.context) {
                return Err(FileError::Canceled);
            }
            if current == Control::Pause {
                self.slot = None;
                self.job.phase(Phase::Paused);
                action.changed().await.map_err(|_| FileError::Canceled)?;
            } else if self.slot.is_none() {
                self.job.phase(Phase::Queued);
                // A single watch wakes on both cancellation and a queued pause.
                // Recheck the state after acquisition before touching either side.
                tokio::select! {
                    biased;
                    changed = action.changed() => changed.map_err(|_| FileError::Canceled)?,
                    permit = self.context.files.gate.clone().acquire_owned() => {
                        self.slot = Some(permit.map_err(|_| FileError::Canceled)?);
                    }
                }
            } else {
                self.job.update(|status| {
                    status.started.get_or_insert_with(Instant::now);
                });
                self.job.phase(phase);
                return Ok(());
            }
        }
    }

    async fn run(mut self) -> Result<bool, FileError> {
        self.ready(Phase::Scanning).await?;
        self.resolve_previous_upload().await?;
        let job = self.job.clone();
        let frozen = job.resume.lock().map_err(|_| FileError::Io)?.plan.clone();
        let plan = if let Some(frozen) = frozen {
            frozen
        } else {
            // Never publish a truncated scan. Every retry shares this exact
            // selection and parent ordering, even if the source has changed.
            let context = self.context.clone();
            let plan = Arc::new(job.interruptible(&context, self.plan()).await?);
            job.resume.lock().map_err(|_| FileError::Io)?.plan = Some(plan.clone());
            plan
        };
        self.job.update(|status| status.set_plan(&plan));
        let root_destination = self.spec.destination.clone();
        let mut destinations: Vec<Option<RelativePath>> = Vec::with_capacity(plan.items.len());
        let mut completed_bytes = 0u64;
        let mut saved_download = false;
        for item in &plan.items {
            let directory = match item.parent {
                Some(parent) => destinations.get(parent).and_then(Option::as_ref),
                None => Some(&root_destination),
            };
            let previous = self
                .job
                .resume
                .lock()
                .map_err(|_| FileError::Io)?
                .confirmed
                .get(&item.source.0)
                .cloned();
            let outcome = if let Some(previous) = previous {
                previous
            } else {
                self.ready(Phase::Transferring).await?;
                let outcome = self.transfer_item(item, directory, completed_bytes).await?;
                saved_download |=
                    self.spec.direction.is_download() && !matches!(outcome, ItemOutcome::Skipped);
                self.job
                    .resume
                    .lock()
                    .map_err(|_| FileError::Io)?
                    .confirmed
                    .insert(item.source.0.clone(), outcome.clone());
                outcome
            };
            destinations.push(match &outcome {
                ItemOutcome::Directory(path) => Some(path.clone()),
                _ => None,
            });
            self.job.update(|status| {
                status.commit_unconfirmed = false;
                status.record(&outcome, completed_bytes);
                completed_bytes = status.bytes;
            });
        }
        Ok(saved_download)
    }

    async fn transfer_item(
        &mut self,
        item: &Item,
        parent: Option<&RelativePath>,
        base: u64,
    ) -> Result<ItemOutcome, FileError> {
        let Some(parent) = parent else {
            // The entire parent directory was skipped.
            return Ok(ItemOutcome::Skipped);
        };
        let path = parent.child(item.entry.name.clone())?;
        if item.entry.kind == EntryKind::Directory {
            return match self.directory(path, item).await? {
                Some(name) => Ok(ItemOutcome::Directory(parent.child(name)?)),
                None => Ok(ItemOutcome::Skipped),
            };
        }
        let written = match self.spec.direction {
            Direction::Upload => self.upload(item, path, base).await?,
            Direction::Download => self.download(item, path, base).await?,
        };
        Ok(match written {
            Some((size, name)) => ItemOutcome::Written { size, name },
            None => ItemOutcome::Skipped,
        })
    }

    // Resolve before scanning or opening another writer. The gate serializes
    // this probe with automatic cleanup and ordinary file operations.
    async fn resolve_previous_upload(&self) -> Result<(), FileError> {
        let Some(previous) = self
            .job
            .resume
            .lock()
            .map_err(|_| FileError::Io)?
            .unconfirmed
            .clone()
        else {
            return Ok(());
        };
        self.job.update(|status| status.commit_unconfirmed = true);
        let files = &self.context.files;
        let id = previous.id;
        let cached = files
            .confirmed_uploads
            .lock()
            .map_err(|_| FileError::Io)?
            .remove(&id);
        let published = if cached.is_some() {
            cached
        } else {
            let link = self.context.link().ok_or(FileError::Disconnected)?;
            if !self.spec.direction.permitted_on(&link, self.job.drop_only) {
                return Err(FileError::Denied);
            }
            if self.job.quick_link.is_none() && !link.file_features.cancel_reports_commit {
                // Legacy Canceled cannot distinguish an aborted writer from
                // an already published file. Never blindly overwrite it.
                return Err(FileError::Invalid);
            }
            let pipe = link.files.ok_or(FileError::Disconnected)?;
            files
                .pending_cancels
                .lock()
                .map_err(|_| FileError::Io)?
                .remove(&id);
            match request_cancel(&self.context, &pipe, id).await {
                Ok(FileReply::Complete { name }) => Some(name),
                Ok(FileReply::Canceled) => None,
                error => {
                    self.remember_cancel(id);
                    return Err(match error {
                        Err(TransferError::Lost) => FileError::Disconnected,
                        Err(TransferError::File(FileError::Timeout)) => FileError::Timeout,
                        _ => FileError::Invalid,
                    });
                }
            }
        };
        let mut resume = self.job.resume.lock().map_err(|_| FileError::Io)?;
        if let Some(name) = published {
            resume.confirm(id, name.as_deref());
        } else {
            resume.unconfirmed = None;
        }
        drop(resume);
        self.job.update(|status| status.commit_unconfirmed = false);
        Ok(())
    }

    async fn selected(&mut self) -> Result<Vec<Entry>, FileError> {
        let path = self.spec.source.clone();
        let mut entries = Vec::with_capacity(self.spec.items.len());
        for name in self.spec.items.clone() {
            self.ready(Phase::Scanning).await?;
            let child = path.child(name.clone())?;
            let entry = if self.spec.direction.is_download() {
                loop {
                    let (pipe, features) = self.pipe().await?;
                    if !features.stat_and_suspend {
                        // Never send an unknown variant to a v1 decoder.
                        let selected = self.spec.items.iter().cloned().collect();
                        return self
                            .children(&path, Some(selected))
                            .await
                            .map(|(entries, _)| entries);
                    }
                    let request = FileRequest::Stat {
                        path: child.clone(),
                    };
                    match call(&self.context, &pipe, &request, Vec::new()).await {
                        Ok((FileReply::Stat { entry }, _)) if entry.name == name => break entry,
                        Ok(_) => return Err(FileError::Invalid),
                        Err(TransferError::Lost) => self.job.phase(Phase::Reconnecting),
                        Err(error) => return Err(error.file()),
                    }
                }
            } else {
                let root = self.root.clone();
                disk(move || root.stat(&child)).await?
            };
            entries.push(entry);
        }
        Ok(entries)
    }

    async fn plan(&mut self) -> Result<FrozenPlan, FileError> {
        let mut stack: Vec<_> = self
            .selected()
            .await?
            .into_iter()
            .rev()
            .map(|entry| {
                let conflict = self.spec.conflict_for(&entry.name);
                (self.spec.source.clone(), entry, None, conflict)
            })
            .collect();
        let mut plan = Vec::new();
        let mut omitted = 0u64;
        let mut size = 0u64;
        while let Some((path, entry, parent, conflict)) = stack.pop() {
            self.ready(Phase::Scanning).await?;
            if plan.len() + stack.len() >= MAX_ITEMS {
                return Err(FileError::Limit);
            }
            let source = path.child(entry.name.clone())?;
            if entry.kind == EntryKind::Directory {
                let (children, missing) = self.children(&source, None).await?;
                omitted = omitted.saturating_add(missing);
                if children.len() + stack.len() + plan.len() >= MAX_ITEMS {
                    return Err(FileError::Limit);
                }
                stack.extend(
                    children
                        .into_iter()
                        .rev()
                        .map(|entry| (source.clone(), entry, Some(plan.len()), conflict)),
                );
            } else {
                size = size.saturating_add(entry.size);
            }
            plan.push(Item {
                delivery_id: self.job.drop_only.then(|| self.context.next()),
                source,
                entry,
                parent,
                conflict,
            });
        }
        Ok(FrozenPlan {
            items: plan,
            omitted,
            size,
        })
    }

    async fn children(
        &mut self,
        path: &RelativePath,
        mut selected: Option<BTreeSet<String>>,
    ) -> Result<(Vec<Entry>, u64), FileError> {
        let mut after = None;
        let mut omitted = 0u64;
        let mut entries = Vec::new();
        let mut scanned = 0;
        loop {
            self.ready(Phase::Scanning).await?;
            let next = if self.spec.direction.is_download() {
                let request = FileRequest::List {
                    path: path.clone(),
                    after: after.clone(),
                };
                let (FileReply::Page { page }, _) = self.retry_call(&request).await? else {
                    return Err(FileError::Invalid);
                };
                page
            } else {
                let root = self.root.clone();
                let path = path.clone();
                let cursor = after.clone();
                disk(move || root.page(&path, cursor.as_deref())).await?
            };
            // A legacy host can page through many siblings. Bound that work by
            // the listing limit independently of the selected tree's budget.
            scanned += next.entries.len();
            if scanned > MAX_DIRECTORY_ENTRIES {
                return Err(FileError::Limit);
            }
            if let Some(cursor) = &next.next
                && next
                    .entries
                    .last()
                    .is_none_or(|entry| entry.name != *cursor)
            {
                return Err(FileError::Invalid);
            }
            if let Some(names) = &mut selected {
                entries.extend(
                    next.entries
                        .into_iter()
                        .filter(|entry| names.remove(&entry.name)),
                );
                if names.is_empty() {
                    return Ok((entries, 0));
                }
                if next.next.is_none() {
                    return Err(FileError::Changed);
                }
            } else {
                omitted = omitted.saturating_add(next.omitted);
                entries.extend(next.entries);
                if entries.len() > MAX_ITEMS {
                    return Err(FileError::Limit);
                }
            }
            match next.next {
                None => return Ok((entries, omitted)),
                Some(cursor) if after.as_ref().is_none_or(|prior| &cursor > prior) => {
                    after = Some(cursor)
                }
                _ => return Err(FileError::Invalid),
            }
        }
    }

    async fn directory(
        &self,
        path: RelativePath,
        item: &Item,
    ) -> Result<Option<String>, FileError> {
        let conflict = item.conflict;
        if self.spec.direction.is_download() {
            let root = self.root.clone();
            disk(move || root.create_directory(&path, conflict)).await
        } else {
            let (FileReply::Directory { name }, _) = self
                .retry_call(&FileRequest::Directory {
                    id: item.delivery_id.unwrap_or_else(|| self.context.next()),
                    path,
                    conflict,
                })
                .await?
            else {
                return Err(FileError::Io);
            };
            Ok(name)
        }
    }

    async fn upload(
        &mut self,
        item: &Item,
        destination: RelativePath,
        base: u64,
    ) -> Result<Option<(u64, String)>, FileError> {
        let root = self.root.clone();
        let context = self.context.clone();
        let job = self.job.clone();
        let path = item.source.clone();
        let mode = self.pipe().await?.0.mode;
        let mut source = Some(
            disk(move || {
                Outgoing::open_for(&root, &path, None, || job.canceled(&context), |_| {}, mode)
            })
            .await?,
        );
        let stamp = source.as_ref().ok_or(FileError::Io)?.stamp().clone();
        if stamp.size != item.entry.size {
            return Err(FileError::Changed);
        }
        let id = item.delivery_id.unwrap_or_else(|| self.context.next());
        let request = FileRequest::WriteOpen {
            id,
            path: destination,
            stamp: stamp.clone(),
            conflict: item.conflict,
        };
        self.ready(Phase::Transferring).await?;
        let job = self.job.clone();
        let context = self.context.clone();
        let mut attempted = false;
        let error = loop {
            let (pipe, features) = match job.interruptible(&context, self.pipe()).await {
                Ok(link) => link,
                Err(error) => break error,
            };
            if pipe.mode != mode {
                break FileError::Changed;
            }
            attempted = true;
            // Once Commit is submitted its reply stays live even if the user cancels.
            let step = job
                .interruptible(
                    &context,
                    self.upload_on(&pipe, id, &request, &stamp, &mut source, base),
                )
                .await;
            let name = match step {
                Ok(UploadStep::Complete(name)) => name,
                Ok(UploadStep::Committing(pending)) => {
                    match self.commit_result(&pipe, id, features, pending).await {
                        Ok(name) => name,
                        Err(TransferError::Lost) if !self.job.canceled(&self.context) => {
                            // Reopen with the same ID to recover a lost acknowledgement.
                            self.job.phase(Phase::Reconnecting);
                            continue;
                        }
                        Err(error) => {
                            let error = error.file();
                            if error != FileError::Canceled {
                                if matches!(
                                    error,
                                    FileError::Timeout
                                        | FileError::Disconnected
                                        | FileError::Invalid
                                ) {
                                    self.unconfirmed_upload(item.source.clone(), id, stamp.size)?;
                                } else {
                                    self.job.update(|status| status.commit_unconfirmed = false);
                                }
                                self.cancel_remote(id).await;
                            }
                            return Err(error);
                        }
                    }
                }
                Err(TransferError::Lost) => {
                    self.job.phase(Phase::Reconnecting);
                    continue;
                }
                Err(TransferError::Paused) => {
                    if let Err(error) = job.interruptible(&context, self.suspend(id)).await {
                        break error;
                    }
                    continue;
                }
                Err(error) => break error.file(),
            };
            return Ok(name.map(|name| (stamp.size, name)));
        };
        if self.job.committing() {
            self.unconfirmed_upload(item.source.clone(), id, stamp.size)?;
            self.remember_cancel(id);
            return Err(FileError::Disconnected);
        }
        if attempted {
            self.cancel_remote(id).await;
        }
        Err(if self.job.canceled(&self.context) {
            FileError::Canceled
        } else {
            error
        })
    }

    fn unconfirmed_upload(
        &self,
        source: RelativePath,
        id: u64,
        size: u64,
    ) -> Result<(), FileError> {
        self.job
            .resume
            .lock()
            .map_err(|_| FileError::Io)?
            .unconfirmed = Some(PendingUpload { source, id, size });
        Ok(())
    }

    async fn upload_on<'a>(
        &self,
        pipe: &'a Rpc,
        id: u64,
        request: &FileRequest,
        stamp: &Stamp,
        source: &mut Option<Outgoing>,
        base: u64,
    ) -> Result<UploadStep<'a>, TransferError> {
        let (FileReply::Destination { status }, _) =
            call(&self.context, pipe, request, Vec::new()).await?
        else {
            return Err(FileError::Invalid.into());
        };
        let offset = match status {
            Opened::Complete { name } => return Ok(UploadStep::Complete(name)),
            Opened::Writing { offset } if offset <= stamp.size => offset,
            _ => return Err(FileError::Changed.into()),
        };
        self.job.update(|status| status.commit_unconfirmed = false);
        self.upload_file(pipe, id, offset, stamp.size, source, base)
            .await?;
        self.job.check_stream(&self.context)?;
        let mut reader = source.take().ok_or(FileError::Io)?;
        let job = self.job.clone();
        let context = self.context.clone();
        let (reader, digest) = disk(move || {
            let digest = reader.finish(|| job.canceled(&context))?;
            Ok((reader, digest))
        })
        .await?;
        *source = Some(reader);
        let payload = digest.map(|d| d.to_vec()).unwrap_or_default();
        let pending = submit(&self.context, pipe, &FileRequest::Commit { id }, payload).await?;
        self.job.update(|status| status.commit_unconfirmed = true);
        Ok(UploadStep::Committing(pending))
    }

    async fn commit_result(
        &self,
        pipe: &Rpc,
        id: u64,
        features: FileFeatures,
        pending: PendingReply<'_>,
    ) -> Result<Option<String>, TransferError> {
        let commit = async {
            match reply(pending).await? {
                (FileReply::Complete { name }, _) => Ok(name),
                _ => Err(FileError::Invalid.into()),
            }
        };
        tokio::pin!(commit);
        tokio::select! {
            biased;
            result = &mut commit => return result,
            _ = self.job.wait_canceled(&self.context) => {}
        }
        // Either acknowledgement can prove publication. Older hosts always
        // say Canceled, so only their original commit reply is authoritative.
        let cancel = request_cancel(&self.context, pipe, id);
        tokio::pin!(cancel);
        let deadline = Instant::now() + Duration::from_secs(2);
        let mut waiting_commit = true;
        let mut waiting_cancel = true;
        let mut unknown = FileError::Disconnected;
        while waiting_commit || waiting_cancel {
            tokio::select! {
                biased;
                result = &mut commit, if waiting_commit => {
                    match result {
                        Ok(name) => return Ok(name),
                        Err(TransferError::File(FileError::Timeout)) => unknown = FileError::Timeout,
                        Err(TransferError::Lost) => {}
                        Err(error) => return Err(error),
                    }
                    waiting_commit = false;
                }
                result = &mut cancel, if waiting_cancel => {
                    match result {
                        Ok(FileReply::Complete { name }) => return Ok(name),
                        Ok(FileReply::Canceled) if features.cancel_reports_commit => return Err(FileError::Canceled.into()),
                        Err(TransferError::File(FileError::Timeout)) => unknown = FileError::Timeout,
                        _ => {}
                    }
                    waiting_cancel = false;
                }
                _ = tokio::time::sleep_until(deadline) => return Err(FileError::Timeout.into()),
            }
        }
        Err(unknown.into())
    }

    async fn upload_file(
        &self,
        pipe: &Rpc,
        id: u64,
        mut next: u64,
        size: u64,
        source: &mut Option<Outgoing>,
        base: u64,
    ) -> Result<(), TransferError> {
        self.progress_bytes(base + next);
        let mut pending = FuturesOrdered::new();
        while next < size || !pending.is_empty() {
            if pending.is_empty() {
                self.job.check_stream(&self.context)?;
            }
            while next < size
                && pending.len() < window(pipe.mode)
                && self.job.dispatching(&self.context)
            {
                let offset = next;
                let mut reader = source.take().ok_or(FileError::Io)?;
                let job = self.job.clone();
                let context = self.context.clone();
                let (reader, block) = disk(move || {
                    let block = reader.block_with_cancel(offset, || job.canceled(&context))?;
                    Ok((reader, block))
                })
                .await?;
                *source = Some(reader);
                if !self.job.dispatching(&self.context) {
                    break;
                }
                let confirmed = offset + block.len() as u64;
                let queued = submit(
                    &self.context,
                    pipe,
                    &FileRequest::WriteBlock { id, offset },
                    block,
                )
                .await?;
                pending.push_back(async move { (confirmed, reply(queued).await) });
                next = confirmed;
            }
            if let Some((confirmed, result)) = pending.next().await {
                let (FileReply::Written { offset }, _) = result? else {
                    return Err(FileError::Invalid.into());
                };
                if offset != confirmed {
                    return Err(FileError::Changed.into());
                }
                self.progress_bytes(base + confirmed);
            }
        }
        Ok(())
    }

    async fn download(
        &mut self,
        item: &Item,
        destination: RelativePath,
        base: u64,
    ) -> Result<Option<(u64, String)>, FileError> {
        let job = self.job.clone();
        let context = self.context.clone();
        let result = tokio::select! {
            biased;
            result = self.download_segments(item, &destination, base) => result,
            _ = job.wait_canceled(&context) => Err(FileError::Canceled),
        };
        // A paused download owns no remote reader. Cancel(0) would close
        // the reader of the next task if it has already acquired the slot.
        if result.is_err() {
            if self.slot.is_some() {
                self.cancel_remote(0).await;
            }
            if self.job.canceled(&self.context) {
                return Err(FileError::Canceled);
            }
        }
        let Some((size, writer)) = result? else {
            return Ok(None);
        };
        // Never drop a running blocking publish. Its cancellation check can
        // still stop verification, but the filesystem decides the final result.
        job.update(|status| status.commit_unconfirmed = true);
        let name = disk(move || {
            let name = writer.commit(|| job.canceled(&context))?;
            #[cfg(test)]
            if context.files.cancel_after_publish.swap(false, Relaxed) {
                job.cancel();
            }
            Ok(name)
        })
        .await?;
        Ok(name.map(|name| (size, name)))
    }

    async fn download_segments(
        &mut self,
        item: &Item,
        destination: &RelativePath,
        base: u64,
    ) -> Result<Option<(u64, Incoming)>, FileError> {
        let mut expected = None;
        let mut incoming: Option<Incoming> = None;
        loop {
            let (pipe, _) = self.pipe().await?;
            let result = self
                .download_on(&pipe, item, destination, base, &mut expected, &mut incoming)
                .await;
            match result {
                Err(TransferError::Lost) => self.job.phase(Phase::Reconnecting),
                Err(TransferError::Paused) => {
                    if let Some(mut writer) = incoming.take() {
                        incoming = Some(
                            disk(move || {
                                writer.pause()?;
                                Ok(writer)
                            })
                            .await?,
                        );
                    }
                    self.suspend(0).await?;
                }
                Err(error) => return Err(error.file()),
                Ok(size) => return Ok(size),
            }
        }
    }

    async fn download_on(
        &self,
        pipe: &Rpc,
        item: &Item,
        destination: &RelativePath,
        base: u64,
        expected: &mut Option<Stamp>,
        incoming: &mut Option<Incoming>,
    ) -> Result<Option<(u64, Incoming)>, TransferError> {
        let request = FileRequest::ReadOpen {
            path: item.source.clone(),
            expected: expected.clone(),
        };
        let (FileReply::Source { stamp }, _) =
            call(&self.context, pipe, &request, Vec::new()).await?
        else {
            return Err(FileError::Invalid.into());
        };
        if stamp.size != item.entry.size || expected.as_ref().is_some_and(|old| old != &stamp) {
            if let Some(writer) = incoming.as_mut() {
                writer.cancel();
            }
            return Err(FileError::Changed.into());
        }
        *expected = Some(stamp.clone());
        if incoming.is_none() {
            let root = self.root.clone();
            let path = destination.clone();
            let spec = stamp.clone();
            let conflict = item.conflict;
            let mode = pipe.mode;
            let peer = pipe.peer.clone();
            let action = self.job.action.clone();
            let discard = self.job.discard_partial.clone();
            *incoming = disk(move || {
                let mut opened = Incoming::open_for(
                    &root,
                    &path,
                    spec,
                    conflict,
                    mode,
                    peer.as_deref(),
                    || *action.borrow() == Control::Cancel,
                )?;
                if let Some(writer) = &mut opened {
                    writer.discard_if(move || discard.load(Relaxed));
                }
                Ok(opened)
            })
            .await?;
        }
        if incoming.is_none() {
            self.cancel_remote(0).await;
            return Ok(None);
        }
        if incoming
            .as_ref()
            .is_some_and(|writer| writer.mode() != pipe.mode)
        {
            return Err(FileError::Changed.into());
        }
        self.download_file(pipe, stamp.size, incoming, base).await?;
        self.job.check_stream(&self.context)?;
        Ok(Some((stamp.size, incoming.take().ok_or(FileError::Io)?)))
    }

    async fn download_file(
        &self,
        pipe: &Rpc,
        size: u64,
        incoming: &mut Option<Incoming>,
        base: u64,
    ) -> Result<(), TransferError> {
        let mut next = incoming.as_ref().ok_or(FileError::Io)?.offset();
        let block_size = pipe.mode.block_size() as u64;
        let streaming = pipe.mode.streaming(size);
        // The last block may already be checkpointed when a process exits
        // before publishing. Ask for the digest at EOF in that case.
        if next == size && streaming {
            let (FileReply::FinalBlock { offset, sha256 }, bytes) = call(
                &self.context,
                pipe,
                &FileRequest::ReadBlock { offset: next },
                vec![],
            )
            .await?
            else {
                return Err(FileError::Invalid.into());
            };
            if offset != size || !bytes.is_empty() {
                return Err(FileError::Invalid.into());
            }
            incoming
                .as_mut()
                .ok_or(FileError::Io)?
                .set_digest(Some(sha256))?;
        }
        self.progress_bytes(base + next);
        let mut pending = FuturesOrdered::new();
        while next < size || !pending.is_empty() {
            if pending.is_empty() {
                self.job.check_stream(&self.context)?;
            }
            while next < size
                && pending.len() < window(pipe.mode)
                && self.job.dispatching(&self.context)
            {
                let offset = next;
                let queued = submit(
                    &self.context,
                    pipe,
                    &FileRequest::ReadBlock { offset },
                    Vec::new(),
                )
                .await?;
                pending.push_back(async move { (offset, reply(queued).await) });
                next += (size - offset).min(block_size);
            }
            if let Some((offset, result)) = pending.next().await {
                let (response, block) = result?;
                let (server, digest) = match response {
                    FileReply::Block { offset } => (offset, None),
                    FileReply::FinalBlock { offset, sha256 } => (offset, Some(sha256)),
                    _ => return Err(FileError::Invalid.into()),
                };
                let last = offset + block.len() as u64 == size;
                if offset != server
                    || block.len() as u64 != (size - offset).min(block_size)
                    || digest.is_some() != (last && streaming)
                {
                    incoming.as_mut().ok_or(FileError::Io)?.cancel();
                    return Err(FileError::Changed.into());
                }
                let mut writer = incoming.take().ok_or(FileError::Io)?;
                let (writer, written) = disk(move || {
                    if last {
                        writer.set_digest(digest)?;
                    }
                    let written = writer.append(offset, &block)?;
                    Ok((writer, written))
                })
                .await?;
                *incoming = Some(writer);
                self.progress_bytes(base + written);
            }
        }
        Ok(())
    }

    async fn suspend(&mut self, id: u64) -> Result<(), FileError> {
        loop {
            let (pipe, features) = self.pipe().await?;
            let file_ops_v2 = features.stat_and_suspend;
            let request = if file_ops_v2 {
                FileRequest::Suspend { id }
            } else {
                // A v1 host has just one writer and cannot park staging files.
                // Release it before yielding. WriteOpen will report offset zero.
                FileRequest::Cancel { id }
            };
            match call(&self.context, &pipe, &request, Vec::new()).await {
                Ok((FileReply::Suspended, _)) if file_ops_v2 => break,
                Ok((FileReply::Canceled, _)) if !file_ops_v2 => break,
                Ok(_) => return Err(FileError::Invalid),
                Err(TransferError::Lost) => self.job.phase(Phase::Reconnecting),
                Err(error) => return Err(error.file()),
            }
        }
        self.slot = None;
        self.ready(Phase::Transferring).await
    }

    fn remember_cancel(&self, id: u64) {
        // Only writers that attempted WriteOpen need cleanup. New opens drain
        // these IDs first, so at most the active and parked jobs can accumulate.
        // The reader ID is shared and must never be replayed on a new pipe.
        // Quick transfers have no cross-link resume or cleanup. In particular
        // a later video connection must never receive the previous writer ID.
        if id != 0 && self.job.quick_link.is_none() {
            if let Ok(mut pending) = self.context.files.pending_cancels.lock() {
                pending.insert(id);
            }
            self.context
                .files
                .schedule_pending_cancel_flush(&self.context);
        }
    }

    async fn cancel_remote(&self, id: u64) {
        // Session teardown also wakes paused jobs. It is not a user request
        // to discard the receiver's persisted prefix.
        if self.context.ended.load(Relaxed) && !self.job.discard_partial.load(Relaxed) {
            return;
        }
        if let Some(owner) = &self.job.quick_link {
            let Some(link) = self.context.link() else {
                return;
            };
            if Arc::ptr_eq(owner, &link.quick_files)
                && self.spec.direction.permitted_on(&link, self.job.drop_only)
                && (id != 0 || self.slot.is_some())
                && let Some(pipe) = link.files.filter(|pipe| !pipe.closed())
            {
                let _ = self
                    .context
                    .files
                    .send_cancel(&self.context, &pipe, id)
                    .await;
            }
            return;
        }
        // A newly granted connection can point at a different root. Do not
        // send the previous delivery's cleanup request to that connection.
        if self.context.link().is_some_and(|link| {
            self.job.drop_only != (link.capabilities == Capabilities::FILE_DROP)
        }) {
            return;
        }
        self.remember_cancel(id);
        // A parked writer has already released its permit. Let the scheduled
        // flush own cleanup instead of racing it on a second RPC.
        if self.slot.is_none() {
            return;
        }
        if let Some(pipe) = self
            .context
            .link()
            .and_then(|link| link.files)
            .filter(|pipe| !pipe.closed())
        {
            let _ = self
                .context
                .files
                .send_cancel(&self.context, &pipe, id)
                .await;
        }
    }

    fn progress_bytes(&self, bytes: u64) {
        self.job.update(|status| status.bytes = bytes);
    }

    async fn retry_call(&self, request: &FileRequest) -> Result<(FileReply, Vec<u8>), FileError> {
        loop {
            let (pipe, _) = self.pipe().await?;
            match call(&self.context, &pipe, request, Vec::new()).await {
                Err(TransferError::Lost) => self.job.phase(Phase::Reconnecting),
                result => return result.map_err(TransferError::file),
            }
        }
    }

    async fn pipe(&self) -> Result<(Rpc, FileFeatures), FileError> {
        let mut link = self.context.watch_link();
        tokio::time::timeout(RECONNECT, async {
            loop {
                if self.job.canceled(&self.context) {
                    return Err(FileError::Canceled);
                }
                let current = link.borrow_and_update().clone();
                if let Some(link) = current {
                    if self
                        .job
                        .quick_link
                        .as_ref()
                        .is_some_and(|owner| !Arc::ptr_eq(owner, &link.quick_files))
                    {
                        return Err(FileError::Canceled);
                    }
                    if !self.spec.direction.permitted_on(&link, self.job.drop_only) {
                        return Err(FileError::Denied);
                    }
                    if let Some(files) = link.files.filter(|pipe| !pipe.closed()) {
                        debug_assert!(self.slot.is_some());
                        match self
                            .context
                            .files
                            .flush_pending_cancels(&self.context, &files)
                            .await
                        {
                            Err(TransferError::Lost) => {}
                            Err(error) if !self.spec.direction.is_download() => {
                                return Err(error.file());
                            }
                            // The signed quick-file extension always speaks v2,
                            // even when a video offer carries no manager bits.
                            _ if self.job.quick_link.is_some() => {
                                return Ok((
                                    files,
                                    FileFeatures {
                                        file_changes: false,
                                        manager: false,
                                        stat_and_suspend: true,
                                        cancel_reports_commit: true,
                                        mode: link.file_features.mode,
                                    },
                                ));
                            }
                            _ => return Ok((files, link.file_features)),
                        }
                    }
                }
                self.job.phase(Phase::Reconnecting);
                tokio::select! {
                    _ = link.changed() => {},
                    _ = tokio::time::sleep(Duration::from_millis(100)) => {},
                }
            }
        })
        .await
        .unwrap_or(Err(FileError::Disconnected))
    }
}

#[derive(Debug)]
enum TransferError {
    Lost,
    Paused,
    File(FileError),
}

impl TransferError {
    fn file(self) -> FileError {
        match self {
            Self::Lost => FileError::Disconnected,
            Self::Paused => FileError::Busy,
            Self::File(error) => error,
        }
    }
}

impl From<FileError> for TransferError {
    fn from(value: FileError) -> Self {
        Self::File(value)
    }
}

impl From<CallError> for TransferError {
    fn from(value: CallError) -> Self {
        match value {
            CallError::Lost => Self::Lost,
            CallError::Timeout => FileError::Timeout.into(),
            CallError::Invalid => FileError::Invalid.into(),
        }
    }
}

async fn page(
    context: &Context,
    pipe: &Rpc,
    path: RelativePath,
    after: Option<String>,
) -> Result<Page, TransferError> {
    let (FileReply::Page { page }, _) = call(
        context,
        pipe,
        &FileRequest::List { path, after },
        Vec::new(),
    )
    .await?
    else {
        return Err(FileError::Invalid.into());
    };
    Ok(page)
}

async fn request_cancel(
    context: &Context,
    pipe: &Rpc,
    id: u64,
) -> Result<FileReply, TransferError> {
    let (reply, _) = tokio::time::timeout(
        Duration::from_secs(2),
        call(context, pipe, &FileRequest::Cancel { id }, Vec::new()),
    )
    .await
    .map_err(|_| FileError::Timeout)??;
    Ok(reply)
}

async fn call(
    context: &Context,
    pipe: &Rpc,
    request: &FileRequest,
    data: Vec<u8>,
) -> Result<(FileReply, Vec<u8>), TransferError> {
    reply(submit(context, pipe, request, data).await?).await
}

async fn submit<'a>(
    context: &Context,
    pipe: &'a Rpc,
    request: &FileRequest,
    data: Vec<u8>,
) -> Result<PendingReply<'a>, TransferError> {
    let budget = match request {
        FileRequest::Stat { .. }
        | FileRequest::List { .. }
        | FileRequest::Directory { .. }
        | FileRequest::Rename { .. }
        | FileRequest::Delete { .. } => METADATA_REQUEST,
        // Opening a reader can hash the entire source before the first block.
        _ => TRANSFER_REQUEST,
    };
    pipe.submit(context.next(), data, request, budget)
        .await
        .map_err(TransferError::from)
}

async fn reply(pending: PendingReply<'_>) -> Result<(FileReply, Vec<u8>), TransferError> {
    let (result, block): (Result<FileReply, FileError>, _) = pending.receive().await?;
    let reply = result?;
    if block.len() > nexdesk_files::NATIVE_BLOCK
        || (!matches!(
            reply,
            FileReply::Block { .. } | FileReply::FinalBlock { .. }
        ) && !block.is_empty())
    {
        return Err(FileError::Invalid.into());
    }
    Ok((reply, block))
}

async fn disk<T: Send + 'static>(
    work: impl FnOnce() -> Result<T, FileError> + Send + 'static,
) -> Result<T, FileError> {
    tokio::task::spawn_blocking(work)
        .await
        .map_err(|_| FileError::Io)?
}

#[cfg(test)]
mod port_tests {
    use super::*;

    extern "C" fn post(_: i64, _: *mut std::ffi::c_void) -> bool {
        true
    }

    #[test]
    fn callbacks_run_without_holding_the_port_registry() {
        let ports = Mutex::new(Vec::new());
        assert!(register_port(&ports, 1, Some(post)));
        notify_ports(&ports, false, |_, _| {
            assert!(ports.try_lock().is_ok());
            false
        });
        assert!(ports.lock().expect("port registry").is_empty());
    }

    #[test]
    fn registration_refreshes_the_listener_and_evicts_the_oldest_at_capacity() {
        let ports: Ports = Mutex::new(Vec::new());
        for port in 1..=MAX_PORTS as i64 {
            assert!(register_port(&ports, port, Some(post)));
        }
        assert!(register_port(&ports, 1, Some(post)));
        let latest = MAX_PORTS as i64 + 1;
        assert!(register_port(&ports, latest, Some(post)));
        {
            let listeners = ports.lock().expect("port registry");
            assert_eq!(listeners.len(), MAX_PORTS);
            assert_eq!(listeners.first().map(|&(port, _)| port), Some(3));
            assert_eq!(listeners.last().map(|&(port, _)| port), Some(latest));
            assert!(listeners.iter().any(|&(port, _)| port == 1));
        }
        assert!(register_port(&ports, latest, None));
        assert_eq!(ports.lock().expect("port registry").len(), MAX_PORTS - 1);
    }
}

#[cfg(test)]
mod picked_path_tests {
    use super::*;

    #[test]
    fn resolves_only_an_explicit_absolute_local_selection() -> Result<(), FileError> {
        let root = std::env::temp_dir();
        let path = root.join("项目文档.txt");
        let (parent, basename) = picked_path(path.to_str().unwrap().to_owned())?;
        assert_eq!(parent, root);
        assert_eq!(basename, "项目文档.txt");
        assert_eq!(
            picked_path("../secret.txt".to_owned()),
            Err(FileError::Invalid)
        );
        assert_eq!(picked_path("a".repeat(2049)), Err(FileError::Invalid));
        Ok(())
    }
}

#[cfg(test)]
mod history_tests {
    use super::*;

    fn record(target: &Target) -> TransferHistoryRecord {
        let device_id = target.history_device_id();
        TransferHistoryRecord {
            timestamp_secs: 1,
            direction: "upload".into(),
            file_name: "sample.bin".into(),
            device_label: device_id.clone(),
            device_id,
            size_bytes: 1,
            elapsed_secs: 0,
            status: "complete".into(),
            local_path: String::new(),
            remote_path: String::new(),
        }
    }

    #[test]
    fn empty_saved_label_preserves_the_history_device_id() -> Result<(), Box<dyn std::error::Error>>
    {
        let directory = tempfile::tempdir()?;
        let store = Store::open_in(directory.path())?;
        let target = Target::Lan("127.0.0.1:53980".parse()?);
        append_history(&store, vec![record(&target)], Some(String::new()));
        append_history(&store, vec![record(&target)], Some("书房电脑".into()));
        let entries = store.list_transfer_history(None, 2)?;
        assert_eq!(entries[0].record.device_label, "书房电脑");
        assert_eq!(entries[1].record.device_label, entries[1].record.device_id);
        Ok(())
    }

    #[test]
    fn finishing_history_outside_tokio_does_not_panic() {
        let target = Target::Lan("127.0.0.1:53980".parse().unwrap());
        assert!(Handle::try_current().is_err());
        persist_history(target.clone(), vec![record(&target)]);
    }
}

#[cfg(test)]
mod reliability_tests;

#[cfg(test)]
mod pipeline_tests {
    use std::fs;

    use nexdesk_files::TransferStore;

    use crate::rpc::test_pipe::pair;

    use super::*;

    const NAME: &str = "sample.bin";

    fn payload() -> Vec<u8> {
        (0..(2 * PIPELINE_DEPTH + 3) * BLOCK + 17)
            .map(|index| ((index / BLOCK * 17 + index) % 251) as u8)
            .collect()
    }

    #[tokio::test]
    async fn paused_quick_jobs_retire_on_permission_change_and_reconnect() {
        let local = tempfile::tempdir().unwrap();
        let file = local.path().join(NAME);
        fs::write(&file, b"approved upload").unwrap();
        for replace_link in [false, true] {
            let (context, _commands) = Context::new(None);
            let (pipe, mut peer) = pair(PIPELINE_DEPTH);
            context.set_test_file_profile(pipe, Capabilities::CLIPBOARD, false);
            let security = |value| {
                Some(nexdesk_session::control::SessionSecurity {
                    quick_files: value,
                    clipboard_sync: Some(true),
                    clipboard_media: Some(true),
                    ..Default::default()
                })
            };
            context.note_session_security(security(Some(3)));
            let _gate = context.files.gate.acquire().await.unwrap();
            let id = context
                .files
                .upload_path(
                    context.clone(),
                    file.to_string_lossy().into_owned(),
                    RelativePath::default(),
                    Conflict::KeepBoth,
                )
                .await
                .unwrap();
            context.files.control(id, Control::Pause).unwrap();
            wait_phase(&context, id, Phase::Paused).await;
            context.note_session_security(security(Some(1)));
            assert!(*context.files.jobs.lock().unwrap()[&id].action.borrow() == Control::Pause);
            if replace_link {
                let (pipe, _) = pair(PIPELINE_DEPTH);
                context.set_test_file_profile(pipe, Capabilities::CLIPBOARD, false);
                context.note_session_security(security(Some(3)));
            } else {
                context.note_session_security(security(None));
            }
            wait_phase(&context, id, Phase::Canceled).await;
            assert!(context.files.retry(context.clone(), id).is_err());
            assert!(!context.files.busy());
            assert!(peer.requests.try_recv().is_err());
        }
    }

    #[tokio::test]
    async fn video_files_restrict_downloads_and_pin_the_stage_without_manager_permissions() {
        let remote = tempfile::tempdir().unwrap();
        let stage = tempfile::tempdir().unwrap();
        let local = tempfile::tempdir().unwrap();
        fs::write(remote.path().join(NAME), b"selection").unwrap();
        let root = Root::open(remote.path()).unwrap();
        let mut store = TransferStore::default();
        let (context, _commands) = Context::new(None);
        let (pipe, mut peer) = pair(PIPELINE_DEPTH);
        context.set_test_file_profile(pipe, Capabilities::CLIPBOARD, false);
        context
            .files
            .set_root(local.path().to_string_lossy().into_owned())
            .await
            .unwrap();
        let required = |grant| {
            context.note_session_security(Some(nexdesk_session::control::SessionSecurity {
                quick_files: Some(grant),
                clipboard_sync: Some(true),
                clipboard_media: Some(true),
                ..Default::default()
            }))
        };
        let spec = |key: &str| TransferSpec {
            direction: Direction::Download,
            source: RelativePath(vec![key.into()]),
            destination: RelativePath::default(),
            items: vec![NAME.into()],
            conflict: Conflict::KeepBoth,
            replace_indices: None,
        };
        for grant in [0, 1, 2, 4] {
            required(grant);
            assert!(matches!(
                context.files.start(context.clone(), spec("copy-1")),
                Err(FileError::Denied)
            ));
        }
        required(3);
        assert!(matches!(
            context.files.start(context.clone(), spec("other")),
            Err(FileError::Denied)
        ));
        assert!(matches!(
            context
                .files
                .list(&context, true, RelativePath::default(), None)
                .await,
            Err(FileError::Denied)
        ));
        let id = context
            .files
            .stage_download(
                context.clone(),
                spec("copy-1"),
                stage.path().to_string_lossy().into_owned(),
            )
            .await
            .unwrap();
        tokio::time::timeout(Duration::from_secs(5), async {
            for _ in 0..3 {
                let (rpc, mut req, bytes) = peer.request::<FileRequest>().await;
                match &mut req {
                    FileRequest::Stat { path } | FileRequest::ReadOpen { path, .. } => {
                        assert_eq!(path.0.remove(0), "copy-1");
                    }
                    FileRequest::ReadBlock { .. } => {}
                    _ => panic!("unexpected file or directory access"),
                }
                let (response, body) = answer(&root, &mut store, req, &bytes);
                peer.respond(rpc, &response, body).await;
            }
        })
        .await
        .unwrap();
        wait_phase(&context, id, Phase::Complete).await;
        assert_eq!(fs::read(stage.path().join(NAME)).unwrap(), b"selection");
        assert!(!local.path().join(NAME).exists());
    }

    async fn begin(context: &Arc<Context>, path: &std::path::Path, direction: Direction) -> u64 {
        context
            .files
            .set_root(path.to_str().unwrap().to_owned())
            .await
            .unwrap();
        context
            .files
            .start(
                context.clone(),
                TransferSpec {
                    direction,
                    source: RelativePath::default(),
                    destination: RelativePath::default(),
                    items: vec![NAME.into()],
                    conflict: Conflict::KeepBoth,
                    replace_indices: None,
                },
            )
            .unwrap()
    }

    fn answer(
        root: &Root,
        store: &mut TransferStore,
        request: FileRequest,
        bytes: &[u8],
    ) -> (Result<FileReply, FileError>, Vec<u8>) {
        let (reply, bytes) = store.execute(root, request, bytes, || false).unwrap();
        (Ok(reply), bytes)
    }

    pub(super) async fn wait_phase(context: &Context, job: u64, phase: Phase) -> Progress {
        tokio::time::timeout(Duration::from_secs(5), async {
            loop {
                if let Some(status) = context
                    .files
                    .snapshot()
                    .into_iter()
                    .find(|task| task.id == job)
                    && status.phase == phase
                {
                    return status;
                }
                tokio::time::sleep(Duration::from_millis(5)).await;
            }
        })
        .await
        .expect("file job reached the expected phase")
    }

    #[tokio::test(start_paused = true)]
    async fn transfer_history_elapsed_excludes_time_waiting_for_the_gate() {
        let local = tempfile::tempdir().unwrap();
        let (context, _commands) = Context::new(None);
        let (pipe, mut peer) = pair(PIPELINE_DEPTH);
        context.set_test_files(pipe, Capabilities::FILE_READ);
        let permit = context.files.gate.clone().acquire_owned().await.unwrap();
        let id = begin(&context, local.path(), Direction::Download).await;
        let job = context.files.jobs.lock().unwrap()[&id].clone();
        tokio::time::advance(Duration::from_secs(30)).await;
        assert!(job.progress.lock().unwrap().started.is_none());

        drop(permit);
        let (_, request, _) =
            tokio::time::timeout(Duration::from_secs(5), peer.request::<FileRequest>())
                .await
                .unwrap();
        assert!(matches!(request, FileRequest::Stat { .. }));
        tokio::time::advance(Duration::from_secs(2)).await;
        let target = Target::Lan("127.0.0.1:53980".parse().unwrap());
        let record = job
            .finish(Some(FileError::Canceled), Some(&target))
            .unwrap();
        assert_eq!(record.elapsed_secs, 2);
        job.cancel();
    }

    #[tokio::test]
    async fn native_pipeline_uses_64_in_flight_blocks_and_verifies_streaming_both_ways() {
        use nexdesk_files::{NATIVE_BLOCK, STREAM_THRESHOLD};
        let mode = TransferMode::NativeV3;
        assert_eq!(window(mode), 64);
        assert!(window(mode) * nexdesk_core::NATIVE_FILE_PACKET_LIMIT <= 8 * 1024 * 1024);
        assert_eq!(window(TransferMode::Legacy), 16);
        let data = vec![0x39; STREAM_THRESHOLD as usize + 79];
        for direction in [Direction::Upload, Direction::Download] {
            let local = tempfile::tempdir().unwrap();
            let remote = tempfile::tempdir().unwrap();
            let (src, dst, cap) = if direction.is_download() {
                (remote.path(), local.path(), Capabilities::FILE_READ)
            } else {
                (local.path(), remote.path(), Capabilities::FILE_WRITE)
            };
            fs::write(src.join(NAME), &data).unwrap();
            let root = Root::open(remote.path()).unwrap();
            let mut store = TransferStore::default();
            store
                .configure(mode, Some("authenticated-fixture".into()))
                .unwrap();
            let (context, _commands) = Context::new(None);
            let (pipe, mut peer) = crate::rpc::test_pipe::pair_mode(window(mode), mode);
            context.set_test_files(pipe, cap);
            let job = begin(&context, local.path(), direction).await;
            let mut blocks = 0;
            let mut pending = Vec::new();
            loop {
                let (id, request, bytes) = peer.request::<FileRequest>().await;
                let committing = matches!(request, FileRequest::Commit { .. });
                if committing {
                    assert_eq!(bytes.len(), 32);
                }
                let block = matches!(
                    request,
                    FileRequest::ReadBlock { .. } | FileRequest::WriteBlock { .. }
                );
                let (reply, body) = answer(&root, &mut store, request, &bytes);
                let finished = committing || matches!(reply, Ok(FileReply::FinalBlock { .. }));
                if block {
                    let expected = NATIVE_BLOCK.min(data.len() - blocks * NATIVE_BLOCK);
                    assert_eq!(
                        if direction.is_download() {
                            body.len()
                        } else {
                            bytes.len()
                        },
                        expected
                    );
                    blocks += 1;
                    if blocks <= 64 {
                        pending.push((id, reply, body));
                        if blocks == 64 {
                            assert!(peer.requests.try_recv().is_err());
                            for (seq, response, payload) in pending.drain(..).rev() {
                                peer.respond(seq, &response, payload).await;
                            }
                        }
                        continue;
                    }
                }
                peer.respond(id, &reply, body).await;
                if finished {
                    break;
                }
            }
            wait_phase(&context, job, Phase::Complete).await;
            assert_eq!(fs::read(dst.join(NAME)).unwrap(), data);
        }
    }

    #[tokio::test]
    async fn upload_reopens_at_the_confirmed_server_offset_after_losing_acks() {
        let local = tempfile::tempdir().unwrap();
        let remote = tempfile::tempdir().unwrap();
        let data = payload();
        fs::write(local.path().join(NAME), &data).unwrap();
        let root = Root::open(remote.path()).unwrap();
        let mut store = TransferStore::default();
        let (context, _commands) = Context::new(None);
        let (pipe, mut peer) = pair(PIPELINE_DEPTH);
        context.set_test_files(pipe, Capabilities::FILE_WRITE);
        let job = begin(&context, local.path(), Direction::Upload).await;
        let (id, request, bytes) = peer.request::<FileRequest>().await;
        let (response, body) = answer(&root, &mut store, request, &bytes);
        peer.respond(id, &response, body).await;
        // All blocks are on the wire before the first file ACK is sent.
        for block in 0..PIPELINE_DEPTH {
            let (_, request, bytes) = peer.request::<FileRequest>().await;
            assert!(matches!(request, FileRequest::WriteBlock { offset, .. }
                if offset == (block * BLOCK) as u64));
            let (response, _) = answer(&root, &mut store, request, &bytes);
            assert!(matches!(response, Ok(FileReply::Written { .. })));
        }
        assert!(peer.requests.try_recv().is_err());
        drop(peer);
        let (pipe, mut peer) = pair(PIPELINE_DEPTH);
        context.set_test_files(pipe, Capabilities::FILE_WRITE);

        let (id, request, bytes) = peer.request::<FileRequest>().await;
        assert!(matches!(request, FileRequest::WriteOpen { .. }));
        let (response, body) = answer(&root, &mut store, request, &bytes);
        let confirmed = (PIPELINE_DEPTH * BLOCK) as u64;
        assert!(
            matches!(response, Ok(FileReply::Destination { status: Opened::Writing { offset } })
            if offset == confirmed)
        );
        peer.respond(id, &response, body).await;
        let mut replies = Vec::new();
        for block in PIPELINE_DEPTH..2 * PIPELINE_DEPTH {
            let (id, request, bytes) = peer.request::<FileRequest>().await;
            assert!(matches!(request, FileRequest::WriteBlock { offset, .. }
                if offset == (block * BLOCK) as u64));
            replies.push((id, answer(&root, &mut store, request, &bytes)));
        }
        for (id, (response, body)) in replies.into_iter().rev() {
            peer.respond(id, &response, body).await;
        }
        loop {
            let (id, request, bytes) = peer.request::<FileRequest>().await;
            let committed = matches!(request, FileRequest::Commit { .. });
            let (response, body) = answer(&root, &mut store, request, &bytes);
            peer.respond(id, &response, body).await;
            if committed {
                break;
            }
        }
        assert_eq!(
            wait_phase(&context, job, Phase::Complete).await.bytes,
            data.len() as u64
        );
        assert_eq!(fs::read(remote.path().join(NAME)).unwrap(), data);
    }

    #[tokio::test]
    async fn download_drains_ordered_writes_on_pause_and_keeps_its_original_root() {
        let local = tempfile::tempdir().unwrap();
        let revised = tempfile::tempdir().unwrap();
        let remote = tempfile::tempdir().unwrap();
        let data = payload();
        fs::write(remote.path().join(NAME), &data).unwrap();
        let root = Root::open(remote.path()).unwrap();
        let mut store = TransferStore::default();
        let (context, _commands) = Context::new(None);
        let (pipe, mut peer) = pair(PIPELINE_DEPTH);
        context.set_test_files(pipe, Capabilities::FILE_READ);
        let job = begin(&context, local.path(), Direction::Download).await;
        for _ in 0..2 {
            let (id, request, bytes) = peer.request::<FileRequest>().await;
            let (response, body) = answer(&root, &mut store, request, &bytes);
            peer.respond(id, &response, body).await;
        }
        let mut replies = Vec::new();
        for block in 0..PIPELINE_DEPTH {
            let (id, request, bytes) = peer.request::<FileRequest>().await;
            assert!(matches!(request, FileRequest::ReadBlock { offset }
                if offset == (block * BLOCK) as u64));
            replies.push((id, answer(&root, &mut store, request, &bytes)));
        }
        context.files.control(job, Control::Pause).unwrap();
        for (id, (response, body)) in replies.into_iter().rev() {
            peer.respond(id, &response, body).await;
        }
        let (id, request, bytes) = peer.request::<FileRequest>().await;
        assert!(matches!(request, FileRequest::Suspend { id: 0 }));
        let (response, body) = answer(&root, &mut store, request, &bytes);
        peer.respond(id, &response, body).await;
        assert_eq!(
            wait_phase(&context, job, Phase::Paused).await.bytes,
            (PIPELINE_DEPTH * BLOCK) as u64
        );
        assert!(peer.requests.try_recv().is_err());
        assert!(!local.path().join(NAME).exists());
        context
            .files
            .set_root(revised.path().to_str().unwrap().to_owned())
            .await
            .unwrap();
        context.files.control(job, Control::Resume).unwrap();
        let (id, request, bytes) = peer.request::<FileRequest>().await;
        assert!(matches!(
            request,
            FileRequest::ReadOpen {
                expected: Some(_),
                ..
            }
        ));
        let (response, body) = answer(&root, &mut store, request, &bytes);
        peer.respond(id, &response, body).await;
        for offset in ((PIPELINE_DEPTH * BLOCK)..data.len()).step_by(BLOCK) {
            let (id, request, bytes) = peer.request::<FileRequest>().await;
            assert!(
                matches!(request, FileRequest::ReadBlock { offset: actual } if actual == offset as u64)
            );
            let (response, body) = answer(&root, &mut store, request, &bytes);
            peer.respond(id, &response, body).await;
        }
        assert_eq!(
            wait_phase(&context, job, Phase::Complete).await.bytes,
            data.len() as u64
        );
        assert_eq!(fs::read(local.path().join(NAME)).unwrap(), data);
        assert!(!revised.path().join(NAME).exists());
    }

    #[tokio::test]
    async fn canceling_with_a_full_upload_window_discards_the_remote_staging_file() {
        let local = tempfile::tempdir().unwrap();
        let remote = tempfile::tempdir().unwrap();
        fs::write(local.path().join(NAME), payload()).unwrap();
        let root = Root::open(remote.path()).unwrap();
        let mut store = TransferStore::default();
        let (context, _commands) = Context::new(None);
        let (pipe, mut peer) = pair(PIPELINE_DEPTH);
        context.set_test_files(pipe, Capabilities::FILE_WRITE);
        let job = begin(&context, local.path(), Direction::Upload).await;
        let (id, request, bytes) = peer.request::<FileRequest>().await;
        let (response, body) = answer(&root, &mut store, request, &bytes);
        peer.respond(id, &response, body).await;
        for _ in 0..PIPELINE_DEPTH {
            let (_, request, bytes) = peer.request::<FileRequest>().await;
            assert!(matches!(request, FileRequest::WriteBlock { .. }));
            let (response, _) = answer(&root, &mut store, request, &bytes);
            assert!(matches!(response, Ok(FileReply::Written { .. })));
        }
        context.files.control(job, Control::Cancel).unwrap();
        let (id, request, bytes) = peer.request::<FileRequest>().await;
        assert!(matches!(request, FileRequest::Cancel { .. }));
        let (response, body) = answer(&root, &mut store, request, &bytes);
        peer.respond(id, &response, body).await;
        wait_phase(&context, job, Phase::Canceled).await;
        assert_eq!(fs::read_dir(remote.path()).unwrap().count(), 0);
        context.files.clear_finished(false).unwrap();
        assert!(context.files.snapshot().is_empty());
    }
}
