use std::{
    collections::{BTreeMap, VecDeque},
    ptr,
    sync::{
        Arc, Mutex,
        atomic::{AtomicBool, AtomicU8, AtomicU32, AtomicU64, Ordering::Relaxed},
    },
    time::{Duration, Instant},
};

use nexdesk_files::{Conflict, FileError, RelativePath};
use nexdesk_media::{DesktopPipes, MediaStats, Quality, SoundStatus};
use nexdesk_platform::DisplayMode;
use nexdesk_session::{
    collaboration::{Capabilities, Problem, Reply, Request},
    control::SessionSecurity,
    pairing::HostIdentity,
};
use nexdesk_store::Store;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use tokio::{
    sync::{mpsc, watch},
    task::{JoinHandle, JoinSet},
};

use crate::{
    cursor::{Post, post_integer},
    desktop::{Target, viewer_context, write_json},
    file_transfer::{Control, Files, METADATA_REQUEST, TransferSpec},
    json_snapshot::JsonSnapshot,
    rpc::{CallError, Rpc},
};

mod png;

const REQUEST_LIMIT: usize = 12 * 1024;
const PNG_REQUEST_LIMIT: usize = 64 * 1024;
const RESULT_LIMIT: usize = 64;
const REPLY_LIMIT: usize = 64 * 1024;

pub(crate) struct Context {
    started: Instant,
    quality_epoch: AtomicU64,
    quality_writer: tokio::sync::Mutex<()>,
    ids: AtomicU64,
    submit: mpsc::Sender<Command>,
    transport: watch::Sender<Option<Link>>,
    results: Mutex<BTreeMap<u64, Vec<u8>>>,
    info: Mutex<Info>,
    pub files: Files,
    pub volume: Arc<AtomicU8>,
    pub ended: AtomicBool,
}

#[derive(Clone, Copy)]
pub(crate) struct FileFeatures {
    pub file_changes: bool,
    pub manager: bool,
    pub stat_and_suspend: bool,
    pub cancel_reports_commit: bool,
    pub mode: nexdesk_files::TransferMode,
}

#[derive(Clone)]
pub(crate) struct Link {
    pub capabilities: Capabilities,
    pub quick_files: Arc<AtomicU8>,
    quick_requestable: Arc<AtomicBool>,
    pub files: Option<Rpc>,
    pub file_features: FileFeatures,
    pub remote_upload: Arc<Mutex<Option<RelativePath>>>,
    remote: Rpc,
    identity: HostIdentity,
    session_security: Arc<AtomicBool>,
    wol_relay: Arc<AtomicBool>,
    power_actions: Arc<AtomicBool>,
    virtual_display: Arc<AtomicBool>,
    display_mode_hint: Arc<AtomicBool>,
    privacy: Arc<AtomicU32>,
    clipboard_sync: Arc<AtomicBool>,
    clipboard_media: Arc<AtomicBool>,
    clipboard_text_variant: Arc<AtomicBool>,
    clipboard_png: Arc<png::Transfer>,
}

impl Link {
    fn mode_hint(&self, remembered: Option<DisplayMode>) -> Option<DisplayMode> {
        remembered.filter(|mode| self.display_mode_hint.load(Relaxed) && mode.valid())
    }

    /// Only queried when the viewer stops receiving pictures. Missing stats
    /// cannot establish that a static desktop is still reachable.
    pub async fn sender_frames(&self, id: u64) -> Option<u32> {
        let (Ok(Reply::Diagnostics { media, .. }), body) = self
            .remote
            .call::<_, Result<Reply, nexdesk_session::collaboration::Problem>>(
                id,
                Vec::new(),
                &Request::Diagnostics {
                    include_devices: false,
                },
                Duration::from_millis(900),
            )
            .await
            .ok()?
        else {
            return None;
        };
        (body.is_empty() && media.frame_size.is_some() && media.video_codec.is_some())
            .then_some(media.video_frames)
    }
}

// A request belongs to a particular viewing connection. Never let a queued
// command from a former connection close its replacement.
#[derive(Default)]
enum ControlUpgrade {
    #[default]
    Disabled,
    Available {
        first_id: u64,
    },
    Pending,
    Reconnecting,
}

#[derive(Default, Serialize)]
struct Info {
    recovery: VecDeque<RecoveryEvent>,
    #[serde(skip)]
    control_upgrade: ControlUpgrade,
    #[serde(skip)]
    restore_quality: Option<Quality>,
    #[serde(skip)]
    file_hints: u64,
    capabilities: Option<Capabilities>,
    quality: Option<Quality>,
    media: Option<MediaStats>,
    frames_per_second: Option<f64>,
    kilobits_per_second: Option<f64>,
    sound: SoundStatus,
}

#[derive(Clone, Copy, Debug, Serialize)]
#[serde(rename_all = "snake_case")]
pub(crate) enum RecoveryStage {
    FirstFrame,
    MediaStalled,
    IceInterrupted,
    MediaResumed,
    SourceIdle,
    ChannelClosed,
    TrackEnded,
    PeerFailed,
    Timeout,
    SoftwareDecoderRetry,
    Reconnecting,
}

#[derive(Serialize)]
struct RecoveryEvent {
    at_ms: u64,
    stage: RecoveryStage,
}

#[derive(Default, Serialize)]
pub(crate) struct DesktopMetrics {
    can_request_control: bool,
    route: Option<&'static str>,
    rtt_ms: Option<f64>,
    decode_fps: Option<f64>,
    receive_kbps: Option<f64>,
    video_codec: Option<String>,
    decode_ms: Option<f64>,
    fec_recovered_shards: Option<u64>,
    chroma_444: bool,
    chroma_444_available: bool,
}

#[derive(Deserialize)]
#[serde(tag = "operation", rename_all = "snake_case", deny_unknown_fields)]
pub(crate) enum Operation {
    Remote {
        request: Request,
        #[serde(default)]
        remember: bool,
    },
    LocalRoot {
        path: String,
        #[serde(default)]
        default_inbox: bool,
    },
    List {
        remote: bool,
        path: RelativePath,
        after: Option<String>,
    },
    TargetConflicts {
        remote: bool,
        path: RelativePath,
        items: Vec<String>,
    },
    Directory {
        remote: Option<bool>,
        path: RelativePath,
        conflict: Conflict,
    },
    RenameRemote {
        from: RelativePath,
        to: RelativePath,
    },
    DeleteRemote {
        path: RelativePath,
    },
    RenameLocal {
        from: RelativePath,
        to: RelativePath,
    },
    DeleteLocal {
        path: RelativePath,
    },
    Transfer {
        stage: Option<String>,
        transfer: TransferSpec,
    },
    UploadPath {
        path: String,
        #[serde(default)]
        destination: RelativePath,
        conflict: Option<Conflict>,
    },
    Task {
        task: u64,
        control: Control,
    },
    Retry {
        task: u64,
    },
    ClearFinished {
        #[serde(default)]
        complete_only: bool,
    },
    Volume {
        level: u8,
    },
    RequestControl,
}

pub(crate) struct Command {
    id: u64,
    operation: Operation,
    notify: Option<(i64, Post)>,
    deadline: tokio::time::Instant,
}

impl Context {
    fn changed(&self) {
        self.files.revision.changed();
    }

    pub fn record_recovery(&self, stage: RecoveryStage) {
        if let Ok(mut info) = self.info.lock() {
            if info.recovery.len() >= 32 {
                info.recovery.pop_front();
            }
            self.changed();
            info.recovery.push_back(RecoveryEvent {
                at_ms: self.started.elapsed().as_millis() as u64,
                stage,
            });
        }
    }

