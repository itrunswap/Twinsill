use std::{
    collections::{BTreeMap, BTreeSet},
    ffi::CString,
    path::PathBuf,
    sync::{
        Arc, Mutex,
        atomic::{AtomicU8, Ordering::Relaxed},
    },
    time::{Duration, SystemTime, UNIX_EPOCH},
};

use futures_util::{StreamExt, stream::FuturesOrdered};
use nexdesk_files::{
    BLOCK, Conflict, Entry, EntryKind, FileError, FileReply, FileRequest, Incoming, MAX_ITEMS,
    Opened, Outgoing, Page, RelativePath, Root, Stamp,
};
use nexdesk_session::collaboration::Capabilities;
use nexdesk_store::{Store, TransferHistoryRecord};
use serde::{Deserialize, Serialize};
use tokio::{
    runtime::Handle,
    sync::{Notify, Semaphore},
    time::Instant,
};

use crate::{
    collaboration::Context,
    cursor::{Post, post_integer, post_string},
    desktop::Target,
    rpc::{CallError, PendingReply, Rpc},
};

const RECONNECT: Duration = Duration::from_secs(22);
const REQUEST: Duration = Duration::from_secs(120);
const MAX_TASKS: usize = 12;
const MAX_PORTS: usize = 16;
pub(crate) const PIPELINE_DEPTH: usize = 16;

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

pub(crate) fn notify_download_root(root: &str) {
    if let Ok(path) = CString::new(root)
        && let Ok(mut listeners) = DOWNLOAD_ROOT_PORTS.lock()
    {
        listeners.retain(|&(port, send)| post_string(port, send, &path));
    }
}

pub(crate) fn notify_transfer_history() {
    if let Ok(mut listeners) = TRANSFER_HISTORY_PORTS.lock() {
        listeners.retain(|&(port, send)| post_integer(port, send, 1));
    }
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
            && let Ok(mut listeners) = DOWNLOAD_PORTS.lock()
        {
            // Deliver once, preferring the newest open window. Removing a
            // child window restores delivery to the main window.
            while let Some(&(port, post)) = listeners.last() {
                if post_string(port, post, &path) {
                    break;
                }
                listeners.pop();
            }
        }
    })
    .await;
}

pub(crate) struct Files {
    local: Mutex<Option<(String, Arc<Root>)>>,
    jobs: Mutex<BTreeMap<u64, Arc<Job>>>,
    gate: Arc<Semaphore>,
    target: Option<Target>,
}