    pub fn desktop_metrics(&self) -> DesktopMetrics {
        let Ok(info) = self.info.lock() else {
            return DesktopMetrics::default();
        };
        let ice = info.media.as_ref().and_then(|media| media.ice.as_ref());
        DesktopMetrics {
            can_request_control: matches!(info.control_upgrade, ControlUpgrade::Available { .. }),
            route: ice.map(|path| if path.relayed { "relay" } else { "direct" }),
            rtt_ms: ice
                .map(|path| path.rtt_ms)
                .filter(|rtt| rtt.is_finite() && *rtt >= 0.0),
            decode_fps: info
                .frames_per_second
                .filter(|fps| fps.is_finite() && *fps >= 0.0),
            receive_kbps: info
                .kilobits_per_second
                .filter(|kbps| kbps.is_finite() && *kbps >= 0.0),
            video_codec: info
                .media
                .as_ref()
                .and_then(|media| media.video_codec.clone()),
            decode_ms: info.media.as_ref().and_then(|media| media.decode_ms),
            fec_recovered_shards: info
                .media
                .as_ref()
                .and_then(|media| media.fec_recovered_shards),
            chroma_444: info.media.as_ref().is_some_and(|media| media.chroma_444),
            chroma_444_available: info
                .media
                .as_ref()
                .is_some_and(|media| media.chroma_444_available),
        }
    }

    pub fn new(target: Option<Target>) -> (Arc<Self>, mpsc::Receiver<Command>) {
        let (submit, commands) = mpsc::channel(24);
        (
            Arc::new(Self {
                started: Instant::now(),
                quality_epoch: AtomicU64::new(0),
                quality_writer: tokio::sync::Mutex::new(()),
                ids: AtomicU64::new(1),
                submit,
                transport: watch::channel(None).0,
                results: Mutex::new(BTreeMap::new()),
                info: Mutex::new(Info::default()),
                files: Files::new(target),
                volume: Arc::new(AtomicU8::new(0)),
                ended: AtomicBool::new(false),
            }),
            commands,
        )
    }

    pub fn next(&self) -> u64 {
        self.ids.fetch_add(1, Relaxed)
    }

    pub fn link(&self) -> Option<Link> {
        self.transport.borrow().clone()
    }

    pub fn watch_link(&self) -> watch::Receiver<Option<Link>> {
        self.transport.subscribe()
    }

    fn replace_link(&self, next: Option<Link>) {
        if let Some(previous) = self.transport.send_replace(next) {
            previous.quick_files.store(0, Relaxed);
            self.files.retire_revoked_quick(&previous);
        }
    }

    fn install_link(self: &Arc<Self>, link: Link) {
        self.replace_link(Some(link));
        self.files.schedule_pending_cancel_flush(self);
    }

    #[cfg(test)]
    pub(crate) fn set_test_files(self: &Arc<Self>, files: Rpc, capabilities: Capabilities) {
        self.set_test_file_profile(files, capabilities, true);
    }

    #[cfg(test)]
    pub(crate) fn set_test_file_profile(
        self: &Arc<Self>,
        files: Rpc,
        capabilities: Capabilities,
        file_ops_v2: bool,
    ) {
        self.install_link(Link {
            capabilities,
            file_features: FileFeatures {
                file_changes: true,
                manager: false,
                stat_and_suspend: file_ops_v2,
                cancel_reports_commit: file_ops_v2,
                mode: files.mode,
            },
            files: Some(files.clone()),
            remote_upload: Arc::default(),
            remote: files,
            identity: "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"
                .parse()
                .expect("valid test host identity"),
            session_security: Arc::new(AtomicBool::new(false)),
            wol_relay: Arc::new(AtomicBool::new(false)),
            power_actions: Arc::new(AtomicBool::new(false)),
            virtual_display: Arc::default(),
            display_mode_hint: Arc::default(),
            privacy: Arc::default(),
            clipboard_sync: Arc::new(AtomicBool::new(false)),
            quick_files: Arc::default(),
            quick_requestable: Arc::default(),
            clipboard_media: Arc::default(),
            clipboard_text_variant: Arc::default(),
            clipboard_png: Arc::default(),
        });
    }

    pub fn note_session_security(&self, security: Option<SessionSecurity>) {
        if let Some(link) = self.link() {
            let security = security.as_ref();
            link.virtual_display.store(
                security.and_then(|s| s.virtual_display_supported) == Some(true),
                Relaxed,
            );
            link.display_mode_hint.store(
                security.and_then(|s| s.display_mode_hint) == Some(true),
                Relaxed,
            );
            let quick = match security.and_then(|s| s.quick_files) {
                Some(1) if !link.capabilities.any_files() && link.files.is_some() => 1,
                Some(3)
                    if !link.capabilities.any_files()
                        && link.files.is_some()
                        && link.capabilities.includes(Capabilities::CLIPBOARD)
                        && security.is_some_and(|s| {
                            s.clipboard_sync == Some(true) && s.clipboard_media == Some(true)
                        }) =>
                {
                    3
                }
                _ => 0,
            };
            // Absence on a legacy peer or a terminated grant must not
            // be interpreted as an invitation to request file access.
            link.quick_requestable.store(
                security.and_then(|s| s.quick_files) == Some(0)
                    && !link.capabilities.any_files()
                    && link.files.is_some(),
                Relaxed,
            );
            let previous = link.quick_files.swap(quick, Relaxed);
            if previous & !quick != 0 {
                self.files.retire_revoked_quick(&link);
            }
            link.session_security.store(security.is_some(), Relaxed);
            link.privacy.store(
                security
                    .and_then(|s| s.privacy_capabilities)
                    .unwrap_or_default(),
                Relaxed,
            );
            link.wol_relay
                .store(security.and_then(|s| s.wol_relay) == Some(true), Relaxed);
            link.power_actions.store(
                security.and_then(|value| value.power_actions) == Some(true),
                Relaxed,
            );
            link.clipboard_sync.store(
                security.and_then(|value| value.clipboard_sync) == Some(true),
                Relaxed,
            );
            link.clipboard_media.store(
                security.and_then(|value| value.clipboard_media) == Some(true),
                Relaxed,
            );
            link.clipboard_text_variant.store(
                security.and_then(|value| value.clipboard_text_variant) == Some(true),
                Relaxed,
            );
        }
    }

    fn request_control(&self, id: u64, deadline: tokio::time::Instant) -> Value {
        if tokio::time::Instant::now() >= deadline {
            return json!({"error":"timeout"});
        }
        if self.link().is_none() {
            return json!({"error":"disconnected"});
        }
        if self.files.busy() {
            return json!({"error":"busy"});
        }
        let Ok(mut info) = self.info.lock() else {
            return json!({"error":"unavailable"});
        };
        match info.control_upgrade {
            ControlUpgrade::Available { first_id } if id >= first_id => {
                self.changed();
                info.control_upgrade = ControlUpgrade::Pending;
                json!({"ok":null})
            }
            ControlUpgrade::Pending | ControlUpgrade::Reconnecting => json!({"error":"busy"}),
            _ => json!({"error":"denied"}),
        }
    }

    pub fn start(self: &Arc<Self>, mut commands: mpsc::Receiver<Command>) -> CommandLoop {
        let context = self.clone();
        let task = tokio::spawn(async move {
            let mut remote = JoinSet::new();
            let (local, mut queued) = mpsc::channel::<Command>(12);
            let files = async {
                while let Some(Command {
                    id,
                    operation,
                    notify,
                    deadline,
                }) = queued.recv().await
                {
                    // Queueing consumes the same budget as dispatch. Never poll an
                    // expired future, even when its first poll could issue a write.
                    let reply = if tokio::time::Instant::now() >= deadline {
                        json!({"error": FileError::Timeout})
                    } else {
                        tokio::time::timeout_at(deadline, context.operation(operation))
                            .await
                            .unwrap_or_else(|_| json!({"error": FileError::Timeout}))
                    };
                    context.complete(id, notify, reply);
                }
            };
            tokio::pin!(files);
            loop {
                tokio::select! {
                    _ = &mut files => break,
                    _ = remote.join_next(), if !remote.is_empty() => {}
                    command = commands.recv() => {
                        let Some(Command { id, operation, notify, deadline }) = command else { break };
                        match operation {
                            Operation::Remote { request, remember } => {
                                if remote.len() >= 12 {
                                    context.complete(id, notify, json!({"error":"busy"}));
                                    continue;
                                }
                                let Some(link) = context.link() else {
                                    context.complete(id, notify, json!({"error":"disconnected"}));
                                    continue;
                                };
                                let epoch = if matches!(request, Request::Quality { .. }) {
                                    context.quality_epoch.fetch_add(1, Relaxed) + 1
                                } else { 0 };
                                let context = context.clone();
                                remote.spawn(async move {
                                    let reply = context.remote(id, link, request, remember, epoch).await;
                                    context.complete(id, notify, reply);
                                });
                            }
                            Operation::RequestControl => {
                                context.complete(id, notify, context.request_control(id, deadline));
                            }
                            Operation::Volume { .. } | Operation::Task { .. } | Operation::ClearFinished { .. } => {
                                context.complete(id, notify, context.operation(operation).await);
                            }
                            _ => {
                                if local.try_send(Command { id, operation, notify, deadline }).is_err() {
                                    context.complete(id, notify, json!({"error":"busy"}));
                                }
                            }
                        }
                    }
                }
            }
        });
        CommandLoop {
            context: self.clone(),
            task,
        }
    }