impl Files {
    pub fn new(target: Option<Target>) -> Self {
        Self {
            local: Mutex::new(None),
            jobs: Mutex::new(BTreeMap::new()),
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

    fn permissions(self) -> Capabilities {
        match self {
            Self::Upload => Capabilities::FILE_WRITE,
            Self::Download => Capabilities::FILE_READ,
        }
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
}

#[derive(Clone, Copy, Deserialize)]
#[serde(rename_all = "snake_case")]
pub(crate) enum Control {
    Pause,
    Resume,
    Cancel,
}

#[derive(Clone, Copy, PartialEq, Serialize)]
#[serde(rename_all = "snake_case")]
enum Phase {
    Queued,
    Scanning,
    Transferring,
    Paused,
    Reconnecting,
    Complete,
    Failed,
    Canceled,
}

impl Phase {
    fn terminal(self) -> bool {
        matches!(self, Self::Complete | Self::Failed | Self::Canceled)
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
    items: usize,
    local_directory: String,
    elapsed_secs: u64,
    #[serde(skip)]
    started: Option<Instant>,
}

struct Job {
    progress: Mutex<Progress>,
    action: AtomicU8,
    canceled_notice: Notify,
    spec: TransferSpec,
    root: Arc<Root>,
    local_base: PathBuf,
}

impl Job {
    fn update(&self, apply: impl FnOnce(&mut Progress)) {
        if let Ok(mut state) = self.progress.lock() {
            apply(&mut state);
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
        let mut progress = self.progress.lock().ok()?;
        if progress.phase.terminal() {
            return None;
        }
        let (phase, status) = match error {
            None => (Phase::Complete, "complete"),
            Some(FileError::Canceled) => (Phase::Canceled, "canceled"),
            Some(_) => (Phase::Failed, "failed"),
        };
        progress.phase = phase;
        progress.error = error;
        progress.elapsed_secs = progress
            .started
            .map_or(0, |started| started.elapsed().as_secs());
        let device_id = target?.history_device_id();
        let remote = if progress.direction.is_download() {
            &self.spec.source
        } else {
            &self.spec.destination
        };
        Some(TransferHistoryRecord {
            timestamp_secs: SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .unwrap_or_default()
                .as_secs(),
            direction: progress.direction.as_str().to_owned(),
            file_name: progress.label.clone(),
            device_label: device_id.clone(),
            device_id,
            size_bytes: progress.size,
            elapsed_secs: progress.elapsed_secs,
            status: status.into(),
            local_path: progress.local_directory.clone(),
            remote_path: remote.0.join("/"),
        })
    }

    fn canceled(&self, context: &Context) -> bool {
        self.action.load(Relaxed) == 2 || context.ended.load(Relaxed)
    }

    fn dispatching(&self, context: &Context) -> bool {
        self.action.load(Relaxed) == 0 && !context.ended.load(Relaxed)
    }

    fn cancel(&self) {
        self.action.store(2, Relaxed);
        self.canceled_notice.notify_one();
    }

    async fn wait_canceled(&self, context: &Context) {
        while !self.canceled(context) {
            self.canceled_notice.notified().await;
        }
    }

    async fn ready(&self, context: &Context, phase: Phase) -> Result<(), FileError> {
        while self.action.load(Relaxed) == 1 && !self.canceled(context) {
            self.phase(Phase::Paused);
            tokio::time::sleep(Duration::from_millis(80)).await;
        }
        if self.canceled(context) {
            return Err(FileError::Canceled);
        }
        self.phase(phase);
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
        if !matches!(phase, Phase::Failed | Phase::Canceled) {
            return Err(FileError::Denied);
        }
        self.start_at(
            context,
            job.spec.clone(),
            job.root.clone(),
            job.local_base.clone(),
        )
    }

    pub async fn set_root(&self, path: String) -> Result<(), FileError> {
        if path.is_empty() || path.len() > 2048 {
            return Err(FileError::Invalid);
        }
        let selected = PathBuf::from(&path);
        let root = disk(move || Root::open(&selected)).await?;
        *self.local.lock().map_err(|_| FileError::Io)? = Some((path, Arc::new(root)));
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
                .filter(|link| link.capabilities.any_files())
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
        let link = context
            .link()
            .filter(|link| link.capabilities.includes(Capabilities::FILE_WRITE))
            .ok_or(FileError::Denied)?;
        let pipe = link.files.ok_or(FileError::Disconnected)?;
        mkdir(context, &pipe, path, conflict)
            .await
            .map_err(TransferError::file)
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
        let link = context
            .link()
            .filter(|link| link.capabilities.includes(Capabilities::FILE_WRITE))
            .ok_or(FileError::Denied)?;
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
        disk(move || {
            let _permit = permit;
            let canceled = || context.ended.load(Relaxed);
            match request {
                FileRequest::Rename { from, to } => root.rename(&from, &to, true, canceled),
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
        jobs.retain(|_, job| {
            !job.progress.lock().is_ok_and(|task| {
                if complete_only {
                    task.phase == Phase::Complete
                } else {
                    task.phase.terminal()
                }
            })
        });
        Ok(())
    }

    pub fn busy(&self) -> bool {
        self.snapshot().into_iter().any(|job| !job.phase.terminal())
    }

    pub fn cancel_all(&self) {
        let mut records = Vec::new();
        if let Ok(jobs) = self.jobs.lock() {
            records.extend(jobs.values().filter_map(|job| {
                let error = if job.action.load(Relaxed) == 2 {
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
        if job.action.load(Relaxed) != 2 {
            match control {
                Control::Cancel => job.cancel(),
                Control::Pause => job.action.store(1, Relaxed),
                Control::Resume => job.action.store(0, Relaxed),
            }
        }
        Ok(())
    }

    pub fn start(&self, context: Arc<Context>, spec: TransferSpec) -> Result<u64, FileError> {
        let (label, root) = self
            .local
            .lock()
            .map_err(|_| FileError::Io)?
            .clone()
            .ok_or(FileError::Denied)?;
        self.start_at(context, spec, root, PathBuf::from(label))
    }

    pub async fn upload_path(
        &self,
        context: Arc<Context>,
        path: String,
        destination: RelativePath,
        conflict: Conflict,
    ) -> Result<u64, FileError> {
        let link = context
            .link()
            .filter(|link| link.capabilities.includes(Capabilities::FILE_WRITE))
            .ok_or(FileError::Denied)?;
        let (parent, name) = picked_path(path)?;
        let destination = if destination.0.is_empty() {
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
        };
        self.start_at(context, spec, root, parent)
    }

    fn start_at(
        &self,
        context: Arc<Context>,
        spec: TransferSpec,
        root: Arc<Root>,
        local_base: PathBuf,
    ) -> Result<u64, FileError> {
        spec.source.validate()?;
        spec.destination.validate()?;
        let first = spec.items.first().ok_or(FileError::Invalid)?;
        if spec.items.len() > 128
            || spec.items.iter().collect::<BTreeSet<_>>().len() != spec.items.len()
        {
            return Err(FileError::Invalid);
        }
        for item in &spec.items {
            spec.source.child(item.clone())?;
        }
        if !context
            .link()
            .is_some_and(|link| link.capabilities.includes(spec.direction.permissions()))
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
        if jobs.len() >= MAX_TASKS {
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
        let job = Arc::new(Job {
            progress: Mutex::new(Progress {
                id,
                direction: spec.direction,
                label: first.clone(),
                phase: Phase::Queued,
                error: None,
                bytes: 0,
                size: 0,
                completed: 0,
                items: 0,
                local_directory: directory.to_string_lossy().into_owned(),
                elapsed_secs: 0,
                started: None,
            }),
            action: AtomicU8::new(0),
            canceled_notice: Notify::new(),
            spec: spec.clone(),
            root: root.clone(),
            local_base,
        });
        jobs.insert(id, job.clone());
        let gate = self.gate.clone();
        let target = self.target.clone();
        tokio::spawn(async move {
            let queued = gate.acquire_owned().await;
            let result = if let Ok(_slot) = queued {
                job.update(|progress| progress.started = Some(Instant::now()));
                Work {
                    context,
                    job: job.clone(),
                    root,
                    spec,
                }
                .run()
                .await
            } else {
                Err(FileError::Canceled)
            };
            if let Some(record) = job.finish(result.err(), target.as_ref())
                && let Some(target) = target
            {
                persist_history(target, vec![record]);
            }
            if let (Ok(true), Some(directory)) = (result, download_directory) {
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

struct Work {
    context: Arc<Context>,
    job: Arc<Job>,
    root: Arc<Root>,
    spec: TransferSpec,
}

struct Item {
    source: RelativePath,
    entry: Entry,
    parent: Option<usize>,
}

impl Work {
    async fn run(&self) -> Result<bool, FileError> {
        self.job.ready(&self.context, Phase::Scanning).await?;
        let plan = self.plan().await?;
        self.job.update(|status| {
            status.items = plan.len();
            status.size = plan
                .iter()
                .filter(|item| item.entry.kind == EntryKind::File)
                .map(|item| item.entry.size)
                .fold(0u64, u64::saturating_add);
        });
        let mut destinations: Vec<Option<RelativePath>> = Vec::with_capacity(plan.len());
        let mut completed_bytes = 0u64;
        let mut saved_download = false;
        for item in plan {
            self.job.ready(&self.context, Phase::Transferring).await?;
            let directory = match item.parent {
                Some(parent) => destinations.get(parent).and_then(Option::as_ref),
                None => Some(&self.spec.destination),
            };
            let destination = if let Some(directory) = directory {
                let path = directory.child(item.entry.name)?;
                if item.entry.kind == EntryKind::Directory {
                    let chosen = self.directory(path).await?;
                    saved_download |= self.spec.direction.is_download() && chosen.is_some();
                    chosen.map(|name| directory.child(name)).transpose()?
                } else {
                    let bytes = match self.spec.direction {
                        Direction::Upload => {
                            self.upload(item.source, path, completed_bytes).await?
                        }
                        Direction::Download => {
                            let bytes = self.download(item.source, path, completed_bytes).await?;
                            saved_download |= bytes.is_some();
                            bytes.unwrap_or(0)
                        }
                    };
                    completed_bytes = completed_bytes.saturating_add(bytes);
                    None
                }
            } else {
                None
            };
            destinations.push(destination);
            self.job.update(|status| {
                status.completed += 1;
                status.bytes = completed_bytes;
            });
        }
        Ok(saved_download)
    }

    async fn plan(&self) -> Result<Vec<Item>, FileError> {
        let root = self.children(&self.spec.source).await?;
        let selected: BTreeSet<_> = self.spec.items.iter().collect();
        let mut stack: Vec<_> = root
            .into_iter()
            .filter(|entry| selected.contains(&entry.name))
            .rev()
            .map(|entry| (self.spec.source.clone(), entry, None))
            .collect();
        if stack.len() != selected.len() {
            return Err(FileError::Changed);
        }
        let mut plan = Vec::new();
        while let Some((path, entry, parent)) = stack.pop() {
            self.job.ready(&self.context, Phase::Scanning).await?;
            if plan.len() + stack.len() >= MAX_ITEMS {
                return Err(FileError::Limit);
            }
            let source = path.child(entry.name.clone())?;
            if entry.kind == EntryKind::Directory {
                let children = self.children(&source).await?;
                if children.len() + stack.len() + plan.len() >= MAX_ITEMS {
                    return Err(FileError::Limit);
                }
                stack.extend(
                    children
                        .into_iter()
                        .rev()
                        .map(|entry| (source.clone(), entry, Some(plan.len()))),
                );
            }
            plan.push(Item {
                source,
                entry,
                parent,
            });
        }
        Ok(plan)
    }

    async fn children(&self, path: &RelativePath) -> Result<Vec<Entry>, FileError> {
        let mut after = None;
        let mut entries = Vec::new();
        loop {
            self.job.ready(&self.context, Phase::Scanning).await?;
            let next = if self.spec.direction.is_download() {
                let request = FileRequest::List {
                    path: path.clone(),
                    after: after.clone(),
                };
                let (FileReply::Page { page }, _) = self.retry_call(&request).await? else {
                    return Err(FileError::Io);
                };
                page
            } else {
                let root = self.root.clone();
                let path = path.clone();
                let cursor = after.clone();
                disk(move || root.page(&path, cursor.as_deref())).await?
            };
            entries.extend(next.entries);
            if entries.len() > MAX_ITEMS {
                return Err(FileError::Limit);
            }
            match next.next {
                None => return Ok(entries),
                Some(cursor) if after.as_ref().is_none_or(|prior| &cursor > prior) => {
                    after = Some(cursor)
                }
                _ => return Err(FileError::Invalid),
            }
        }
    }

    async fn directory(&self, path: RelativePath) -> Result<Option<String>, FileError> {
        let conflict = self.spec.conflict;
        if self.spec.direction.is_download() {
            let root = self.root.clone();
            disk(move || root.create_directory(&path, conflict)).await
        } else {
            let (FileReply::Directory { name }, _) = self
                .retry_call(&FileRequest::Directory {
                    id: self.context.next(),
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
        &self,
        path: RelativePath,
        destination: RelativePath,
        base: u64,
    ) -> Result<u64, FileError> {
        let root = self.root.clone();
        let context = self.context.clone();
        let job = self.job.clone();
        let mut source = Some(
            disk(move || Outgoing::open(&root, &path, None, || job.canceled(&context))).await?,
        );
        let stamp = source.as_ref().ok_or(FileError::Io)?.stamp().clone();
        let id = self.context.next();
        let request = FileRequest::WriteOpen {
            id,
            path: destination,
            stamp: stamp.clone(),
            conflict: self.spec.conflict,
        };
        let mut result = tokio::select! {
            biased;
            result = self.upload_segments(id, &request, &stamp, &mut source, base) => result,
            _ = self.job.wait_canceled(&self.context) => Err(FileError::Canceled),
        };
        if result.is_err() {
            self.cancel_remote(id).await;
            if self.job.canceled(&self.context) {
                result = Err(FileError::Canceled);
            }
        }
        result
    }

    async fn upload_segments(
        &self,
        id: u64,
        request: &FileRequest,
        stamp: &Stamp,
        source: &mut Option<Outgoing>,
        base: u64,
    ) -> Result<u64, FileError> {
        loop {
            let pipe = self.pipe().await?;
            let result = self
                .upload_on(&pipe, id, request, stamp, source, base)
                .await;
            match result {
                Err(TransferError::Lost) => self.job.phase(Phase::Reconnecting),
                reply => return reply.map_err(TransferError::file),
            }
        }
    }

    async fn upload_on(
        &self,
        pipe: &Rpc,
        id: u64,
        request: &FileRequest,
        stamp: &Stamp,
        source: &mut Option<Outgoing>,
        base: u64,
    ) -> Result<u64, TransferError> {
        let (FileReply::Destination { status }, _) =
            call(&self.context, pipe, request, Vec::new()).await?
        else {
            return Err(FileError::Invalid.into());
        };
        let offset = match status {
            Opened::Complete { name } => return Ok(if name.is_some() { stamp.size } else { 0 }),
            Opened::Writing { offset } if offset <= stamp.size => offset,
            _ => return Err(FileError::Changed.into()),
        };
        self.upload_file(pipe, id, offset, stamp.size, source, base)
            .await?;
        self.job.ready(&self.context, Phase::Transferring).await?;
        let (FileReply::Complete { name }, _) =
            call(&self.context, pipe, &FileRequest::Commit { id }, Vec::new()).await?
        else {
            return Err(FileError::Invalid.into());
        };
        Ok(if name.is_some() { stamp.size } else { 0 })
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
                self.job.ready(&self.context, Phase::Transferring).await?;
            }
            while next < size
                && pending.len() < PIPELINE_DEPTH
                && self.job.dispatching(&self.context)
            {
                let offset = next;
                let mut reader = source.take().ok_or(FileError::Io)?;
                let (reader, block) = disk(move || {
                    let block = reader.block(offset)?;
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
        &self,
        path: RelativePath,
        destination: RelativePath,
        base: u64,
    ) -> Result<Option<u64>, FileError> {
        let result = tokio::select! {
            biased;
            result = self.download_segments(&path, &destination, base) => result,
            _ = self.job.wait_canceled(&self.context) => Err(FileError::Canceled),
        };
        if result.is_err() {
            self.cancel_remote(0).await;
        }
        result
    }

    async fn download_segments(
        &self,
        path: &RelativePath,
        destination: &RelativePath,
        base: u64,
    ) -> Result<Option<u64>, FileError> {
        let mut expected = None;
        let mut incoming: Option<Incoming> = None;
        loop {
            let pipe = self.pipe().await?;
            let result = self
                .download_on(&pipe, path, destination, base, &mut expected, &mut incoming)
                .await;
            match result {
                Err(TransferError::Lost) => self.job.phase(Phase::Reconnecting),
                Err(error) => return Err(error.file()),
                Ok(size) => return Ok(size),
            }
        }
    }

    async fn download_on(
        &self,
        pipe: &Rpc,
        path: &RelativePath,
        destination: &RelativePath,
        base: u64,
        expected: &mut Option<Stamp>,
        incoming: &mut Option<Incoming>,
    ) -> Result<Option<u64>, TransferError> {
        let request = FileRequest::ReadOpen {
            path: path.clone(),
            expected: expected.clone(),
        };
        let (FileReply::Source { stamp }, _) =
            call(&self.context, pipe, &request, Vec::new()).await?
        else {
            return Err(FileError::Invalid.into());
        };
        if expected.as_ref().is_some_and(|old| old != &stamp) {
            return Err(FileError::Changed.into());
        }
        *expected = Some(stamp.clone());
        if incoming.is_none() {
            let root = self.root.clone();
            let path = destination.clone();
            let spec = stamp.clone();
            let conflict = self.spec.conflict;
            *incoming = disk(move || Incoming::open(&root, &path, spec, conflict)).await?;
        }
        if incoming.is_none() {
            return Ok(None);
        }
        self.download_file(pipe, stamp.size, incoming, base).await?;
        self.job.ready(&self.context, Phase::Transferring).await?;
        let context = self.context.clone();
        let job = self.job.clone();
        let writer = incoming.take().ok_or(FileError::Io)?;
        let name = disk(move || writer.commit(|| job.canceled(&context))).await?;
        Ok(name.map(|_| stamp.size))
    }

    async fn download_file(
        &self,
        pipe: &Rpc,
        size: u64,
        incoming: &mut Option<Incoming>,
        base: u64,
    ) -> Result<(), TransferError> {
        let mut next = incoming.as_ref().ok_or(FileError::Io)?.offset();
        self.progress_bytes(base + next);
        let mut pending = FuturesOrdered::new();
        while next < size || !pending.is_empty() {
            if pending.is_empty() {
                self.job.ready(&self.context, Phase::Transferring).await?;
            }
            while next < size
                && pending.len() < PIPELINE_DEPTH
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
                next += (size - offset).min(BLOCK as u64);
            }
            if let Some((offset, result)) = pending.next().await {
                let (FileReply::Block { offset: server }, block) = result? else {
                    return Err(FileError::Invalid.into());
                };
                if offset != server || block.len() as u64 != (size - offset).min(BLOCK as u64) {
                    return Err(FileError::Changed.into());
                }
                let mut writer = incoming.take().ok_or(FileError::Io)?;
                let (writer, written) = disk(move || {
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

    async fn cancel_remote(&self, id: u64) {
        if let Some(pipe) = self.context.link().and_then(|link| link.files) {
            let _ = tokio::time::timeout(
                Duration::from_secs(2),
                call(
                    &self.context,
                    &pipe,
                    &FileRequest::Cancel { id },
                    Vec::new(),
                ),
            )
            .await;
        }
    }

    fn progress_bytes(&self, bytes: u64) {
        self.job.update(|status| status.bytes = bytes);
    }

    async fn retry_call(&self, request: &FileRequest) -> Result<(FileReply, Vec<u8>), FileError> {
        loop {
            let pipe = self.pipe().await?;
            match call(&self.context, &pipe, request, Vec::new()).await {
                Err(TransferError::Lost) => self.job.phase(Phase::Reconnecting),
                result => return result.map_err(TransferError::file),
            }
        }
    }

    async fn pipe(&self) -> Result<Rpc, FileError> {
        let mut link = self.context.watch_link();
        tokio::time::timeout(RECONNECT, async {
            loop {
                if self.job.canceled(&self.context) {
                    return Err(FileError::Canceled);
                }
                let current = link.borrow_and_update().clone();
                if let Some(link) = current {
                    if !link
                        .capabilities
                        .includes(self.spec.direction.permissions())
                    {
                        return Err(FileError::Denied);
                    }
                    if let Some(files) = link.files.filter(|pipe| !pipe.closed()) {
                        return Ok(files);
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
    File(FileError),
}

impl TransferError {
    fn file(self) -> FileError {
        match self {
            Self::Lost => FileError::Disconnected,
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

async fn mkdir(
    context: &Context,
    pipe: &Rpc,
    path: RelativePath,
    conflict: Conflict,
) -> Result<Option<String>, TransferError> {
    let (FileReply::Directory { name }, _) = call(
        context,
        pipe,
        &FileRequest::Directory {
            id: context.next(),
            path,
            conflict,
        },
        Vec::new(),
    )
    .await?
    else {
        return Err(FileError::Invalid.into());
    };
    Ok(name)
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
    pipe.submit(context.next(), data, request, REQUEST)
        .await
        .map_err(TransferError::from)
}

async fn reply(pending: PendingReply<'_>) -> Result<(FileReply, Vec<u8>), TransferError> {
    let (result, block): (Result<FileReply, FileError>, _) = pending.receive().await?;
    let reply = result?;
    if block.len() > BLOCK || (!matches!(reply, FileReply::Block { .. }) && !block.is_empty()) {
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

    async fn wait_phase(context: &Context, job: u64, phase: Phase) -> Progress {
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
        assert!(matches!(request, FileRequest::List { .. }));
        tokio::time::advance(Duration::from_secs(2)).await;
        let target = Target::Lan("127.0.0.1:53980".parse().unwrap());
        let record = job
            .finish(Some(FileError::Canceled), Some(&target))
            .unwrap();
        assert_eq!(record.elapsed_secs, 2);
        job.cancel();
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