    fn complete(&self, id: u64, notify: Option<(i64, Post)>, reply: Value) {
        let bytes = serde_json::to_vec(&reply)
            .ok()
            .filter(|reply| reply.len() <= REPLY_LIMIT)
            .unwrap_or_else(|| br#"{"error":"limit"}"#.to_vec());
        if let Ok(mut completed) = self.results.lock() {
            if completed.len() >= RESULT_LIMIT {
                completed.pop_first();
            }
            completed.insert(id, bytes);
        }
        if let Some((port, post)) = notify {
            post_integer(port, post, 1);
        }
    }

    pub fn attach(
        self: &Arc<Self>,
        mut pipes: DesktopPipes,
        capabilities: Option<Capabilities>,
        identity: HostIdentity,
        file_features: FileFeatures,
    ) -> (nexdesk_media::ControlPipe, Option<Attachment>) {
        let attachment =
            capabilities
                .zip(pipes.collaboration.take())
                .map(|(capabilities, pipe)| {
                    let (remote, mut tasks) = {
                        let (client, task) = Rpc::new(pipe);
                        (client, vec![task])
                    };
                    let files = pipes.files.take().map(|pipe| {
                        let (client, worker) = Rpc::files(
                            pipe,
                            crate::file_transfer::window(file_features.mode),
                            file_features.mode,
                            identity.to_string(),
                        );
                        tasks.push(worker);
                        client
                    });
                    let previous = self.info.lock().ok().and_then(|info| info.restore_quality);
                    if let Some(quality) = previous {
                        let client = remote.clone();
                        let context = self.clone();
                        let epoch = self.quality_epoch.load(Relaxed);
                        tasks.push(tokio::spawn(async move {
                            for delay in [0, 500, 1500] {
                                if delay > 0 {
                                    tokio::time::sleep(Duration::from_millis(delay)).await;
                                }
                                let result = context
                                    .send_quality(&client, context.next(), epoch, quality)
                                    .await;
                                if !matches!(
                                    result.get("error").and_then(Value::as_str),
                                    Some("busy" | "timeout" | "unavailable")
                                ) {
                                    break;
                                }
                            }
                        }));
                    }
                    self.install_link(Link {
                        capabilities,
                        files,
                        file_features,
                        remote_upload: Arc::default(),
                        remote,
                        identity,
                        session_security: Arc::new(AtomicBool::new(false)),
                        wol_relay: Arc::new(AtomicBool::new(false)),
                        power_actions: Arc::new(AtomicBool::new(false)),
                        virtual_display: Arc::default(),
                        display_mode_hint: Arc::default(),
                        privacy: Arc::default(),
                        clipboard_sync: Arc::new(AtomicBool::new(false)),
                        quick_files: Arc::default(),
                        quick_requestable: Arc::default(),
                        clipboard_media: Arc::default(),
                        clipboard_text_variant: Arc::default(),
                        clipboard_png: Arc::default(),
                    });
                    if let Ok(mut info) = self.info.lock() {
                        self.changed();
                        info.capabilities = Some(capabilities);
                        // Local toolbar hints above the 8-bit wire mask. Never
                        // sent back as capabilities or used to authorize requests.
                        info.file_hints = (u64::from(file_features.file_changes) << 8)
                            | (u64::from(file_features.manager) << 9);
                    }
                    Attachment {
                        context: self.clone(),
                        tasks,
                        previous: None,
                    }
                });
        (pipes.control, attachment)
    }

    async fn operation(self: &Arc<Self>, operation: Operation) -> Value {
        let reply = match operation {
            Operation::Remote { .. } | Operation::RequestControl => {
                return json!({"error":"invalid"});
            }
            Operation::Volume { level } if level <= 100 => {
                if self.volume.swap(level, Relaxed) != level {
                    self.changed();
                }
                Ok(Value::Null)
            }
            Operation::Volume { .. } => Err(FileError::Invalid),
            Operation::LocalRoot {
                path,
                default_inbox,
            } => if default_inbox {
                self.files.set_inbox_root(path).await
            } else {
                self.files.set_root(path).await
            }
            .map(|_| Value::Null),
            Operation::List {
                remote,
                path,
                after,
            } => self
                .files
                .list(self, remote, path, after)
                .await
                .map(|page| json!(page)),
            Operation::TargetConflicts {
                remote,
                path,
                items,
            } => self
                .files
                .target_conflicts(self, remote, path, items)
                .await
                .map(|indices| json!(indices)),
            Operation::Directory {
                remote,
                path,
                conflict,
            } => self
                .files
                .create_directory(self, remote.unwrap_or(true), path, conflict)
                .await
                .map(|name| json!({"name": name})),
            Operation::RenameRemote { from, to } => self
                .files
                .rename_remote(self, from, to)
                .await
                .map(|()| Value::Null),
            Operation::DeleteRemote { path } => self
                .files
                .delete_remote(self, path)
                .await
                .map(|()| Value::Null),
            Operation::RenameLocal { from, to } => self
                .files
                .modify_local(
                    self.clone(),
                    nexdesk_files::FileRequest::Rename { from, to },
                )
                .await
                .map(|()| Value::Null),
            Operation::DeleteLocal { path } => self
                .files
                .modify_local(self.clone(), nexdesk_files::FileRequest::Delete { path })
                .await
                .map(|()| Value::Null),
            Operation::Transfer {
                transfer,
                stage: Some(path),
            } => self
                .files
                .stage_download(self.clone(), transfer, path)
                .await
                .map(|task| json!({"task":task})),
            Operation::Transfer {
                transfer,
                stage: None,
            } => self
                .files
                .start(self.clone(), transfer)
                .map(|task| json!({"task":task})),
            Operation::UploadPath {
                path,
                destination,
                conflict,
            } => self
                .files
                .upload_path(
                    self.clone(),
                    path,
                    destination,
                    conflict.unwrap_or(Conflict::KeepBoth),
                )
                .await
                .map(|task| json!({"task":task})),
            Operation::Task { task, control } => {
                self.files.control(task, control).map(|_| Value::Null)
            }
            Operation::Retry { task } => self
                .files
                .retry(self.clone(), task)
                .map(|task| json!({"task":task})),
            Operation::ClearFinished { complete_only } => self
                .files
                .clear_finished(complete_only)
                .map(|_| Value::Null),
        };
        match reply {
            Ok(value) => json!({"ok":value}),
            Err(error) => json!({"error":error}),
        }
    }

    pub async fn wake_lan(&self, mac: nexdesk_core::MacAddress) -> Value {
        let Some(link) = self.link() else {
            return json!({"error":Problem::Disconnected});
        };
        self.remote(
            self.next(),
            link,
            Request::WakeLan {
                mac: mac.to_string(),
            },
            false,
            0,
        )
        .await
    }

    async fn remote(
        &self,
        id: u64,
        link: Link,
        mut request: Request,
        remember: bool,
        epoch: u64,
    ) -> Value {
        if let Request::Quality { quality } = request {
            return self.send_quality(&link.remote, id, epoch, quality).await;
        }
        if matches!(request, Request::WakeLan { .. }) && !link.wol_relay.load(Relaxed) {
            return json!({"error":Problem::Unsupported});
        }
        if matches!(request, Request::AskQuickFiles) && !link.quick_requestable.load(Relaxed) {
            return json!({"error":Problem::Unsupported});
        }
        if matches!(
            request,
            Request::CreateVirtualDisplay { .. } | Request::RemoveVirtualDisplay
        ) {
            // A transient probe failure can hide support while a lease is
            // still active. The agent owns that lease and decides removal.
            if matches!(request, Request::CreateVirtualDisplay { .. })
                && !link.virtual_display.load(Relaxed)
            {
                return json!({"error": Problem::Unsupported});
            }
            if !link.capabilities.includes(Capabilities::DISPLAY) {
                return json!({"error": Problem::Denied});
            }
        }
        if let Request::SetPrivacyControl { feature, .. } = request
            && link.privacy.load(Relaxed) & feature as u32 == 0
        {
            return json!({"error":Problem::Unsupported});
        }
        if matches!(request, Request::PowerAction { .. }) && !link.power_actions.load(Relaxed) {
            return json!({"error":Problem::Unsupported});
        }
        if request.clipboard_media() {
            if !link.capabilities.includes(Capabilities::CLIPBOARD) {
                return json!({"error":Problem::Denied});
            }
            if matches!(request, Request::ClipboardFiles { .. })
                && ((!link.capabilities.includes(Capabilities::FILE_READ)
                    && link.quick_files.load(Relaxed) != 3)
                    || link.files.is_none())
            {
                return json!({"error":Problem::Denied});
            }
            if !link.clipboard_media.load(Relaxed) {
                return json!({"error":Problem::Unsupported});
            }
            if matches!(request, Request::ClipboardTextProbe { .. })
                && !link.clipboard_text_variant.load(Relaxed)
            {
                return json!({"error":Problem::Unsupported});
            }
            if request.clipboard_png() {
                return link.clipboard_png.run(self, &link, request).await;
            }
        } else if matches!(
            request,
            Request::ClipboardRead
                | Request::ClipboardWrite { .. }
                | Request::ClipboardProbe
                | Request::ClipboardFetch { .. }
                | Request::ClipboardPush { .. }
        ) {
            if !link.capabilities.includes(Capabilities::CLIPBOARD) {
                return json!({"error":Problem::Denied});
            }
            if !matches!(
                request,
                Request::ClipboardRead | Request::ClipboardWrite { .. }
            ) && !link.clipboard_sync.load(Relaxed)
            {
                return json!({"error":Problem::Unsupported});
            }
        }
        let needs_session_security = matches!(
            request,
            Request::SetLockOnDisconnect { .. }
                | Request::Diagnostics {
                    include_devices: true
                }
        );
        if needs_session_security && !link.session_security.load(Relaxed) {
            return json!({"error":"unsupported"});
        }
        let remembered = if let Request::Modes { display, preferred } = &mut request {
            if !link.capabilities.includes(Capabilities::DISPLAY) {
                return json!({"error": Problem::Denied});
            }
            // Resolve the hint locally for this authenticated host. Never
            // forward a field from the UI to an unadvertised legacy peer.
            let identity = link.identity;
            let key = display.clone();
            let saved = tokio::task::spawn_blocking(move || {
                Store::open()
                    .ok()?
                    .display_mode(identity, &key)
                    .ok()
                    .flatten()
            })
            .await
            .ok()
            .flatten();
            *preferred = link.mode_hint(saved);
            saved
        } else {
            None
        };
        let deadline = match request {
            Request::Diagnostics {
                include_devices: false,
            } => Duration::from_millis(1200),
            Request::Diagnostics {
                include_devices: true,
            }
            | Request::SetLockOnDisconnect { .. } => Duration::from_secs(3),
            _ => Duration::from_secs(8),
        };
        let response = link
            .remote
            .call::<_, Result<Reply, nexdesk_session::collaboration::Problem>>(
                id,
                Vec::new(),
                &request,
                deadline,
            )
            .await;
        match response {
            Ok((Ok(reply), body)) if body.is_empty() => {
                if let Request::ClipboardFiles { version } = request {
                    let Reply::ClipboardFiles {
                        version: sent,
                        source,
                        items,
                    } = reply
                    else {
                        return json!({"error":Problem::ClipboardScope});
                    };
                    if version == 0 || sent != version || !link.clipboard_media.load(Relaxed) {
                        return json!({"error":Problem::Changed});
                    }
                    let source = RelativePath(source);
                    if let Err(problem) = source.validate_clipboard_items(&items) {
                        return json!({"error": if problem == FileError::Limit {
                            Problem::ClipboardLimit
                        } else {
                            Problem::ClipboardScope
                        }});
                    }
                    return json!({"ok":Reply::ClipboardFiles { version, source:source.0, items }});
                }
                match &reply {
                    Reply::ClipboardFiles { .. } => return json!({"error":Problem::Denied}),
                    Reply::Confirmed { display, mode } if remember => {
                        let (display, mode) = (display.clone(), *mode);
                        let result = tokio::task::spawn_blocking(move || {
                            Store::open()?.confirm_display_mode(link.identity, &display, mode)
                        })
                        .await;
                        if !matches!(result, Ok(Ok(()))) {
                            return json!({"ok":reply, "warning":"storage"});
                        }
                    }
                    Reply::Modes {
                        display, choices, ..
                    } => {
                        let remembered = remembered.filter(|mode| {
                            matches!(&request, Request::Modes { display: asked, .. } if asked == display)
                                && choices.contains(mode)
                        });
                        return json!({"ok":reply, "remembered":remembered});
                    }
                    _ => {}
                }
                json!({"ok":reply})
            }
            Ok((Err(error), body)) if body.is_empty() => json!({"error":error}),
            Err(CallError::Lost) => json!({"error":"disconnected"}),
            Err(CallError::Timeout) => json!({"error":"timeout"}),
            _ => json!({"error":"invalid"}),
        }
    }

    async fn send_quality(&self, remote: &Rpc, id: u64, epoch: u64, requested: Quality) -> Value {
        let _writer = self.quality_writer.lock().await;
        if self.quality_epoch.load(Relaxed) != epoch {
            return json!({"error":"changed"});
        }
        let response = remote
            .call::<_, Result<Reply, nexdesk_session::collaboration::Problem>>(
                id,
                Vec::new(),
                &Request::Quality { quality: requested },
                Duration::from_secs(8),
            )
            .await;
        match response {
            Ok((Ok(Reply::Quality { quality }), body)) if body.is_empty() => {
                if let Ok(mut info) = self.info.lock() {
                    if self.quality_epoch.load(Relaxed) != epoch {
                        return json!({"error":"changed"});
                    }
                    if info.quality != Some(quality) {
                        self.changed();
                    }
                    info.quality = Some(quality);
                    info.restore_quality = Some(requested);
                }
                json!({"ok": Reply::Quality { quality }})
            }
            Ok((Err(problem), body)) if body.is_empty() => json!({"error": problem}),
            Err(CallError::Lost) => json!({"error":"disconnected"}),
            Err(CallError::Timeout) => json!({"error":"timeout"}),
            _ => json!({"error":"invalid"}),
        }
    }
}

pub(crate) struct CommandLoop {
    context: Arc<Context>,
    task: JoinHandle<()>,
}

impl Drop for CommandLoop {
    fn drop(&mut self) {
        self.context.ended.store(true, Relaxed);
        self.task.abort();
        self.context.files.cancel_all();
    }
}

pub(crate) struct Attachment {
    context: Arc<Context>,
    tasks: Vec<JoinHandle<()>>,
    previous: Option<(Instant, u32, u64)>,
}

impl Attachment {
    pub fn allow_control_request(&self, allowed: bool) {
        if let Ok(mut info) = self.context.info.lock() {
            if !allowed && !matches!(info.control_upgrade, ControlUpgrade::Disabled) {
                self.context.changed();
                info.control_upgrade = ControlUpgrade::Disabled;
            } else if allowed && matches!(info.control_upgrade, ControlUpgrade::Disabled) {
                self.context.changed();
                info.control_upgrade = ControlUpgrade::Available {
                    first_id: self.context.ids.load(Relaxed),
                };
            }
        }
    }

    pub fn take_control_request(&self) -> bool {
        if let Ok(mut info) = self.context.info.lock()
            && matches!(info.control_upgrade, ControlUpgrade::Pending)
        {
            info.control_upgrade = ControlUpgrade::Reconnecting;
            return true;
        }
        false
    }

    pub fn reset_rates(&mut self) {
        self.previous = None;
        if let Ok(mut info) = self.context.info.lock() {
            if info.frames_per_second.is_some() || info.kilobits_per_second.is_some() {
                self.context.changed();
            }
            info.frames_per_second = None;
            info.kilobits_per_second = None;
        }
    }

    pub fn update_sample(&mut self, now: Instant, sample: Option<MediaStats>, sound: SoundStatus) {
        if let Ok(mut info) = self.context.info.lock() {
            let previous_rates = (info.frames_per_second, info.kilobits_per_second);
            let changed = info.sound != sound
                || sample
                    .as_ref()
                    .is_some_and(|stats| info.media.as_ref() != Some(stats));
            info.sound = sound;
            if let Some(stats) = sample {
                if let Some((then, frames, bytes)) = self.previous {
                    let elapsed = now.duration_since(then).as_secs_f64();
                    info.frames_per_second =
                        Some(f64::from(stats.video_frames.saturating_sub(frames)) / elapsed);
                    info.kilobits_per_second =
                        Some(stats.video_bytes.saturating_sub(bytes) as f64 * 0.008 / elapsed);
                }
                self.previous = Some((now, stats.video_frames, stats.video_bytes));
                info.media = Some(stats);
            }
            if changed || previous_rates != (info.frames_per_second, info.kilobits_per_second) {
                self.context.changed();
            }
        }
    }
}

impl Drop for Attachment {
    fn drop(&mut self) {
        self.context.replace_link(None);
        self.context.quality_epoch.fetch_add(1, Relaxed);
        for task in &self.tasks {
            task.abort();
        }
        if let Ok(mut info) = self.context.info.lock() {
            self.context.changed();
            *info = Info {
                recovery: std::mem::take(&mut info.recovery),
                restore_quality: info.restore_quality,
                ..Info::default()
            };
        }
    }
}

/// # Safety
/// The caller provides `length` readable bytes for the whole call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn nexdesk_m3_request(id: u64, input: *const u8, length: usize) -> u64 {
    // SAFETY: This wrapper passes through the caller-owned input buffer.
    unsafe { submit(id, input, length, None) }
}

/// # Safety
/// The caller supplies a readable input buffer and the process-lifetime
/// Dart_PostCObject entry point. The VM safely rejects a closed port.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn nexdesk_m3_request_notify(
    id: u64,
    input: *const u8,
    length: usize,
    port: i64,
    post: Option<Post>,
) -> u64 {
    if port <= 0 {
        return 0;
    }
    let Some(post) = post else { return 0 };
    // SAFETY: The input stays valid for this call and post is a VM entry point.
    unsafe { submit(id, input, length, Some((port, post))) }
}

fn parse_operation(bytes: &[u8]) -> Option<Operation> {
    if !(1..=PNG_REQUEST_LIMIT).contains(&bytes.len()) {
        return None;
    }
    let operation = serde_json::from_slice(bytes).ok()?;
    (bytes.len() <= REQUEST_LIMIT
        || matches!(
            operation,
            Operation::Remote {
                request: Request::ClipboardPngPush { .. },
                ..
            }
        ))
    .then_some(operation)
}

unsafe fn submit(id: u64, input: *const u8, length: usize, notify: Option<(i64, Post)>) -> u64 {
    crate::ffi_guard(0, || {
        if input.is_null() || !(1..=PNG_REQUEST_LIMIT).contains(&length) {
            return 0;
        }
        let Some(context) = viewer_context(id) else {
            return 0;
        };
        // SAFETY: The caller retains its buffer for the bounded parse.
        let Some(operation) = parse_operation(unsafe { std::slice::from_raw_parts(input, length) })
        else {
            return 0;
        };
        let serial = context.next();
        if context
            .submit
            .try_send(Command {
                id: serial,
                operation,
                notify,
                deadline: tokio::time::Instant::now() + METADATA_REQUEST,
            })
            .is_err()
        {
            return 0;
        }
        serial
    })
}

/// # Safety
/// The caller supplies a writable output buffer with the stated capacity.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn nexdesk_m3_poll(
    id: u64,
    request: u64,
    output: *mut u8,
    capacity: usize,
) -> usize {
    crate::ffi_guard(0, || {
        // SAFETY: The caller provides the buffer for the duration of this poll.
        unsafe { poll_reply(id, request, output, capacity, false) }
    })
}

/// Like `nexdesk_m3_poll`, with the result length returned when the buffer is too small.
///
/// # Safety
/// A non-null output must be writable for the stated capacity.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn nexdesk_m3_poll_sized(
    id: u64,
    request: u64,
    output: *mut u8,
    capacity: usize,
) -> usize {
    crate::ffi_guard(0, || {
        // SAFETY: The caller provides the buffer for the duration of this poll.
        unsafe { poll_reply(id, request, output, capacity, true) }
    })
}

unsafe fn poll_reply(id: u64, request: u64, output: *mut u8, capacity: usize, hint: bool) -> usize {
    let Some(context) = viewer_context(id) else {
        return 0;
    };
    let Ok(mut replies) = context.results.lock() else {
        return 0;
    };
    let Some(bytes) = replies.get(&request) else {
        return 0;
    };
    let size = bytes.len();
    if output.is_null() || capacity < size {
        return if hint { size } else { 0 };
    }
    // SAFETY: The caller owns a disjoint output buffer of at least size bytes.
    unsafe { ptr::copy_nonoverlapping(bytes.as_ptr(), output, size) };
    replies.remove(&request);
    size
}

/// # Safety
/// The caller supplies a writable output buffer with the stated capacity.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn nexdesk_m3_info(id: u64, output: *mut u8, capacity: usize) -> usize {
    crate::ffi_guard(0, || {
        info_snapshot(id, |fields| {
            // SAFETY: the caller owns the output buffer for this call.
            unsafe { write_json(fields, output, capacity) }
        })
        .unwrap_or(0)
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn nexdesk_m3_info_snapshot(id: u64) -> *mut JsonSnapshot {
    crate::ffi_guard(ptr::null_mut(), || {
        info_snapshot(id, |fields| JsonSnapshot::new(fields)).unwrap_or(ptr::null_mut())
    })
}

#[derive(Serialize)]
struct FrameDimensions {
    width: u32,
    height: u32,
}

#[derive(Serialize)]
struct CollaborationSnapshot<'a> {
    session: &'a Info,
    system: &'static nexdesk_platform::SystemInfo,
    transport_engine: Option<nexdesk_media::TransportEngine>,
    native_fallback_reason: Option<nexdesk_session::transport::NativeFallbackReason>,
    native_diagnostic: Option<nexdesk_session::native_ice::NativeDiagnostic>,
    render_backend: Option<&'static str>,
    timings: crate::desktop::SessionTimings,
    decoded_frame: FrameDimensions,
    tasks: Vec<crate::file_transfer::Progress>,
    local_root: Option<String>,
    volume: u8,
}

fn info_snapshot<T>(id: u64, read: impl FnOnce(&CollaborationSnapshot<'_>) -> T) -> Option<T> {
    let viewer = crate::preview::lookup(id)?;
    let desktop = viewer.desktop.as_ref()?;
    let context = viewer_context(id)?;
    let size = crate::preview::nexdesk_m1_frame_size(id);
    let timings = desktop.timings();
    let (transport_engine, native_fallback_reason, native_diagnostic) = desktop.transport_status();
    let (render_backend, _) = viewer.render_metrics();
    // system_info is backed by the platform's process-wide OnceLock.
    let system = nexdesk_platform::system_info();
    let tasks = context.files.snapshot();
    let local_root = context.files.root_label();
    let session = context.info.lock().ok()?;
    Some(read(&CollaborationSnapshot {
        session: &session,
        system,
        transport_engine,
        native_fallback_reason,
        native_diagnostic,
        render_backend,
        timings,
        decoded_frame: FrameDimensions {
            width: (size >> 32) as u32,
            height: size as u32,
        },
        tasks,
        local_root,
        volume: context.volume.load(Relaxed),
    }))
}

/// The toolbar needs only the negotiated capabilities and local playback volume.
#[unsafe(no_mangle)]
pub extern "C" fn nexdesk_m3_toolbar_state(id: u64) -> u64 {
    crate::ffi_guard(0, || {
        let Some(context) = viewer_context(id) else {
            return 0;
        };
        let Ok(info) = context.info.lock() else {
            return 0;
        };
        let grant = info.capabilities.map_or(0, |capabilities| {
            (u64::from(capabilities.bits()) | info.file_hints) + 1
        });
        (grant << 8) | u64::from(context.volume.load(Relaxed))
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test(start_paused = true)]
    async fn control_requests_belong_to_the_current_view_and_are_consumed_once() {
        let (context, _commands) = Context::new(None);
        let request =
            |id| context.request_control(id, tokio::time::Instant::now() + METADATA_REQUEST);
        let attach = || {
            let (rpc, _peer) = crate::rpc::test_pipe::pair(1);
            context.set_test_files(rpc, Capabilities::FILE_READ);
            Attachment {
                context: context.clone(),
                tasks: Vec::new(),
                previous: None,
            }
        };
        assert_eq!(request(context.next())["error"], "disconnected");
        let first = attach();
        assert!(!context.desktop_metrics().can_request_control);
        assert_eq!(request(context.next())["error"], "denied");

        first.allow_control_request(true);
        assert!(context.desktop_metrics().can_request_control);
        assert_eq!(
            context.request_control(context.next(), tokio::time::Instant::now())["error"],
            "timeout"
        );
        assert_eq!(request(context.next()), json!({"ok":null}));
        assert!(!context.desktop_metrics().can_request_control);
        assert_eq!(request(context.next())["error"], "busy");
        first.allow_control_request(false);
        assert!(!first.take_control_request());

        first.allow_control_request(true);
        assert_eq!(request(context.next()), json!({"ok":null}));
        let delayed = context.next();
        drop(first);
        assert!(!context.desktop_metrics().can_request_control);
        let second = attach();
        second.allow_control_request(true);
        assert!(!second.take_control_request());
        assert_eq!(request(delayed)["error"], "denied");
        assert_eq!(request(context.next()), json!({"ok":null}));
        second.allow_control_request(true);
        assert!(second.take_control_request());
        assert!(!second.take_control_request());
        assert_eq!(request(context.next())["error"], "busy");
    }

    #[tokio::test]
    async fn wake_only_uses_the_advertised_link_and_sends_no_destination() {
        let (context, _commands) = Context::new(None);
        let (rpc, mut peer) = crate::rpc::test_pipe::pair(1);
        context.set_test_files(rpc, Capabilities::default());
        let mac = "02-00-00-00-00-AA".parse().unwrap();
        for wol_relay in [None, Some(false)] {
            context.note_session_security(Some(SessionSecurity {
                wol_relay,
                ..Default::default()
            }));
            assert_eq!(context.wake_lan(mac).await, json!({"error":"unsupported"}));
            assert!(peer.requests.try_recv().is_err());
        }
        context.note_session_security(Some(SessionSecurity {
            wol_relay: Some(true),
            ..Default::default()
        }));
        let (reply, ()) = tokio::join!(context.wake_lan(mac), async {
            let (id, request, body) = peer.request::<Request>().await;
            assert!(matches!(request, Request::WakeLan { mac } if mac=="02:00:00:00:00:AA"));
            assert!(body.is_empty());
            peer.respond(id, &Ok::<_, Problem>(Reply::Ok), Vec::new())
                .await;
        });
        assert_eq!(reply["ok"]["kind"], "ok");
    }

    #[tokio::test]
    async fn quick_requests_require_an_explicit_invitation_on_the_current_video_link() {
        let (context, _commands) = Context::new(None);
        for caps in [
            Capabilities::CLIPBOARD,
            Capabilities::FILE_READ,
            Capabilities::FILE_DROP,
        ] {
            let (rpc, mut peer) = crate::rpc::test_pipe::pair(1);
            context.set_test_files(rpc, caps);
            for quick_files in [None, Some(0), Some(1), Some(3), Some(9), None] {
                context.note_session_security(Some(SessionSecurity {
                    quick_files,
                    ..Default::default()
                }));
                let link = context.link().unwrap();
                if quick_files == Some(0) && !caps.any_files() {
                    assert!(link.quick_requestable.load(Relaxed));
                    continue;
                }
                assert_eq!(
                    context
                        .remote(context.next(), link, Request::AskQuickFiles, false, 0)
                        .await,
                    json!({"error":"unsupported"})
                );
                assert!(peer.requests.try_recv().is_err());
            }
        }
    }

    #[tokio::test]
    async fn clipboard_files_require_both_grants_and_validate_returned_relative_names() {
        let (context, _commands) = Context::new(None);
        let request = || {
            context.remote(
                context.next(),
                context.link().unwrap(),
                Request::ClipboardFiles { version: 6 },
                false,
                0,
            )
        };
        for grant in [
            Capabilities::FILE_READ,
            Capabilities::CLIPBOARD,
            Capabilities::CLIPBOARD.with(Capabilities::FILE_WRITE),
        ] {
            let (rpc, mut peer) = crate::rpc::test_pipe::pair(1);
            context.set_test_files(rpc, grant);
            context.note_session_security(Some(SessionSecurity {
                clipboard_media: Some(true),
                ..Default::default()
            }));
            assert_eq!(request().await, json!({"error":"denied"}));
            assert!(peer.requests.try_recv().is_err());
        }
        let (rpc, mut peer) = crate::rpc::test_pipe::pair(1);
        context.set_test_files(rpc, Capabilities::CLIPBOARD.with(Capabilities::FILE_READ));
        assert_eq!(request().await, json!({"error":"unsupported"}));
        assert!(peer.requests.try_recv().is_err());
        context.note_session_security(Some(SessionSecurity {
            clipboard_media: Some(true),
            ..Default::default()
        }));
        for (source, name, valid) in [
            ("folder", "ok", true),
            ("..", "ok", false),
            ("folder", "/secret", false),
        ] {
            let (result, ()) = tokio::join!(request(), async {
                let (id, request, _) = peer.request::<Request>().await;
                assert!(matches!(request, Request::ClipboardFiles { version: 6 }));
                let reply = Reply::ClipboardFiles {
                    version: 6,
                    source: vec![source.into()],
                    items: vec![name.into()],
                };
                peer.respond(id, &Ok::<_, Problem>(reply), vec![]).await;
            });
            if valid {
                assert_eq!(result["ok"]["items"], json!(["ok"]));
            } else {
                assert_eq!(result, json!({"error":"clipboard_scope"}));
            }
        }
        assert!(
            serde_json::from_value::<Request>(
                json!({"kind":"clipboard_files","version":6,"path":"/private"})
            )
            .is_err()
        );
    }

    #[tokio::test]
    async fn only_advertised_mode_queries_include_the_preset() {
        let (context, _commands) = Context::new(None);
        let (rpc, _peer) = crate::rpc::test_pipe::pair(1);
        context.set_test_files(rpc, Capabilities::DISPLAY);
        let saved = DisplayMode {
            width: 1920,
            height: 1080,
            refresh_millihz: 60_000,
        };
        for bit in [None, Some(false), Some(true), None] {
            context.note_session_security(Some(SessionSecurity {
                display_mode_hint: bit,
                ..Default::default()
            }));
            let link = context.link().unwrap();
            let request = Request::Modes {
                display: "screen".into(),
                preferred: link.mode_hint(Some(saved)),
            };
            let wire = json!(request);
            if bit == Some(true) {
                assert_eq!(wire["preferred"], json!(saved));
            } else {
                assert_eq!(wire, json!({"kind":"modes","display":"screen"}));
            }
            assert!(
                link.mode_hint(Some(DisplayMode { width: 1, ..saved }))
                    .is_none()
            );
            assert!(matches!(
                serde_json::from_value::<Request>(wire),
                Ok(Request::Modes { .. })
            ));
        }
    }

    #[tokio::test]
    async fn virtual_display_advertisement_cannot_override_the_display_grant() {
        let (context, _commands) = Context::new(None);
        let (rpc, mut peer) = crate::rpc::test_pipe::pair(1);
        context.set_test_files(rpc, Capabilities::default());
        context.note_session_security(Some(SessionSecurity {
            virtual_display_supported: Some(true),
            ..Default::default()
        }));
        let result = context
            .remote(
                context.next(),
                context.link().unwrap(),
                Request::CreateVirtualDisplay {
                    width: 1920,
                    height: 1080,
                    fps: 60,
                    scale_percent: 100,
                },
                false,
                0,
            )
            .await;
        assert_eq!(result, json!({"error":"denied"}));
        context.note_session_security(Some(SessionSecurity {
            virtual_display_supported: Some(false),
            ..Default::default()
        }));
        let remove = context
            .remote(
                context.next(),
                context.link().unwrap(),
                Request::RemoveVirtualDisplay,
                false,
                0,
            )
            .await;
        assert_eq!(remove, json!({"error":"denied"}));
        assert!(peer.requests.try_recv().is_err());
    }

    #[tokio::test]
    async fn virtual_display_probe_blocks_creation_but_never_blocks_removal() {
        let (context, _commands) = Context::new(None);
        let (rpc, mut peer) = crate::rpc::test_pipe::pair(1);
        context.set_test_files(rpc, Capabilities::DISPLAY);
        for request in [
            Request::CreateVirtualDisplay {
                width: 1920,
                height: 1080,
                fps: 60,
                scale_percent: 100,
            },
            Request::RemoveVirtualDisplay,
        ] {
            let call = || {
                context.remote(
                    context.next(),
                    context.link().unwrap(),
                    request.clone(),
                    false,
                    0,
                )
            };
            for bit in [None, Some(false), Some(true)] {
                context.note_session_security(Some(SessionSecurity {
                    virtual_display_supported: bit,
                    ..Default::default()
                }));
                if matches!(request, Request::CreateVirtualDisplay { .. }) && bit != Some(true) {
                    assert_eq!(call().await, json!({"error":"unsupported"}));
                    assert!(peer.requests.try_recv().is_err());
                    continue;
                }
                let (reply, ()) = tokio::join!(call(), async {
                    let (id, req, _) = peer.request::<Request>().await;
                    assert_eq!(json!(req), json!(request));
                    peer.respond(id, &Ok::<_, Problem>(Reply::Ok), Vec::new())
                        .await;
                });
                assert_eq!(reply["ok"]["kind"], "ok");
            }
        }
    }

    #[tokio::test]
    async fn privacy_requires_the_specific_advertised_bit() {
        use nexdesk_session::collaboration::PrivacyFeature;
        let (context, _commands) = Context::new(None);
        let (rpc, mut peer) = crate::rpc::test_pipe::pair(1);
        context.set_test_files(rpc, Capabilities::default());
        let mute = || {
            context.remote(
                context.next(),
                context.link().unwrap(),
                Request::SetPrivacyControl {
                    feature: PrivacyFeature::LocalMute,
                    enabled: true,
                },
                false,
                0,
            )
        };
        for bits in [None, Some(0), Some(3), Some(128)] {
            context.note_session_security(Some(SessionSecurity {
                privacy_capabilities: bits,
                ..Default::default()
            }));
            assert_eq!(mute().await, json!({"error":"unsupported"}));
            assert!(peer.requests.try_recv().is_err());
        }
        context.note_session_security(Some(SessionSecurity {
            privacy_capabilities: Some(4),
            ..Default::default()
        }));
        let (reply, ()) = tokio::join!(mute(), async {
            let (id, req, _) = peer.request::<Request>().await;
            assert!(matches!(
                req,
                Request::SetPrivacyControl {
                    feature: PrivacyFeature::LocalMute,
                    enabled: true
                }
            ));
            let reply = Ok::<_, Problem>(Reply::PrivacyControl { active: 4 });
            peer.respond(id, &reply, Vec::new()).await;
        });
        assert_eq!(reply["ok"]["active"], 4);
        context.note_session_security(None);
        assert_eq!(mute().await, json!({"error":"unsupported"}));
        assert!(peer.requests.try_recv().is_err());
    }

    #[tokio::test]
    async fn clipboard_sync_requires_negotiation_and_a_grant() {
        let (context, _commands) = Context::new(None);
        let (rpc, mut peer) = crate::rpc::test_pipe::pair(1);
        context.set_test_files(rpc, Capabilities::CLIPBOARD);
        let probe = || {
            context.remote(
                context.next(),
                context.link().unwrap(),
                Request::ClipboardProbe,
                false,
                0,
            )
        };
        for security in [None, Some(SessionSecurity::default())] {
            context.note_session_security(security);
            assert_eq!(probe().await, json!({"error": "unsupported"}));
            assert!(peer.requests.try_recv().is_err());
        }
        context.note_session_security(Some(SessionSecurity {
            clipboard_sync: Some(true),
            ..SessionSecurity::default()
        }));
        let (reply, ()) = tokio::join!(probe(), async {
            let (id, request, _) = peer.request::<Request>().await;
            assert!(matches!(request, Request::ClipboardProbe));
            let reply = Ok::<_, Problem>(Reply::ClipboardState {
                version: 12,
                size: 9,
            });
            peer.respond(id, &reply, Vec::new()).await;
        });
        assert_eq!(
            reply,
            json!({"ok":{"kind":"clipboard_state","version":12,"size":9}})
        );
        let (rpc, mut peer) = crate::rpc::test_pipe::pair(1);
        context.set_test_files(rpc, Capabilities::default());
        assert_eq!(probe().await, json!({"error": "denied"}));
        assert!(peer.requests.try_recv().is_err());
    }

    #[test]
    fn clipboard_maximal_escaped_chunks_fit_both_ffi_and_transport_budgets() {
        use nexdesk_session::collaboration::{CLIPBOARD_LIMIT, TEXT_LIMIT, encode, valid_text};
        let text = "\t\n\r\\\""
            .chars()
            .cycle()
            .take(TEXT_LIMIT)
            .collect::<String>();
        assert!(valid_text(&text));
        let request = Request::ClipboardPush {
            version: u64::MAX,
            transfer: u64::MAX,
            offset: CLIPBOARD_LIMIT - TEXT_LIMIT,
            text: text.clone(),
            finish: true,
        };
        let payload = serde_json::to_vec(&json!({"operation":"remote","request":request})).unwrap();
        assert!(payload.len() <= REQUEST_LIMIT);
        assert!(serde_json::from_slice::<Operation>(&payload).is_ok());
        assert!(encode(u64::MAX, &request, Vec::new()).is_some());
        let reply = Reply::ClipboardChunk {
            version: u64::MAX,
            text,
        };
        assert!(serde_json::to_vec(&json!({"ok": reply})).unwrap().len() <= REPLY_LIMIT);
        assert!(encode(u64::MAX, &Ok::<_, Problem>(reply), Vec::new()).is_some());
    }

    #[tokio::test(start_paused = true)]
    async fn metadata_deadline_covers_queue_time_and_ignores_late_replies() -> Result<(), FileError>
    {
        use nexdesk_files::{FileReply, FileRequest};
        use tokio::time::{Instant, advance};

        let (context, commands) = Context::new(None);
        let (rpc, mut peer) = crate::rpc::test_pipe::pair(1);
        context.set_test_files(rpc, Capabilities::FILE_WRITE);
        let _worker = context.start(commands);
        let enqueue = |name: &str| -> Result<u64, FileError> {
            let id = context.next();
            context
                .submit
                .try_send(Command {
                    id,
                    operation: Operation::Directory {
                        remote: Some(true),
                        path: RelativePath(vec![name.into()]),
                        conflict: Conflict::KeepBoth,
                    },
                    notify: None,
                    deadline: Instant::now() + METADATA_REQUEST,
                })
                .map_err(|_| FileError::Busy)?;
            Ok(id)
        };
        let result = |id: u64| {
            context
                .results
                .lock()
                .ok()
                .and_then(|results| serde_json::from_slice::<Value>(results.get(&id)?).ok())
        };
        let first = enqueue("first")?;
        let queued = enqueue("expired")?;
        let (late, _, _) = peer.request::<FileRequest>().await;
        advance(Duration::from_secs(11)).await;
        assert!(result(first).is_none());
        advance(Duration::from_secs(5)).await;
        tokio::task::yield_now().await;
        for id in [first, queued] {
            assert_eq!(result(id), Some(json!({"error":"timeout"})));
        }
        let reply = |name: &str| {
            Ok::<_, FileError>(FileReply::Directory {
                name: Some(name.into()),
            })
        };
        peer.respond(late, &reply("first"), Vec::new()).await;
        let third = enqueue("fresh")?;
        let (id, request, _) = peer.request::<FileRequest>().await;
        assert!(matches!(request, FileRequest::Directory { path, .. } if path.0 == ["fresh"]));
        peer.respond(id, &reply("fresh"), Vec::new()).await;
        tokio::task::yield_now().await;
        assert_eq!(result(third), Some(json!({"ok":{"name":"fresh"}})));
        assert_eq!(result(first), Some(json!({"error":"timeout"})));
        Ok(())
    }

    #[test]
    fn recovery_events_are_bounded_and_new_transports_require_a_fresh_quality_ack() {
        let (context, _commands) = Context::new(None);
        for _ in 0..40 {
            context.record_recovery(RecoveryStage::MediaStalled);
        }
        let quality = Quality::new(nexdesk_media::Preset::Clear, 30);
        {
            let mut info = context.info.lock().unwrap();
            info.quality = Some(quality);
            info.restore_quality = Some(quality);
        }
        drop(Attachment {
            context: context.clone(),
            tasks: Vec::new(),
            previous: None,
        });
        let info = context.info.lock().unwrap();
        assert_eq!(info.recovery.len(), 32);
        assert!(info.quality.is_none());
        assert_eq!(info.restore_quality, Some(quality));
    }

    #[test]
    fn revisions_change_only_when_sample_values_change() {
        let (context, _commands) = Context::new(None);
        let mut attachment = Attachment {
            context: context.clone(),
            tasks: Vec::new(),
            previous: None,
        };
        let revision = &context.files.revision;
        let initial = revision.read();
        let now = Instant::now();
        attachment.update_sample(now, None, SoundStatus::default());
        assert_eq!(revision.read(), initial);
        attachment.update_sample(now, Some(MediaStats::default()), SoundStatus::default());
        assert!(revision.read() > initial);
        let sample = |seconds| now + Duration::from_secs(seconds);
        attachment.update_sample(
            sample(1),
            Some(MediaStats::default()),
            SoundStatus::default(),
        );
        let steady = revision.read();
        attachment.update_sample(
            sample(2),
            Some(MediaStats::default()),
            SoundStatus::default(),
        );
        assert_eq!(revision.read(), steady);
    }

    #[test]
    fn resumed_rates_use_only_visible_samples() {
        let (context, _commands) = Context::new(None);
        let mut attachment = Attachment {
            context: context.clone(),
            tasks: Vec::new(),
            previous: None,
        };
        let start = Instant::now();
        let sample = |attachment: &mut Attachment, seconds, frames| {
            attachment.update_sample(
                start + Duration::from_secs(seconds),
                Some(MediaStats {
                    video_frames: frames,
                    video_bytes: u64::from(frames) * 1000,
                    ..MediaStats::default()
                }),
                SoundStatus::default(),
            );
        };
        sample(&mut attachment, 0, 0);
        sample(&mut attachment, 2, 60);
        assert_eq!(context.desktop_metrics().decode_fps, Some(30.0));
        attachment.reset_rates();
        sample(&mut attachment, 302, 61);
        assert_eq!(context.desktop_metrics().decode_fps, None);
        sample(&mut attachment, 304, 181);
        assert_eq!(context.desktop_metrics().decode_fps, Some(60.0));
        assert_eq!(
            context.info.lock().unwrap().kilobits_per_second,
            Some(480.0)
        );
    }
}
