//! Desktop ABI. The native viewer owns the connection, credentials and input queue.

#[cfg(test)]
use std::thread;
use std::{
    net::SocketAddr,
    ptr,
    sync::{Arc, Mutex},
    time::{Duration, Instant},
};

use nexdesk_core::{DeviceId, LanEndpoint, NativeVideoIssue, TransportPreference};
use nexdesk_directory::{DirectoryClient, ServerOrigin};
use nexdesk_media::{MediaStats, PeerConnectionState, TransportEngine};
use nexdesk_session::{
    ConnectedDesktop, DesktopRequest, FileTransferPeer, SessionError,
    collaboration::Capabilities,
    connect_desktop, connect_via_directory_with_fallback,
    control::{
        Action, ActionKind, ControlMessage, DesktopState, EndReason, Grant, INPUT_SILENCE,
        RECOVERY_GRACE, RESUME_TIME,
    },
    controller::{ControllerIdentity, ControllerKey},
    may_switch_to_webrtc,
    native_ice::{NativeDiagnostic, NativeDiagnostics, NativeStartupStage},
    pairing::{ConnectionSecret, CredentialKind, HostIdentity, PairingError},
    transport::{FileSessionIssue, NativeFallbackReason},
};
use nexdesk_store::{
    DesktopPreferences, HostPreferences, SessionPreset, Store, StoreError, TransferHistoryRecord,
    WorkspacePreferences, WorkspaceProxy, controller_key, credential_write_token,
};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use tokio::sync::{mpsc, oneshot, watch};
use zeroize::Zeroizing;

use crate::{
    collaboration::{Command, Context, DesktopMetrics, FileFeatures, RecoveryStage},
    input_text,
    json_snapshot::JsonSnapshot,
    preview::{self, BUSY, HOST_CHANGED, MEDIA_FAILED, REJECTED, STOPPED, UNREACHABLE, Viewer},
};

static FILE_TRANSFER_PEER: Mutex<Option<FileTransferPeer>> = Mutex::new(None);

mod recovery;
use recovery::{
    ReconnectBudget, VideoLiveness, recently_used_webrtc, remember_webrtc, retryable_resume_error,
    webrtc_decode_stalled,
};

const WAITING_CONSENT: u32 = 9;
const DECLINED: u32 = 10;
const RECONNECTING: u32 = 11;
const VERIFY_IDENTITY: u32 = 12;
const REVOKED: u32 = 13;
const CREDENTIALS: u32 = 14;
const UNSUPPORTED: u32 = 15;
const CAPTURE_FAILED: u32 = 16;
const DEVICE_OFFLINE: u32 = 17;
const DIRECTORY_UNAVAILABLE: u32 = 18;
const RELAY_UNAVAILABLE: u32 = 19;
const DEVICE_KEY_UNAVAILABLE: u32 = 20;
const SAVED_CREDENTIAL_UNAVAILABLE: u32 = 21;
const PROTOCOL_UPGRADE: u32 = 22;
const TRANSPORT_MISMATCH: u32 = 23;
const WEBRTC_UNAVAILABLE: u32 = 24;
const NATIVE_UNAVAILABLE: u32 = 25;
const NATIVE_REMOTE_UNSUPPORTED: u32 = 26;
const NATIVE_LOCAL_GATHER_FAILED: u32 = 27;
const NATIVE_LOCAL_GATHER_TIMEOUT: u32 = 28;
const NATIVE_REMOTE_GATHER_FAILED: u32 = 29;
const NATIVE_NO_REMOTE_CANDIDATES: u32 = 30;
const NATIVE_NO_COMMON_CODEC: u32 = 31;
const NATIVE_ICE_TIMEOUT: u32 = 32;
const NATIVE_ICE_FAILED: u32 = 33;
const NATIVE_FIRST_FRAME_TIMEOUT: u32 = 34;
const NATIVE_STARTUP_FAILED: u32 = 35;
const NATIVE_LINK_LOST: u32 = 36;
const TRANSPORT_PREFERENCE_UNAVAILABLE: u32 = 37;
const NATIVE_REMOTE_NO_DISPLAY: u32 = 38;
const NATIVE_REMOTE_SYSTEM_PICKER: u32 = 39;
const NATIVE_REMOTE_MACOS_VERSION: u32 = 40;
const NATIVE_REMOTE_SOFTWARE_ENCODING: u32 = 41;
const NATIVE_REMOTE_VP8: u32 = 42;
const NATIVE_NEGOTIATION_FAILED: u32 = 43;
const NATIVE_REMOTE_SCREEN_RECORDING_DENIED: u32 = 44;
const FILE_SHARE_UNAVAILABLE: u32 = 45;
const FILE_RECEIVE_UNAVAILABLE: u32 = 46;
const FILE_ACCESS_DISABLED: u32 = 47;
const FILE_TRUST_REQUIRED: u32 = 48;
const FILE_DECLINED: u32 = 49;
const FILE_APPROVAL_TIMEOUT: u32 = 50;
const FILE_DROP_UNCONFIRMED: u32 = 51;
const DESKTOP_DECLINED: u32 = 52;
const DESKTOP_APPROVAL_TIMEOUT: u32 = 53;
pub(crate) const PAIRING_DOWNGRADE: u32 = 54;
const UNSUPPORTED_TURN_TRANSPORT: u32 = 55;
const DIRECTORY_LIMITED: u32 = 56;
const DIRECTORY_NOT_READY: u32 = 57;
const FORWARD_UNAVAILABLE: u32 = 58;
const MAX_OUTPUT: usize = 64 * 1024;
const DEVICE_AUTHORIZATION: u32 = 8;
const AUTO_CONFIRM_IDENTITY: u32 = 16;
const SECURITY_PASSWORD: u32 = 32;
const RENDERS_SYSTEM_CURSOR: u32 = 64;
const NATIVE_UDP_ONLY: u32 = 128;
const WEBRTC_ONLY: u32 = 256;
const FILES_ONLY: u32 = 512;

pub(crate) struct DesktopContext {
    actions: mpsc::Sender<QueuedAction>,
    trusted: watch::Sender<bool>,
    release: watch::Sender<u64>,
    video_visible: watch::Sender<bool>,
    info: Arc<Mutex<DesktopInfo>>,
    pub(crate) info_revision: crate::Revision,
    pub(crate) cursor: crate::cursor::CursorPorts,
    collaboration: Option<Arc<Context>>,
    file_companion: Mutex<Option<FileCompanion>>,
}

impl DesktopContext {
    #[cfg(test)]
    pub(crate) fn for_visibility_test() -> (Self, watch::Receiver<bool>, watch::Receiver<u64>) {
        let (video_visible, visibility) = watch::channel(true);
        let (release, releases) = watch::channel(0);
        let context = Self {
            actions: mpsc::channel(1).0,
            trusted: watch::channel(false).0,
            release,
            video_visible,
            info: Arc::default(),
            info_revision: Default::default(),
            cursor: Default::default(),
            collaboration: None,
            file_companion: Mutex::default(),
        };
        (context, visibility, releases)
    }

    pub(crate) fn set_video_visible(&self, visible: bool) {
        let changed = self.video_visible.send_if_modified(|current| {
            let changed = *current != visible;
            *current = visible;
            changed
        });
        if changed && !visible {
            self.release_input();
        }
    }

    fn release_input(&self) {
        self.release
            .send_modify(|epoch| *epoch = epoch.wrapping_add(1));
    }

    pub(crate) fn timings(&self) -> SessionTimings {
        self.info
            .lock()
            .map(|info| info.timings.clone())
            .unwrap_or_default()
    }

    pub(crate) fn transport_status(
        &self,
    ) -> (
        Option<TransportEngine>,
        Option<NativeFallbackReason>,
        Option<NativeDiagnostic>,
    ) {
        self.info.lock().map_or((None, None, None), |info| {
            let diagnostic = info
                .native_attempt
                .as_ref()
                .and_then(NativeDiagnostics::latest)
                .or_else(|| info.previous_native_diagnostic.clone());
            (
                info.transport_engine,
                info.native_fallback_reason,
                diagnostic,
            )
        })
    }
}

#[derive(Clone, Default, Serialize)]
pub(crate) struct SessionTimings {
    #[serde(skip)]
    started: Option<Instant>,
    #[serde(skip)]
    selection: Option<(Instant, String, u64)>,
    #[serde(skip_serializing_if = "Option::is_none")]
    first_frame_ms: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    source_switch_ms: Option<u64>,
}

impl SessionTimings {
    fn first_frame(&mut self, now: Instant) {
        self.first_frame_ms = self
            .started
            .take()
            .map(|start| (now - start).as_millis() as u64);
    }

    fn observe(&mut self, next: &DesktopState, now: Instant) {
        if let Some((start, display, generation)) = &self.selection
            && *generation != next.generation
        {
            self.source_switch_ms =
                (*display == next.selected).then(|| (now - *start).as_millis() as u64);
            self.selection = None;
        }
    }
}

#[derive(Default, Serialize)]
struct DesktopInfo {
    #[serde(skip)]
    timings: SessionTimings,
    #[serde(skip)]
    revision: crate::Revision,
    connection_attempt: u32,
    attempted_engine: Option<TransportPreference>,
    identity: Option<String>,
    desktop: DesktopState,
    media_interrupted: bool,
    storage_failed: bool,
    saved_credentials: Option<bool>,
    transport_engine: Option<TransportEngine>,
    #[serde(skip_serializing_if = "Option::is_none")]
    native_fallback_reason: Option<NativeFallbackReason>,
    // Only the current attempt's terminal code is needed by the connection
    // dialog. Do not copy detail text or a previous attempt into this field.
    #[serde(skip_serializing_if = "Option::is_none")]
    native_diagnostic_code: Option<&'static str>,
    #[serde(skip)]
    native_attempt: Option<NativeDiagnostics>,
    #[serde(skip)]
    previous_native_diagnostic: Option<NativeDiagnostic>,
}

impl DesktopInfo {
    fn native_startup_stage(&self, status: u32) -> Option<NativeStartupStage> {
        if status != WAITING_CONSENT {
            return None;
        }
        self.native_attempt.as_ref()?.startup_stage()
    }

    fn begin_attempt(&mut self, diagnostics: Option<NativeDiagnostics>) {
        self.revision.changed();
        self.timings = SessionTimings {
            started: Some(Instant::now()),
            ..Default::default()
        };
        self.connection_attempt = self.connection_attempt.saturating_add(1);
        self.attempted_engine = Some(if diagnostics.is_some() {
            TransportPreference::NativeUdp
        } else {
            TransportPreference::WebRtc
        });
        self.native_diagnostic_code = None;
        if let Some(previous) = std::mem::replace(&mut self.native_attempt, diagnostics)
            && let Some(previous) = previous.latest()
        {
            self.previous_native_diagnostic = Some(previous);
        }
    }

    fn native_failure(&mut self, reason: NativeFallbackReason) {
        let Some(diagnostics) = &self.native_attempt else {
            return;
        };
        self.revision.changed();
        if let Some(diagnostic) = diagnostics.latest() {
            self.native_diagnostic_code = Some(diagnostic.code);
        } else {
            diagnostics.fail_if_empty(reason.code(), reason.to_string());
            self.native_diagnostic_code = Some(reason.code());
        }
    }
}

#[derive(Serialize)]
struct DesktopSnapshot<'a> {
    #[serde(flatten)]
    info: &'a DesktopInfo,
    #[serde(flatten)]
    metrics: DesktopMetrics,
    #[serde(skip_serializing_if = "Option::is_none")]
    native_startup_stage: Option<NativeStartupStage>,
    os: &'a str,
    app_version: &'a str,
    render_backend: Option<&'static str>,
    render_ms: Option<f64>,
}

struct ConnectOptions {
    file_parent: Option<u64>,
    delivery: Vec<(String, Option<u64>)>,
    credential_token: u64,
    target: Target,
    code: Option<ConnectionSecret>,
    cloud_pin: Option<HostIdentity>,
    remember: bool,
    control: bool,
    capabilities: Option<Capabilities>,
    device_authorization: bool,
    auto_confirm_identity: bool,
    renders_system_cursor: bool,
    force_relay: bool,
    transport_engine: Option<TransportPreference>,
    video_enabled: bool,
    approved_host: Option<(HostIdentity, Option<ControllerKey>)>,
}

#[derive(Clone)]
struct FileCompanion {
    file_parent: Option<u64>,
    target: Target,
    identity: HostIdentity,
    code: ConnectionSecret,
    controller: Option<ControllerKey>,
    desktop_grant: Capabilities,
    force_relay: bool,
    transport: TransportPreference,
}

fn companion_file_request(grant: Capabilities, request_access: bool) -> Option<Capabilities> {
    if grant.includes(Capabilities::FILE_DROP) {
        return None;
    }
    let files = Capabilities::FILE_READ.with(Capabilities::FILE_WRITE);
    let inherited = grant.intersection(files);
    // Never widen a partial grant. With no file grant, an explicit menu action
    // may *request* a separate session; the host still authorizes that session.
    if inherited.any_files() {
        Some(inherited)
    } else {
        request_access.then_some(files)
    }
}

/// Silent reuse (including drag and drop) requires a live desktop file grant.
#[unsafe(no_mangle)]
pub extern "C" fn nexdesk_m4_connect_files(source: u64) -> u64 {
    connect_companion_files(source, false)
}

/// User-initiated file manager. The desktop's grant remains unchanged.
#[unsafe(no_mangle)]
pub extern "C" fn nexdesk_m4_request_files(source: u64) -> u64 {
    connect_companion_files(source, true)
}

fn connect_companion_files(source: u64, request_access: bool) -> u64 {
    crate::ffi_guard(0, || {
        let Some(viewer) = preview::lookup(source) else {
            return 0;
        };
        let Some(companion) = viewer
            .desktop
            .as_ref()
            .and_then(|desktop| desktop.file_companion.lock().ok()?.clone())
        else {
            return 0;
        };
        if preview::nexdesk_m1_status(source) != preview::STREAMING {
            return 0;
        }
        let Some(requested) = companion_file_request(companion.desktop_grant, request_access)
        else {
            return 0;
        };
        spawn_viewer(ConnectOptions {
            delivery: Vec::new(),
            credential_token: credential_write_token(),
            file_parent: companion.file_parent,
            target: companion.target,
            code: Some(companion.code),
            cloud_pin: None,
            remember: false,
            control: false,
            capabilities: Some(requested),
            device_authorization: companion.controller.is_some(),
            auto_confirm_identity: false,
            renders_system_cursor: false,
            force_relay: companion.force_relay,
            transport_engine: Some(companion.transport),
            video_enabled: false,
            approved_host: Some((companion.identity, companion.controller)),
        })
    })
}

#[derive(Clone)]
pub(crate) enum Target {
    Lan(SocketAddr),
    Directory(ServerOrigin, DeviceId),
}

fn history_label(id: &str, label: String, host_name: String) -> String {
    if (label.is_empty() || label == id) && !host_name.is_empty() {
        host_name
    } else {
        label
    }
}

impl Target {
    pub(crate) fn history_device_id(&self) -> String {
        match self {
            Self::Lan(endpoint) => endpoint.to_string(),
            Self::Directory(_, device) => device.to_string(),
        }
    }

    pub(crate) fn history_device_label(&self, store: &Store, id: &str) -> Option<String> {
        match self {
            Self::Lan(_) => store
                .recent()
                .ok()?
                .into_iter()
                .find(|device| device.endpoint == id)
                .map(|device| history_label(id, device.label, device.host_name)),
            Self::Directory(origin, _) => store
                .directory_recent()
                .ok()?
                .into_iter()
                .find(|device| device.origin == origin.as_str() && device.device == id)
                .map(|device| history_label(id, device.label, device.host_name)),
        }
    }

    fn mode(&self) -> &'static str {
        match self {
            Self::Lan(_) => "lan",
            Self::Directory(_, _) => "id",
        }
    }

    fn pin(&self, store: &Store) -> Result<Option<HostIdentity>, StoreError> {
        match self {
            Self::Lan(address) => store.pin(*address),
            Self::Directory(origin, device) => store.directory_pin(origin, device),
        }
    }

    fn remembered(
        &self,
        store: &Store,
    ) -> Result<Option<(HostIdentity, ConnectionSecret)>, StoreError> {
        match self {
            Self::Lan(address) => store.remembered_secret(*address),
            Self::Directory(origin, device) => store.directory_secret(origin, device),
        }
    }

    fn connected_if_current(
        &self,
        store: &Store,
        identity: HostIdentity,
        code: Option<&ConnectionSecret>,
        token: u64,
    ) -> Result<Option<bool>, StoreError> {
        match self {
            Self::Lan(address) => {
                store.connected_secret_if_current(*address, identity, code, token)
            }
            Self::Directory(origin, device) => {
                store.directory_connected_secret_if_current(origin, device, identity, code, token)
            }
        }
    }
}

struct QueuedAction {
    release_epoch: u64,
    action: Action,
}

impl QueuedAction {
    fn after_release(
        self,
        epoch: &mut watch::Receiver<u64>,
        send_release: impl FnOnce(),
    ) -> Option<Action> {
        let current = epoch.borrow_and_update();
        // A release can arrive between polling the priority branch and receiving this action.
        if current.has_changed() {
            send_release();
        }
        // Losing keyboard focus invalidates queued input. A monitor selection
        // carries its own capture generation and remains valid across releases.
        (self.release_epoch == *current || self.action.kind() == ActionKind::Select)
            .then_some(self.action)
    }
}

struct Commands {
    metadata: watch::Sender<RecentMetadata>,
    actions: mpsc::Receiver<QueuedAction>,
    trusted: watch::Receiver<bool>,
    release: watch::Receiver<u64>,
    video_visible: watch::Receiver<bool>,
    cancel: oneshot::Receiver<()>,
    collaboration: Option<mpsc::Receiver<Command>>,
}

/// # Safety
/// Text buffers must be valid for their lengths throughout this call, as in M1.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn nexdesk_m2_connect(
    address: *const u8,
    address_len: usize,
    port: u16,
    code: *const u8,
    code_len: usize,
    flags: u32,
) -> u64 {
    crate::ffi_guard(0, || {
        // SAFETY: Both buffers are borrowed only during argument validation.
        let (Ok(address), Ok(code)) = (unsafe { input_text(address, address_len) }, unsafe {
            input_text(code, code_len)
        }) else {
            return 0;
        };
        connect_viewer(address, port, code, flags, None)
    })
}

/// # Safety
/// Text buffers must be valid for their lengths throughout this call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn nexdesk_m3_connect(
    address: *const u8,
    address_len: usize,
    port: u16,
    code: *const u8,
    code_len: usize,
    flags: u32,
    capabilities: u32,
) -> u64 {
    crate::ffi_guard(0, || {
        // SAFETY: Both buffers are borrowed for this call only.
        let (Ok(address), Ok(code)) = (unsafe { input_text(address, address_len) }, unsafe {
            input_text(code, code_len)
        }) else {
            return 0;
        };
        let Some(capabilities) = Capabilities::from_bits(capabilities) else {
            return 0;
        };
        connect_viewer(address, port, code, flags, Some(capabilities))
    })
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct DirectoryConnect<'a> {
    #[serde(default)]
    delivery: Vec<(String, Option<u64>)>,
    #[serde(default)]
    lan_port: Option<u16>,
    origin: &'a str,
    device: &'a str,
    code: &'a str,
    cloud_ticket: Option<u64>,
    flags: u32,
    capabilities: u32,
    #[serde(default)]
    force_relay: bool,
}

/// # Safety
/// `request` must borrow `length` readable bytes for this call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn nexdesk_m4_connect(request: *const u8, length: usize) -> u64 {
    crate::ffi_guard(0, || {
        if request.is_null() || !(1..=16384).contains(&length) {
            return 0;
        }
        // SAFETY: The caller provides the immutable request for the duration of this call.
        let Ok(options) = serde_json::from_slice::<DirectoryConnect>(unsafe {
            std::slice::from_raw_parts(request, length)
        }) else {
            return 0;
        };
        let Some(capabilities) = Capabilities::from_bits(options.capabilities) else {
            return 0;
        };
        let target = if let Some(port) = options.lan_port {
            if !options.origin.is_empty()
                || options.force_relay
                || capabilities != Capabilities::FILE_DROP
            {
                return 0;
            }
            let Ok(endpoint) = LanEndpoint::parse(options.device, &port.to_string()) else {
                return 0;
            };
            Target::Lan(endpoint.socket_addr())
        } else {
            let (Ok(origin), Ok(device)) = (options.origin.parse(), options.device.parse()) else {
                return 0;
            };
            Target::Directory(origin, device)
        };
        start_viewer(
            target,
            options.code,
            options.flags,
            Some(capabilities),
            options.force_relay,
            options.delivery,
            options.cloud_ticket,
        )
    })
}

fn connect_viewer(
    address: &str,
    port: u16,
    code: &str,
    flags: u32,
    capabilities: Option<Capabilities>,
) -> u64 {
    let Ok(address) = LanEndpoint::parse(address, &port.to_string()) else {
        return 0;
    };
    start_viewer(
        Target::Lan(address.socket_addr()),
        code,
        flags,
        capabilities,
        false,
        Vec::new(),
        None,
    )
}

fn start_viewer(
    target: Target,
    code: &str,
    flags: u32,
    capabilities: Option<Capabilities>,
    force_relay: bool,
    delivery: Vec<(String, Option<u64>)>,
    cloud_ticket: Option<u64>,
) -> u64 {
    if capabilities == Some(Capabilities::FILE_DROP) {
        if !nexdesk_files::TransferStore::valid_delivery(&delivery) {
            return 0;
        }
    } else if !delivery.is_empty() {
        return 0;
    }
    if flags
        & !(15
            | AUTO_CONFIRM_IDENTITY
            | SECURITY_PASSWORD
            | RENDERS_SYSTEM_CURSOR
            | NATIVE_UDP_ONLY
            | WEBRTC_ONLY
            | FILES_ONLY)
        != 0
        || flags & DEVICE_AUTHORIZATION != 0 && capabilities.is_none()
        || flags & FILES_ONLY == 0
            && capabilities.is_some_and(|caps| caps.includes(Capabilities::FILE_DROP))
        || flags & FILES_ONLY != 0
            && (flags & 1 != 0 || !capabilities.is_some_and(Capabilities::is_file_request))
    {
        return 0;
    }
    let transport_engine = match flags & (NATIVE_UDP_ONLY | WEBRTC_ONLY) {
        0 => None,
        NATIVE_UDP_ONLY => Some(TransportPreference::NativeUdp),
        WEBRTC_ONLY => Some(TransportPreference::WebRtc),
        _ => return 0,
    };
    let mut cloud_pin = None;
    let manual = if let Some(ticket) = cloud_ticket {
        if !code.is_empty() || flags & 6 != 0 {
            return 0;
        }
        let Some((pin, secret)) = crate::account::consume(ticket, &target) else {
            return 0;
        };
        cloud_pin = Some(pin);
        Some(secret)
    } else if code.is_empty() && flags & 4 != 0 {
        None
    } else {
        let parsed = if flags & SECURITY_PASSWORD == 0 {
            ConnectionSecret::entered(code.as_bytes())
        } else {
            // Old desktop builds can still supply a legacy keyring hint.
            ConnectionSecret::parse(code.as_bytes(), CredentialKind::Security)
        };
        let Ok(code) = parsed else {
            return 0;
        };
        Some(code)
    };
    spawn_viewer(ConnectOptions {
        delivery,
        credential_token: credential_write_token(),
        target,
        code: manual,
        cloud_pin,
        remember: flags & 2 != 0,
        control: flags & 1 != 0,
        capabilities,
        device_authorization: flags & DEVICE_AUTHORIZATION != 0,
        auto_confirm_identity: flags & AUTO_CONFIRM_IDENTITY != 0,
        renders_system_cursor: flags & RENDERS_SYSTEM_CURSOR != 0,
        force_relay,
        transport_engine,
        video_enabled: flags & FILES_ONLY == 0,
        file_parent: None,
        approved_host: None,
    })
}

fn spawn_viewer(options: ConnectOptions) -> u64 {
    nexdesk_session::NativeIceLog::install_if_unset();
    let (actions, receive_actions) = mpsc::channel(96);
    let (trusted, trust) = watch::channel(false);
    let (release, release_requests) = watch::channel(0);
    let (video_visible, visibility) = watch::channel(true);
    let (cancel, canceled) = oneshot::channel();
    let (collaboration, operations) = match options.capabilities {
        Some(_) => {
            let (context, commands) = Context::new(Some(options.target.clone()));
            (Some(context), Some(commands))
        }
        None => (None, None),
    };
    let info_revision = collaboration
        .as_ref()
        .map(|c| c.files.revision.clone())
        .unwrap_or_default();
    let state = DesktopContext {
        actions,
        trusted,
        release,
        video_visible,
        info: Arc::new(Mutex::new(DesktopInfo {
            revision: info_revision.clone(),
            ..Default::default()
        })),
        info_revision,
        cursor: Default::default(),
        collaboration,
        file_companion: Mutex::default(),
    };
    let Some((id, viewer)) = Viewer::create(Some(state), cancel) else {
        return 0;
    };
    let commands = Commands {
        metadata: watch::Sender::new(RecentMetadata::default()),
        actions: receive_actions,
        trusted: trust,
        release: release_requests,
        video_visible: visibility,
        cancel: canceled,
        collaboration: operations,
    };
    let Ok(runtime) = crate::runtime() else {
        preview::nexdesk_m1_disconnect(id);
        return 0;
    };
    runtime.spawn(async move {
        let status = run(&viewer, options, commands).await;
        viewer.set_status(status);
        viewer.clear();
    });
    id
}

pub(crate) fn viewer_context(id: u64) -> Option<Arc<Context>> {
    preview::lookup(id)?.desktop.as_ref()?.collaboration.clone()
}

#[unsafe(no_mangle)]
pub extern "C" fn nexdesk_m2_trust(id: u64) -> bool {
    crate::ffi_guard(false, || {
        if preview::nexdesk_m1_status(id) != VERIFY_IDENTITY {
            return false;
        }
        preview::lookup(id)
            .and_then(|viewer| {
                viewer
                    .desktop
                    .as_ref()
                    .map(|desktop| desktop.trusted.send(true).is_ok())
            })
            .unwrap_or(false)
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn nexdesk_m2_video_visible(id: u64, visible: bool) -> bool {
    crate::ffi_guard(false, || {
        preview::lookup(id).is_some_and(|viewer| viewer.update_visibility(0, Some(visible)))
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn nexdesk_m2_subscription_visible(id: u64, token: u64, visible: bool) -> bool {
    crate::ffi_guard(false, || {
        token != 0
            && preview::lookup(id)
                .is_some_and(|viewer| viewer.update_visibility(token, Some(visible)))
    })
}

/// # Safety
/// `display` must contain `length` readable UTF-8 bytes, or be null with length zero.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn nexdesk_m2_action(
    id: u64,
    kind: i32,
    generation: u64,
    x: i32,
    y: i32,
    code: u32,
    down: bool,
    display: *const u8,
    length: usize,
) -> bool {
    crate::ffi_guard(false, || {
        let Some(viewer) = preview::lookup(id) else {
            return false;
        };
        let Some(desktop) = &viewer.desktop else {
            return false;
        };
        if kind == ActionKind::Release as i32 {
            desktop.release_input();
            return true;
        }
        // SAFETY: No borrowed pointer survives the current call.
        let Ok(display) = (unsafe { input_text(display, length) }) else {
            return false;
        };
        let action = Action {
            kind,
            generation,
            x,
            y,
            code,
            down,
            display: display.to_owned(),
            video_visible: None,
            pointer: None,
        };
        if !action.valid()
            || !matches!(
                action.kind(),
                ActionKind::Select
                    | ActionKind::Move
                    | ActionKind::Button
                    | ActionKind::Wheel
                    | ActionKind::Key
            )
        {
            return false;
        }
        let release_epoch = *desktop.release.borrow();
        if desktop
            .actions
            .try_send(QueuedAction {
                release_epoch,
                action,
            })
            .is_ok()
        {
            return true;
        }
        desktop.release_input();
        false
    })
}

/// # Safety
/// `output` must provide `capacity` writable bytes for the duration of this call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn nexdesk_m2_info(id: u64, output: *mut u8, capacity: usize) -> usize {
    crate::ffi_guard(0, || {
        // SAFETY: The output belongs to the caller and is never retained.
        desktop_snapshot(id, |snapshot| unsafe {
            write_json(snapshot, output, capacity)
        })
        .unwrap_or(0)
    })
}

/// Zero means the viewer is gone. A live viewer starts at revision one.
#[unsafe(no_mangle)]
pub extern "C" fn nexdesk_m2_info_revision(id: u64) -> u64 {
    crate::ffi_guard(0, || {
        preview::lookup(id)
            .and_then(|v| v.desktop.as_ref().map(|d| d.info_revision.read()))
            .unwrap_or(0)
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn nexdesk_m2_info_snapshot(id: u64) -> *mut JsonSnapshot {
    crate::ffi_guard(std::ptr::null_mut(), || {
        desktop_snapshot(id, |value| JsonSnapshot::new(value)).unwrap_or(std::ptr::null_mut())
    })
}

fn desktop_snapshot<T>(id: u64, read: impl FnOnce(&DesktopSnapshot<'_>) -> T) -> Option<T> {
    let viewer = preview::lookup(id)?;
    let desktop = viewer.desktop.as_ref()?;
    let metrics = desktop
        .collaboration
        .as_ref()
        .map_or_else(DesktopMetrics::default, |context| context.desktop_metrics());
    let info = desktop.info.lock().ok()?;
    let (render_backend, render_ms) = viewer.render_metrics();
    Some(read(&DesktopSnapshot {
        info: &info,
        metrics,
        native_startup_stage: info.native_startup_stage(viewer.status()),
        os: &info.desktop.os,
        app_version: &info.desktop.app_version,
        render_backend,
        render_ms,
    }))
}

struct PreparedConnection {
    options: ConnectOptions,
    transport_engine: TransportPreference,
    automatic: bool,
    controller: Option<ControllerKey>,
    code: ConnectionSecret,
    pin: Option<HostIdentity>,
    confirm_first: bool,
    prefer_hardware_decode: bool,
    start_chroma_444: bool,
}

// Includes the credential lock, OS key store and preset reads. The SQLite
// connection is opened and dropped on the blocking pool.
fn prepare_connection(
    mut options: ConnectOptions,
    stored: Result<Store, StoreError>,
) -> Result<PreparedConnection, u32> {
    let workspace = stored
        .as_ref()
        .ok()
        .and_then(|store| store.workspace_preferences().ok());
    // A long-lived window can submit a request built under an old preference.
    // Manual credentials remain usable even when the preference cannot be read.
    if !workspace.as_ref().is_some_and(|prefs| prefs.save_passwords) {
        options.remember = false;
        if options.code.is_none() {
            return Err(if workspace.is_some() {
                CREDENTIALS
            } else {
                SAVED_CREDENTIAL_UNAVAILABLE
            });
        }
    }
    // Explicit ABI overrides (including companion sessions) always stay fixed.
    // With no override use the current persisted policy, never stale UI state.
    let (transport_engine, automatic) = match (options.transport_engine, workspace.as_ref()) {
        (Some(engine), _) => (engine, false),
        (_, Some(prefs)) if prefs.transport_auto => (
            TransportPreference::default(),
            cfg!(feature = "webrtc") && TransportPreference::NATIVE_SUPPORTED,
        ),
        (_, Some(prefs)) => (prefs.transport_engine, false),
        _ => return Err(TRANSPORT_PREFERENCE_UNAVAILABLE),
    };
    match transport_engine {
        TransportPreference::WebRtc if !cfg!(feature = "webrtc") => return Err(WEBRTC_UNAVAILABLE),
        TransportPreference::NativeUdp if !TransportPreference::NATIVE_SUPPORTED => {
            return Err(NATIVE_UNAVAILABLE);
        }
        _ => {}
    }
    let controller = if let Some((_, controller)) = options.approved_host.as_ref() {
        controller.clone()
    } else if options.device_authorization {
        match controller_key() {
            Ok(key) => Some(key),
            Err(_) => return Err(DEVICE_KEY_UNAVAILABLE),
        }
    } else {
        None
    };
    let saved_identity = stored.as_ref().ok().map(|store| options.target.pin(store));
    if let Some(pin) = options.cloud_pin
        && !matches!(saved_identity,Some(Ok(local)) if local.is_none_or(|identity|identity==pin))
    {
        return Err(CREDENTIALS);
    }
    let confirm_first = options.auto_confirm_identity && matches!(saved_identity, Some(Ok(None)));
    let pin = options
        .approved_host
        .as_ref()
        .map(|(identity, _)| *identity)
        .or(options.cloud_pin)
        .or_else(|| saved_identity.and_then(Result::ok).flatten());
    let (code, pin) = if let Some(code) = options.code.take() {
        (code, pin)
    } else {
        let (pin, code) = match stored.as_ref() {
            Ok(store) => match options.target.remembered(store) {
                Ok(Some(saved)) => saved,
                Ok(None) => return Err(CREDENTIALS),
                Err(_) => return Err(SAVED_CREDENTIAL_UNAVAILABLE),
            },
            Err(_) => return Err(SAVED_CREDENTIAL_UNAVAILABLE),
        };
        (code, Some(pin))
    };
    let prefer_hardware_decode = workspace.as_ref().is_none_or(|prefs| prefs.hardware_decode);
    let start_chroma_444 = prefer_hardware_decode
        && transport_engine == TransportPreference::NativeUdp
        && cfg!(target_os = "windows")
        && workspace.as_ref().is_none_or(|prefs| {
            let remembered = prefs
                .remember_presets
                .then_some(pin)
                .flatten()
                .and_then(|identity| {
                    stored
                        .as_ref()
                        .ok()?
                        .session_preset(options.target.mode(), &identity.to_string())
                        .ok()
                        .flatten()
                })
                .and_then(|preset| preset.quality);
            remembered.map_or(
                prefs.chroma_444.unwrap_or(prefs.quality != Some(1)),
                |saved| saved.quality.wants_chroma_444(),
            )
        });
    Ok(PreparedConnection {
        options,
        transport_engine,
        automatic,
        controller,
        code,
        pin,
        confirm_first,
        prefer_hardware_decode,
        start_chroma_444,
    })
}

async fn run(viewer: &Viewer, options: ConnectOptions, commands: Commands) -> u32 {
    let mode = options.target.mode();
    let mut connected = None;
    let status = run_session(viewer, options, commands, &mut connected).await;
    // Drain the first-frame write and any last identity update after media
    // stops, preserving connected -> ended ordering even for short sessions.
    if let Some(write) = connected {
        let _ = write.await;
    }
    let outcome = match status {
        CREDENTIALS | SAVED_CREDENTIAL_UNAVAILABLE | REJECTED => "credentials",
        UNREACHABLE => "unreachable",
        DEVICE_OFFLINE => "device_offline",
        DIRECTORY_UNAVAILABLE => "directory_unavailable",
        DIRECTORY_LIMITED => "directory_limited",
        DIRECTORY_NOT_READY => "directory_not_ready",
        FORWARD_UNAVAILABLE => "forward_unavailable",
        RELAY_UNAVAILABLE => "relay_unavailable",
        PROTOCOL_UPGRADE | PAIRING_DOWNGRADE => "protocol_upgrade",
        DEVICE_KEY_UNAVAILABLE => "device_authorization_unavailable",
        HOST_CHANGED => "identity",
        BUSY => "busy",
        DECLINED => "approval_unknown",
        DESKTOP_DECLINED | FILE_DECLINED => "declined",
        DESKTOP_APPROVAL_TIMEOUT | FILE_APPROVAL_TIMEOUT => "approval_timeout",
        REVOKED => "revoked",
        STOPPED => "ended",
        _ => "transport",
    };
    let _ = tokio::task::spawn_blocking(move || {
        Store::open()?.record_session("outgoing", mode, outcome)
    })
    .await;
    status
}

#[derive(Clone, Default, PartialEq, Eq)]
struct RecentMetadata {
    mac: Option<nexdesk_core::MacAddress>,
    name: Option<String>,
    os: Option<String>,
}

impl RecentMetadata {
    // Older peers and transient states may only carry part of the identity.
    fn observe(&mut self, state: &DesktopState) -> bool {
        let name = state
            .host_name
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty());
        let os = [state.host_os.as_deref(), Some(&state.os)]
            .into_iter()
            .flatten()
            .find_map(|raw| {
                ["windows", "macos", "linux"]
                    .into_iter()
                    .find(|os| os.eq_ignore_ascii_case(raw.trim()))
            });
        let mut changed = false;
        if let Some(mac) = state
            .security
            .as_ref()
            .and_then(|s| s.mac_address.as_deref())
            .and_then(|s| s.parse().ok())
            && self.mac != Some(mac)
        {
            self.mac = Some(mac);
            changed = true;
        }
        for (field, value) in [(&mut self.name, name), (&mut self.os, os)] {
            if let Some(value) = value
                && field.as_deref() != Some(value)
            {
                *field = Some(value.to_owned());
                changed = true;
            }
        }
        changed
    }

    fn save(
        &self,
        target: &Target,
        store: &Store,
        identity: HostIdentity,
        token: u64,
    ) -> Result<(), StoreError> {
        let origin = match target {
            Target::Lan(_) => "",
            Target::Directory(origin, _) => origin.as_str(),
        };
        store.update_connection_metadata(
            origin,
            &target.history_device_id(),
            identity,
            token,
            (self.name.as_deref(), self.os.as_deref()),
            self.mac,
        )
    }
}

fn record_connected(
    info: Arc<Mutex<DesktopInfo>>,
    target: Target,
    identity: HostIdentity,
    remember: Option<ConnectionSecret>,
    token: u64,
    open_store: impl FnOnce() -> Result<Store, StoreError> + Send + 'static,
) -> tokio::task::JoinHandle<Option<(HostIdentity, u64, RecentMetadata)>> {
    tokio::task::spawn_blocking(move || {
        let mut recorded = None;
        let result = open_store().map(|store| {
            let logged = store
                .record_session("outgoing", target.mode(), "connected")
                .is_ok();
            let saved = target.connected_if_current(&store, identity, remember.as_ref(), token);
            // A temporarily unavailable OS key store need not
            // hide a successful connection from recent devices.
            let inserted =
                if remember.is_some() && matches!(&saved, Err(StoreError::Credentials(_))) {
                    matches!(
                        target.connected_if_current(&store, identity, None, token),
                        Ok(Some(_))
                    )
                } else {
                    matches!(&saved, Ok(Some(_)))
                };
            if inserted {
                let mut metadata = RecentMetadata::default();
                if let Ok(info) = info.lock() {
                    metadata.observe(&info.desktop);
                }
                recorded = Some((
                    identity,
                    token,
                    if metadata.save(&target, &store, identity, token).is_ok() {
                        metadata
                    } else {
                        RecentMetadata::default()
                    },
                ));
            }
            // Superseded callbacks did not fail to access storage.
            (saved.ok().map(Option::unwrap_or_default), logged)
        });
        let (saved, logged) = result.unwrap_or((None, false));
        if let Ok(mut info) = info.lock() {
            info.revision.changed();
            info.saved_credentials = saved;
            info.storage_failed = !logged || saved.is_none();
        }
        recorded
    })
}

// One consumer per viewer. A watch channel coalesces changes during a slow
// SQLite write, and no update can race the initial INSERT or revive a removal.
async fn persist_metadata(
    initial: tokio::task::JoinHandle<Option<(HostIdentity, u64, RecentMetadata)>>,
    target: Target,
    mut updates: watch::Receiver<RecentMetadata>,
    open_store: impl Fn() -> Result<Store, StoreError> + Send + Clone + 'static,
) {
    let Ok(Some((identity, token, mut saved))) = initial.await else {
        return;
    };
    loop {
        let latest = updates.borrow_and_update().clone();
        if latest != saved && latest != RecentMetadata::default() {
            let target = target.clone();
            let open = open_store.clone();
            if let Ok(Ok(value)) = tokio::task::spawn_blocking(move || {
                latest.save(&target, &open()?, identity, token)?;
                Ok::<_, StoreError>(latest)
            })
            .await
            {
                saved = value;
            }
        }
        if updates.changed().await.is_err() {
            break;
        }
    }
}

fn current_file_transfer_peer() -> Option<FileTransferPeer> {
    FILE_TRANSFER_PEER.lock().ok().and_then(|peer| peer.clone())
}

async fn run_session(
    viewer: &Viewer,
    options: ConnectOptions,
    mut commands: Commands,
    initial_write: &mut Option<tokio::task::JoinHandle<()>>,
) -> u32 {
    let Some(context) = &viewer.desktop else {
        return MEDIA_FAILED;
    };
    let updates = commands.metadata.subscribe();
    let _collaboration = context
        .collaboration
        .as_ref()
        .zip(commands.collaboration.take())
        .map(|(context, commands)| context.start(commands));
    let loaded = tokio::select! {
        biased;
        _ = &mut commands.cancel => return STOPPED,
        result = tokio::task::spawn_blocking(move || prepare_connection(options, Store::open())) => result,
    };
    let PreparedConnection {
        options,
        mut transport_engine,
        mut automatic,
        controller,
        mut code,
        mut pin,
        confirm_first,
        mut prefer_hardware_decode,
        start_chroma_444,
    } = match loaded {
        Ok(Ok(prepared)) => prepared,
        Ok(Err(status)) => return status,
        Err(_) => return MEDIA_FAILED,
    };
    let mut resume = None;
    let mut fallback_reason = None;
    let mut retries = ReconnectBudget::default();
    let mut resume_since = None;
    let mut control = options.control;
    let mut capabilities = options.capabilities;
    loop {
        let next_code = code.clone();
        let renewing = resume.is_some();
        let mut finish_sent = false;
        let mut verified = None;
        let diagnostics = (transport_engine == TransportPreference::NativeUdp)
            .then(|| NativeDiagnostics::with_revision(context.info_revision.0.clone()));
        if let Ok(mut info) = context.info.lock() {
            info.begin_attempt(diagnostics.clone());
        }
        let trusted = &mut commands.trusted;
        let connection = async {
            // A viewer can outlive revocation or a directory change. Snapshot
            // the current card for each request without holding a lock over I/O.
            let file_transfer_peer = current_file_transfer_peer();
            let request = DesktopRequest {
                file_parent: options.file_parent,
                input: control,
                resume: resume
                    .as_ref()
                    .map(|token: &zeroize::Zeroizing<String>| token.as_str()),
                capabilities,
                controller: controller.as_ref(),
                force_relay: options.force_relay,
                system_cursor: options.renders_system_cursor,
                transport_engine,
                prefer_hardware_decode,
                start_chroma_444,
                native_diagnostics: diagnostics.as_ref(),
                file_transfer_peer: file_transfer_peer.as_ref(),
                delivery: &options.delivery,
                video_enabled: options.video_enabled,
            };
            let verified = &mut verified;
            let confirm = move |identity: HostIdentity| async move {
                if let Ok(mut info) = context.info.lock() {
                    info.identity = Some(identity.to_string());
                    info.revision.changed();
                }
                if pin.is_some() || confirm_first {
                    *verified = Some(identity);
                    return true;
                }
                viewer.set_status(VERIFY_IDENTITY);
                let accepted = tokio::time::timeout(
                    // Leave time for the proof and network exchange after TOFU.
                    nexdesk_core::PAIRING_WINDOW - Duration::from_secs(10),
                    trusted.wait_for(|trusted| *trusted),
                )
                .await
                .is_ok_and(|result| result.is_ok());
                if accepted {
                    *verified = Some(identity);
                }
                accepted
            };
            let waiting = || {
                // LAN and directory both notify immediately before Finish,
                // the first request that could consume the resume token.
                finish_sent = true;
                if !renewing {
                    viewer.set_status(WAITING_CONSENT);
                }
            };
            match &options.target {
                Target::Lan(address) => {
                    let trust = preview::lan_trust(*address, pin).await?;
                    let session =
                        connect_desktop(*address, next_code, trust, request, confirm, waiting)
                            .await?;
                    preview::record_pairing(
                        *address,
                        trust,
                        session.pairing_version,
                        options.credential_token,
                    )
                    .await?;
                    Ok(session)
                }
                Target::Directory(origin, device) => {
                    let proxy = tokio::task::spawn_blocking(|| Store::open()?.directory_proxy())
                        .await
                        .map_err(|_| SessionError::DirectoryUnavailable)?
                        .map_err(|_| SessionError::DirectoryUnavailable)?;
                    let directory = DirectoryClient::with_proxy(origin.clone(), proxy.as_ref())
                        .map_err(|_| SessionError::DirectoryUnavailable)?;
                    connect_via_directory_with_fallback(
                        (directory, device.clone()),
                        next_code,
                        pin,
                        request,
                        confirm,
                        waiting,
                        || {
                            if !automatic {
                                return false;
                            }
                            // No offer has been sent yet. Reuse the authenticated
                            // route instead of spending another route quota.
                            automatic = false;
                            transport_engine = TransportPreference::WebRtc;
                            fallback_reason = Some(NativeFallbackReason::UnsupportedTurnTransport);
                            if let Ok(mut info) = context.info.lock() {
                                info.begin_attempt(None);
                            }
                            true
                        },
                    )
                    .await
                }
            }
        };
        let connected = tokio::select! {
            biased;
            _ = &mut commands.cancel => return STOPPED,
            result = connection => result,
        };
        if let Err(SessionError::Native(reason)) = &connected
            && let Ok(mut info) = context.info.lock()
        {
            info.native_failure(*reason);
        }
        // The native offer is dropped here before rebuilding a WebRTC one.
        // After Finish, pin the verified identity on a fresh route. Preserve the
        // relay requirement, authorization scope and cancellation.
        if automatic
            && let Err(error) = &connected
            && let Some(identity) = verified
            && may_switch_to_webrtc(
                error,
                finish_sent,
                matches!(options.target, Target::Directory(..)),
                || recently_used_webrtc(identity),
            )
        {
            automatic = false;
            if let SessionError::Native(reason) = error {
                fallback_reason = Some(*reason);
            }
            pin = Some(identity);
            transport_engine = TransportPreference::WebRtc;
            viewer.set_status(preview::CONNECTING);
            continue;
        }
        let retry_failure = match connected {
            Ok(mut session) => {
                // Resumes and control upgrades stay on the negotiated engine.
                automatic = false;
                let Ok(matched) = code.matched(session.credential) else {
                    return CREDENTIALS;
                };
                code = matched;
                let identity = session.connection.identity;
                let engine = session.connection.view.engine();
                if engine == TransportEngine::WebRtc {
                    remember_webrtc(identity);
                }
                if session.capabilities.is_none() {
                    capabilities = None;
                }
                pin = Some(identity);
                resume = Some(session.resume.clone());
                if let Ok(mut info) = context.info.lock() {
                    info.desktop = DesktopState::default();
                    info.transport_engine = Some(engine);
                    info.native_fallback_reason = session
                        .connection
                        .native_fallback_reason
                        .or(fallback_reason);
                    info.revision.changed();
                }
                context.cursor.update(None);
                while commands.actions.try_recv().is_ok() {}
                if options.video_enabled
                    && let Ok(mut companion) = context.file_companion.lock()
                {
                    // Only negotiated desktop sessions can spawn file siblings.
                    // Keep secrets and the verified peer identity inside native code.
                    *companion = session.capabilities.map(|desktop_grant| FileCompanion {
                        target: options.target.clone(),
                        identity,
                        code: code.clone(),
                        controller: controller.clone(),
                        file_parent: session.manager.map(|(parent, _)| parent),
                        // A hint for opening a separate authenticated manager.
                        // Never install these file bits on the desktop link.
                        desktop_grant: session.manager.map_or(desktop_grant, |(_, caps)| caps),
                        force_relay: options.force_relay,
                        transport: transport_engine,
                    });
                }
                let native = diagnostics.as_ref();
                let outcome = drive(
                    viewer,
                    context,
                    &mut session,
                    &mut commands,
                    native,
                    prefer_hardware_decode,
                    |now| {
                        retries.frame(now);
                        if initial_write.is_some() {
                            return;
                        }
                        let initial = record_connected(
                            context.info.clone(),
                            options.target.clone(),
                            identity,
                            options.remember.then(|| code.clone()),
                            options.credential_token,
                            Store::open,
                        );
                        *initial_write = Some(tokio::spawn(persist_metadata(
                            initial,
                            options.target.clone(),
                            updates.clone(),
                            Store::open,
                        )));
                    },
                )
                .await;
                if let Ok(mut companion) = context.file_companion.lock() {
                    *companion = None;
                }
                if let Outcome::Lost(reason) = &outcome
                    && let Some(native) = native
                {
                    native.fail_if_empty("controller_link_lost", format!("{reason:?}"));
                }
                session.connection.view.close_native().await;
                context.cursor.update(None);
                if let Ok(mut info) = context.info.lock() {
                    info.desktop = DesktopState::default();
                    info.media_interrupted = false;
                    info.revision.changed();
                }
                viewer.clear();
                match outcome {
                    Outcome::Done(status) => return status,
                    Outcome::Upgrade => {
                        resume = None;
                        resume_since = None;
                        control = true;
                        retries = ReconnectBudget::default();
                    }
                    Outcome::Lost(reason) => {
                        resume_since = Some(Instant::now());
                        if matches!(reason, RecoveryStage::SoftwareDecoderRetry) {
                            prefer_hardware_decode = false;
                        }
                        if let Some(feature) = &context.collaboration {
                            feature.record_recovery(reason);
                        }
                    }
                }
                if native.is_some() {
                    NATIVE_LINK_LOST
                } else {
                    UNREACHABLE
                }
            }
            Err(error) if renewing && retryable_resume_error(&error, finish_sent) => status(error),
            Err(error) => return status(error),
        };
        let Some(delay) = retries.next_delay() else {
            return retry_failure;
        };
        if resume_since.is_some_and(|start| start.elapsed() + delay >= RESUME_TIME) {
            return retry_failure;
        }
        if let Some(feature) = &context.collaboration {
            feature.record_recovery(RecoveryStage::Reconnecting);
        }
        viewer.set_status(RECONNECTING);
        tokio::select! { _ = &mut commands.cancel => return STOPPED, _ = tokio::time::sleep(delay) => {} }
    }
}

enum Outcome {
    Done(u32),
    Upgrade,
    Lost(RecoveryStage),
}

enum InteractiveUpdate {
    Input(Option<QueuedAction>),
    Frame(Result<Option<nexdesk_media::PixelFrame>, nexdesk_media::MediaError>),
}

fn resume_media(
    link: PeerConnectionState,
    ready: bool,
    stalled: &mut bool,
    info: &Mutex<DesktopInfo>,
) -> Option<RecoveryStage> {
    if !ready || link != PeerConnectionState::Connected || !std::mem::take(stalled) {
        return None;
    }
    if let Ok(mut info) = info.lock()
        && info.media_interrupted
    {
        info.media_interrupted = false;
        info.revision.changed();
    }
    Some(RecoveryStage::MediaResumed)
}

fn can_request_control(video_enabled: bool, grant: Grant, state: &DesktopState) -> bool {
    video_enabled
        && grant == Grant::View
        && state.generation != 0
        && !matches!(
            state.notice.as_str(),
            "input_disabled" | "input_requires_screen" | "input_unavailable" | "input_view_only"
        )
}

async fn drive(
    viewer: &Viewer,
    context: &DesktopContext,
    session: &mut ConnectedDesktop,
    commands: &mut Commands,
    diagnostics: Option<&NativeDiagnostics>,
    prefer_hardware_decode: bool,
    mut on_frame: impl FnMut(Instant),
) -> Outcome {
    let view = &mut session.connection.view;
    let video_enabled = session.connection.video_enabled;
    let retry_software = video_enabled
        && prefer_hardware_decode
        && view.engine() == TransportEngine::WebRtc
        && !cfg!(target_os = "windows");
    let mut decode_stalled = false;
    let Some(mut pipes) = view.take_pipes() else {
        return Outcome::Done(MEDIA_FAILED);
    };
    if !video_enabled {
        let Some(files) = pipes.files.as_ref() else {
            return Outcome::Done(MEDIA_FAILED);
        };
        let opened = async {
            let (control, files) = tokio::join!(pipes.control.wait_open(), files.wait_open());
            control && files
        };
        let ready = tokio::select! {
            biased;
            _ = &mut commands.cancel => {
                let _ = pipes.control.send(&ControlMessage::Action(Action::simple(ActionKind::Close)).pack());
                return Outcome::Done(STOPPED);
            }
            ready = tokio::time::timeout(Duration::from_secs(8), opened) => ready.unwrap_or(false),
        };
        if !ready {
            return Outcome::Lost(RecoveryStage::ChannelClosed);
        }
    }
    let pointer = pipes.pointer.take();
    let mut input = nexdesk_session::pointer::PointerSender::default();
    let feature = context.collaboration.as_ref();
    let (mut channel, mut attachment) = match feature {
        Some(context) => context.attach(
            pipes,
            session.capabilities,
            session.connection.identity,
            FileFeatures {
                file_changes: session.file_changes,
                manager: session.manager.is_some(),
                stat_and_suspend: session.file_ops_v2,
                cancel_reports_commit: session.cancel_reports_commit,
                mode: if session.file_block_size == nexdesk_files::NATIVE_BLOCK {
                    nexdesk_files::TransferMode::NativeV3
                } else {
                    nexdesk_files::TransferMode::Legacy
                },
            },
        ),
        None => (pipes.control, None),
    };
    let sound = feature
        .filter(|_| {
            session
                .capabilities
                .is_some_and(|grant| grant.includes(Capabilities::AUDIO))
        })
        .and_then(|context| view.listen_sound(context.volume.clone()));
    let mut timer = tokio::time::interval(Duration::from_millis(750));
    timer.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
    let mut video = VideoLiveness::new(Instant::now());
    let mut sender_probes = tokio::task::JoinSet::new();
    let mut ice_interrupted = None;
    let mut stalled = false;
    let mut stats_tick = tokio::time::interval(Duration::from_secs(2));
    stats_tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
    let mut stats_jobs = tokio::task::JoinSet::new();
    let record = |stage| {
        if let Some(feature) = feature {
            feature.record_recovery(stage);
        }
    };
    let mut rendered = false;
    let mut video_visible = video_enabled && *commands.video_visible.borrow_and_update();
    if !video_enabled {
        on_frame(Instant::now());
        viewer.set_status(preview::STREAMING);
    }
    let mut state = DesktopState::default();
    let mut release_pending = false;
    loop {
        tokio::select! {
            biased;
            _ = &mut commands.cancel => {
                if channel.send(&ControlMessage::Action(Action::simple(ActionKind::Close)).pack()) {
                    tokio::time::sleep(Duration::from_millis(80)).await;
                }
                return Outcome::Done(STOPPED);
            }
            _ = commands.release.changed() => {
                release_pending = !input.send(Action::simple(ActionKind::Release), &channel, pointer.as_ref());
            }
            _ = commands.video_visible.changed() => {
                video_visible = video_enabled && *commands.video_visible.borrow_and_update();
                video = VideoLiveness::new(Instant::now());
                sender_probes = tokio::task::JoinSet::new();
                stats_jobs = tokio::task::JoinSet::new();
                stats_tick.reset_immediately();
                if let Some(attachment) = &mut attachment {
                    attachment.reset_rates();
                }
                if rendered && channel.is_open() {
                    let _ = channel.send(&ControlMessage::Action(Action::heartbeat(video_visible)).pack());
                }
            }
            message = channel.recv() => {
                let Some(message) = message else {
                    return Outcome::Lost(RecoveryStage::ChannelClosed);
                };
                match ControlMessage::unpack(&message) {
                    Some(ControlMessage::State(mut next)) => {
                        context.cursor.update(next.cursor_kind);
                        next.can_input &= session.grant == Grant::Control;
                        if (!video_enabled || session.grant != Grant::Control) && let Some(s) = next.security.as_mut() {
                            s.wol_relay = None;
                        }
                        if state.can_input && !next.can_input {
                            context.release_input();
                        }
                        if let Some(attachment) = &attachment {
                            attachment.allow_control_request(rendered && !stalled
                                && can_request_control(video_enabled, session.grant, &next));
                        }
                        if let Some(feature) = feature {
                            feature.note_session_security(next.security.as_deref().cloned());
                        }
                        commands.metadata.send_if_modified(|metadata| metadata.observe(&next));
                        if let Ok(mut info) = context.info.lock() && info.desktop != next {
                            info.timings.observe(&next, Instant::now());
                            info.desktop = next.clone();
                            info.revision.changed();
                        }
                        state = next;
                    }
                    Some(ControlMessage::End(reason)) => {
                        let reason = EndReason::try_from(reason);
                        if let (Ok(reason), Some(native)) = (&reason, diagnostics) {
                            let detail = format!("{reason:?}");
                            if *reason == EndReason::Closed {
                                native.note("remote_end", detail);
                            } else {
                                native.fail_if_empty("remote_end", detail);
                            }
                        }
                        return Outcome::Done(match reason {
                            Ok(EndReason::Revoked) => REVOKED,
                            Ok(EndReason::CaptureUnavailable) => CAPTURE_FAILED,
                            Ok(EndReason::Closed) => STOPPED,
                            _ => MEDIA_FAILED,
                        });
                    }
                    _ => return Outcome::Done(MEDIA_FAILED),
                }
            }
            _ = timer.tick() => {
                let link = view.connection_state();
                if matches!(link, PeerConnectionState::Failed | PeerConnectionState::Closed) {
                    return Outcome::Lost(RecoveryStage::PeerFailed);
                }
                let disconnected = link == PeerConnectionState::Disconnected;
                if disconnected {
                    ice_interrupted.get_or_insert_with(Instant::now);
                } else {
                    ice_interrupted = None;
                    if let Some(stage) = resume_media(link, !video_enabled, &mut stalled, &context.info) {
                        record(stage);
                    }
                    if !video_enabled && link == PeerConnectionState::Connected {
                        on_frame(Instant::now());
                    }
                }
                let expects_frame = video_enabled && (video_visible || !rendered);
                let now = Instant::now();
                if video_visible && rendered && !disconnected && sender_probes.is_empty()
                    && video.probe_due(now) && let Some(feature) = feature && let Some(link) = feature.link() {
                    video.last_probe = Some(now);
                    let id = feature.next();
                    sender_probes.spawn(async move { (now, link.sender_frames(id).await) });
                }
                let picture_timeout = expects_frame && video.evidence.elapsed() >= RECOVERY_GRACE;
                if picture_timeout && !rendered && retry_software && decode_stalled
                    && link == PeerConnectionState::Connected && channel.is_open() {
                    // ICE and the control pipe still work and complete video
                    // pictures arrived. Resume on WebRTC with CPU codecs only.
                    return Outcome::Lost(RecoveryStage::SoftwareDecoderRetry);
                }
                if ice_interrupted.is_some_and(|since| since.elapsed() >= RECOVERY_GRACE)
                    || picture_timeout {
                    return Outcome::Lost(RecoveryStage::Timeout);
                }
                if !stalled && (disconnected || (expects_frame && video.evidence.elapsed() >= INPUT_SILENCE)) {
                    stalled = true;
                    if let Ok(mut info) = context.info.lock() { info.media_interrupted = true; info.revision.changed(); }
                    record(if disconnected { RecoveryStage::IceInterrupted } else { RecoveryStage::MediaStalled });
                    context.release_input();
                }
                if let Some(attachment) = &attachment {
                    attachment.allow_control_request(rendered && !stalled && channel.is_open()
                        && can_request_control(video_enabled, session.grant, &state));
                    if attachment.take_control_request() {
                        let _ = channel.send(&ControlMessage::Action(Action::simple(ActionKind::Close)).pack());
                        tokio::time::sleep(Duration::from_millis(120)).await;
                        return Outcome::Upgrade;
                    }
                }
                if channel.is_open() {
                    if release_pending {
                        release_pending = !input.send(Action::simple(ActionKind::Release), &channel, pointer.as_ref());
                    }
                    let heartbeat = Action::heartbeat(expects_frame);
                    // Retry on the next tick when SCTP is busy. The peer and frame
                    // watchdogs still detect actual transport loss.
                    let _ = channel.send(&ControlMessage::Action(heartbeat).pack());
                }
            }
            Some(Ok((sampled, Some(frames)))) = sender_probes.join_next(), if !sender_probes.is_empty() => {
                if video.observe_sender(sampled, frames) && stalled && view.connection_state() == PeerConnectionState::Connected {
                    stalled = false;
                    if let Ok(mut info) = context.info.lock() && info.media_interrupted { info.media_interrupted = false; info.revision.changed(); }
                    record(RecoveryStage::SourceIdle);
                }
            }
            _ = stats_tick.tick(), if (video_visible || !video_enabled) && stats_jobs.is_empty()
                && (attachment.is_some() || (retry_software && !rendered)) => {
                let sample = view.stats();
                stats_jobs.spawn(async move {
                    tokio::time::timeout(Duration::from_millis(180), sample).await.ok().and_then(Result::ok)
                });
            }
            Some(Ok(sample)) = stats_jobs.join_next(), if !stats_jobs.is_empty() => {
                if retry_software && !rendered && let Some(stats) = &sample {
                    decode_stalled = webrtc_decode_stalled(stats);
                }
                if let Some(attachment) = &mut attachment {
                    let status = sound.as_ref().map(nexdesk_media::ReceivedSound::status).unwrap_or_default();
                    let mut sample = sample;
                    if let (Some(stats), (_, Some(ms))) = (&mut sample, viewer.render_metrics()) {
                        stats.render_ms = Some(ms);
                    }
                    attachment.update_sample(Instant::now(), sample, status);
                }
            }
            update = async {
                // Poll input and video fairly after servicing high-priority lifecycle events.
                tokio::select! {
                    queued = commands.actions.recv() => InteractiveUpdate::Input(queued),
                    frame = view.next_frame(), if video_enabled && (video_visible || !rendered) => InteractiveUpdate::Frame(frame),
                }
            } => match update {
                InteractiveUpdate::Frame(Ok(Some(frame))) => {
                    let now = Instant::now();
                    video = VideoLiveness::new(now);
                    if !viewer.publish(frame) { return Outcome::Done(MEDIA_FAILED); }
                    if !rendered {
                        rendered = true;
                        if let Ok(mut info) = context.info.lock() {
                            info.timings.first_frame(now);
                        }
                        record(RecoveryStage::FirstFrame);
                    }
                    if let Some(stage) = resume_media(view.connection_state(), true, &mut stalled, &context.info) {
                        record(stage);
                    }
                    on_frame(now);
                }
                InteractiveUpdate::Frame(Ok(None)) => return Outcome::Lost(RecoveryStage::TrackEnded),
                InteractiveUpdate::Frame(Err(_)) => return Outcome::Done(MEDIA_FAILED),
                InteractiveUpdate::Input(None) => return Outcome::Done(STOPPED),
                InteractiveUpdate::Input(Some(queued)) => {
                    let action = queued.after_release(&mut commands.release, || {
                        release_pending = !input.send(Action::simple(ActionKind::Release), &channel, pointer.as_ref());
                    });
                    if video_visible && !stalled && video.evidence.elapsed() < INPUT_SILENCE
                        && let Some(action) = action && action.generation == state.generation
                        && (action.kind() == ActionKind::Select || (state.can_input && !release_pending))
                    {
                        let select = (action.kind() == ActionKind::Select)
                            .then(|| (Instant::now(), action.display.clone(), action.generation));
                        if !input.send(action, &channel, pointer.as_ref()) {
                            release_pending = true;
                        } else if let Some(selection) = select && let Ok(mut info) = context.info.lock() {
                            info.timings.selection = Some(selection);
                            info.timings.source_switch_ms = None;
                        }
                    }
                }
            }
        }
    }
}

fn status(error: SessionError) -> u32 {
    match error {
        SessionError::Pairing(PairingError::IdentityChanged) => HOST_CHANGED,
        SessionError::Rejected | SessionError::Pairing(_) => REJECTED,
        SessionError::Declined => DECLINED,
        SessionError::UserDeclined => DESKTOP_DECLINED,
        SessionError::ApprovalTimeout => DESKTOP_APPROVAL_TIMEOUT,
        SessionError::Files(issue) => match issue {
            FileSessionIssue::ShareUnavailable => FILE_SHARE_UNAVAILABLE,
            FileSessionIssue::ReceiveUnavailable => FILE_RECEIVE_UNAVAILABLE,
            FileSessionIssue::Disabled => FILE_ACCESS_DISABLED,
            FileSessionIssue::TrustedOnly => FILE_TRUST_REQUIRED,
            FileSessionIssue::Declined => FILE_DECLINED,
            FileSessionIssue::ApprovalTimeout => FILE_APPROVAL_TIMEOUT,
            FileSessionIssue::Unspecified => DECLINED,
        },
        SessionError::FileDropUnconfirmed => FILE_DROP_UNCONFIRMED,
        SessionError::Unconfirmed => STOPPED,
        SessionError::ResumeExpired => REVOKED,
        SessionError::Unreachable => UNREACHABLE,
        SessionError::DeviceOffline => DEVICE_OFFLINE,
        SessionError::DirectoryUnavailable => DIRECTORY_UNAVAILABLE,
        SessionError::DirectoryLimited => DIRECTORY_LIMITED,
        SessionError::DirectoryNotReady => DIRECTORY_NOT_READY,
        SessionError::ForwardUnavailable => FORWARD_UNAVAILABLE,
        SessionError::RelayUnavailable => RELAY_UNAVAILABLE,
        SessionError::ProtocolUpgrade => PROTOCOL_UPGRADE,
        SessionError::PairingDowngrade => PAIRING_DOWNGRADE,
        SessionError::PairingStorage => SAVED_CREDENTIAL_UNAVAILABLE,
        SessionError::TransportMismatch => TRANSPORT_MISMATCH,
        SessionError::WebRtcUnavailable => WEBRTC_UNAVAILABLE,
        SessionError::NativeUnavailable => NATIVE_UNAVAILABLE,
        SessionError::Native(reason) => match reason {
            NativeFallbackReason::RemoteUnsupported => NATIVE_REMOTE_UNSUPPORTED,
            NativeFallbackReason::RemoteVideo(issue) => match issue {
                NativeVideoIssue::NoDisplay => NATIVE_REMOTE_NO_DISPLAY,
                NativeVideoIssue::ScreenRecordingDenied => NATIVE_REMOTE_SCREEN_RECORDING_DENIED,
                NativeVideoIssue::SystemPicker => NATIVE_REMOTE_SYSTEM_PICKER,
                NativeVideoIssue::MacosVersion => NATIVE_REMOTE_MACOS_VERSION,
                NativeVideoIssue::SoftwareEncoding => NATIVE_REMOTE_SOFTWARE_ENCODING,
                NativeVideoIssue::Vp8 => NATIVE_REMOTE_VP8,
                NativeVideoIssue::Unknown => NATIVE_REMOTE_UNSUPPORTED,
            },
            NativeFallbackReason::NegotiationFailed => NATIVE_NEGOTIATION_FAILED,
            NativeFallbackReason::UnsupportedTurnTransport => UNSUPPORTED_TURN_TRANSPORT,
            NativeFallbackReason::LocalGatherFailed => NATIVE_LOCAL_GATHER_FAILED,
            NativeFallbackReason::LocalGatherTimeout => NATIVE_LOCAL_GATHER_TIMEOUT,
            NativeFallbackReason::RemoteGatherFailed => NATIVE_REMOTE_GATHER_FAILED,
            NativeFallbackReason::NoRemoteCandidates => NATIVE_NO_REMOTE_CANDIDATES,
            NativeFallbackReason::NoCommonCodec => NATIVE_NO_COMMON_CODEC,
            NativeFallbackReason::IceTimeout => NATIVE_ICE_TIMEOUT,
            NativeFallbackReason::IceFailed => NATIVE_ICE_FAILED,
            NativeFallbackReason::FirstFrameTimeout => NATIVE_FIRST_FRAME_TIMEOUT,
            NativeFallbackReason::NativeStartupFailed => NATIVE_STARTUP_FAILED,
            NativeFallbackReason::NativeLinkLost => NATIVE_LINK_LOST,
        },
        SessionError::Busy => BUSY,
        SessionError::Unsupported => UNSUPPORTED,
        SessionError::Media(nexdesk_media::MediaError::CaptureUnavailable) => CAPTURE_FAILED,
        SessionError::Media(nexdesk_media::MediaError::IceTimeout) => UNREACHABLE,
        _ => MEDIA_FAILED,
    }
}

#[derive(Deserialize)]
#[serde(tag = "operation", rename_all = "snake_case", deny_unknown_fields)]
enum LocalOperation {
    BuildInfo,
    ServiceStatus,
    DirectoryHealth {
        origin: String,
    },
    DirectoryPresence {
        origin: String,
        device: String,
    },
    DiscoverLan,
    WakeLan {
        mac: String,
        broadcast: Option<std::net::Ipv4Addr>,
        relay_viewer: Option<u64>,
    },
    SetDeviceMac {
        origin: Option<String>,
        target: String,
        mac: Option<String>,
    },
    Recent,
    DirectoryRecent,
    RecentGroup {
        origin: Option<String>,
        target: String,
        name: String,
    },
    DirectoryRename {
        origin: String,
        device: String,
        label: String,
    },
    DirectoryForget {
        origin: String,
        device: String,
        remove_recent: bool,
    },
    Rename {
        endpoint: String,
        label: String,
    },
    Forget {
        endpoint: String,
        remove_recent: bool,
    },
    HostPreferences,
    SaveHostPreferences {
        settings: HostPreferences,
    },
    DesktopPreferences,
    ClaimMacPermissionSetup,
    AccessReviewPending,
    AcknowledgeAccessReview,
    SaveDesktopPreferences {
        settings: DesktopPreferences,
    },
    WorkspacePreferences,
    SetPreventSleep {
        enabled: bool,
    },
    SetFileTransferPeer {
        label: String,
        code: String,
    },
    SaveWorkspacePreferences {
        settings: Box<WorkspacePreferences>,
        #[serde(default)]
        proxy_password: Option<String>,
    },
    SetWorkspaceProxyPassword {
        proxy: WorkspaceProxy,
        password: String,
    },
    SessionPreset {
        mode: String,
        identity: String,
    },
    SaveSessionPreset {
        mode: String,
        identity: String,
        preset: SessionPreset,
    },
    ClearSessionPresets,
    TrustedDevices,
    RevokeTrustedDevice {
        scope: String,
        identity: String,
    },
    SessionHistory,
    ClearSessionHistory,
    AppendTransferHistory {
        entry: TransferHistoryRecord,
    },
    ListTransferHistory {
        before_id: Option<i64>,
        limit: Option<u16>,
    },
    TransferHistoryCount,
    TransferHistoryFailures,
    ClearTransferHistory,
}

/// # Safety
/// `request` and `output` are valid, nonoverlapping readable and writable buffers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn nexdesk_m2_local(
    request: *const u8,
    length: usize,
    output: *mut u8,
    capacity: usize,
) -> usize {
    crate::ffi_guard(0, || {
        // SAFETY: The caller supplies a stable readable input for this call.
        let Some(result) = (unsafe { parse_local(request, length) }) else {
            return 0;
        };
        // SAFETY: `output` remains caller-owned and cannot alias `request`.
        unsafe { write_json(&result, output, capacity) }
    })
}

/// # Safety
/// A non-null request must provide the stated readable length for this call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn nexdesk_m2_local_snapshot(
    request: *const u8,
    length: usize,
) -> *mut JsonSnapshot {
    crate::ffi_guard(std::ptr::null_mut(), || {
        // SAFETY: The input remains caller-owned and is parsed during this call.
        let result = unsafe { parse_local(request, length) }
            .unwrap_or_else(|| json!({"error":"invalid_request"}));
        JsonSnapshot::new(&result)
    })
}

unsafe fn parse_local(request: *const u8, length: usize) -> Option<Value> {
    if request.is_null() || !(1..=12 * 1024).contains(&length) {
        return None;
    }
    // SAFETY: The caller supplies a bounded readable buffer.
    let bytes = unsafe { std::slice::from_raw_parts(request, length) };
    if let Ok(operation) = serde_json::from_slice::<LocalOperation>(bytes) {
        return Some(match local_operation(operation) {
            Ok(value) => json!({"ok":value}),
            Err(error) => json!({"error":store_error_code(&error)}),
        });
    }
    serde_json::from_slice(bytes)
        .ok()
        .map(crate::account::execute)
}

fn store_error_code(error: &StoreError) -> &'static str {
    match error {
        StoreError::DataDirectory => "data_directory_unavailable",
        StoreError::Database(_) => "database_unavailable",
        StoreError::Credentials(_) => "credentials_unavailable",
        StoreError::CredentialLock(_) => "credential_lock_unavailable",
        StoreError::Invalid => "invalid_settings",
        StoreError::Pairing(_) => "invalid_pairing",
        StoreError::Controller(_) => "invalid_controller",
    }
}

fn workspace_snapshot(settings: WorkspacePreferences) -> Value {
    let mut value = json!(settings);
    value["supports_webrtc"] = json!(cfg!(feature = "webrtc"));
    value
}

fn recent_target(origin: Option<&str>, target: &str) -> Result<(String, String), StoreError> {
    let Some(origin) = origin.filter(|value| !value.is_empty()) else {
        let endpoint = target
            .trim()
            .parse::<SocketAddr>()
            .map_err(|_| StoreError::Invalid)?;
        return Ok((String::new(), endpoint.to_string()));
    };
    let origin = origin
        .parse::<ServerOrigin>()
        .map_err(|_| StoreError::Invalid)?;
    let device = target
        .parse::<DeviceId>()
        .map_err(|_| StoreError::Invalid)?;
    Ok((origin.as_str().to_owned(), device.to_string()))
}

fn local_operation(operation: LocalOperation) -> Result<Value, StoreError> {
    // Read-only system diagnostics must not open a user profile or vault.
    if matches!(operation, LocalOperation::TransferHistoryFailures) {
        return Ok(crate::file_transfer::history_status());
    }
    if matches!(operation, LocalOperation::ServiceStatus) {
        return Ok(json!(nexdesk_service::status().as_str()));
    }
    if matches!(operation, LocalOperation::BuildInfo) {
        return Ok(json!({
            "version": option_env!("NEXDESK_VERSION").unwrap_or(env!("CARGO_PKG_VERSION")),
            "build": option_env!("GITHUB_RUN_NUMBER").and_then(|number| number.parse::<u64>().ok()),
            "architecture": std::env::consts::ARCH,
        }));
    }
    if let LocalOperation::SetFileTransferPeer { label, code } = &operation {
        let mut peer = FILE_TRANSFER_PEER.lock().map_err(|_| StoreError::Invalid)?;
        *peer = Some(FileTransferPeer::new(label, code));
        return Ok(Value::Null);
    }
    if let LocalOperation::SetPreventSleep { enabled } = operation {
        return Ok(json!(nexdesk_platform::set_prevent_sleep(enabled)));
    }
    if let LocalOperation::WakeLan {
        mac,
        broadcast,
        relay_viewer,
    } = operation
    {
        let mac = mac.parse().map_err(|_| StoreError::Invalid)?;
        if let Some(viewer) = relay_viewer {
            if broadcast.is_some() {
                return Err(StoreError::Invalid);
            }
            let Some(context) = viewer_context(viewer) else {
                return Ok(json!({"error":"disconnected"}));
            };
            return Ok(crate::runtime()?.block_on(context.wake_lan(mac)));
        }
        return Ok(match nexdesk_platform::send_wol(mac, broadcast) {
            Ok(()) => json!({"ok":"ok"}),
            Err(_) => json!({"error":"unavailable"}),
        });
    }
    if matches!(operation, LocalOperation::DiscoverLan) {
        use nexdesk_session::discovery::{ScanResult, discover};
        if Store::shared()?
            .desktop_preferences()?
            .lan_discovery_disabled
        {
            return Ok(json!(ScanResult::Disabled));
        }
        let runtime = crate::runtime()?;
        return Ok(json!(runtime.block_on(discover())));
    }
    if let LocalOperation::DirectoryHealth { origin } = operation {
        let origin = origin.parse().map_err(|_| StoreError::Invalid)?;
        let Ok(proxy) = Store::shared()?.directory_proxy() else {
            return Ok(json!("proxy"));
        };
        let Ok(client) = DirectoryClient::with_proxy(origin, proxy.as_ref()) else {
            return Ok(json!("proxy"));
        };
        let runtime = crate::runtime()?;
        return Ok(json!(runtime.block_on(client.health())));
    }
    if let LocalOperation::DirectoryPresence { origin, device } = operation {
        let origin = origin.parse().map_err(|_| StoreError::Invalid)?;
        let device = device.parse().map_err(|_| StoreError::Invalid)?;
        let Ok(proxy) = Store::shared()?.directory_proxy() else {
            return Ok(json!({"online":null}));
        };
        let runtime = crate::runtime()?;
        return match runtime.block_on(async {
            DirectoryClient::with_proxy(origin, proxy.as_ref())?
                .presence(&device)
                .await
        }) {
            Ok(presence) => Ok(json!(presence)),
            Err(nexdesk_directory::DirectoryError::RateLimited) => {
                Ok(json!({"online":null,"issue":"rate_limited"}))
            }
            Err(_) => Ok(json!({"online":null})),
        };
    }
    let store = Store::shared()?;
    let address = |endpoint: String| {
        endpoint
            .parse::<SocketAddr>()
            .map_err(|_| StoreError::Invalid)
    };
    match operation {
        LocalOperation::BuildInfo
        | LocalOperation::TransferHistoryFailures
        | LocalOperation::ServiceStatus
        | LocalOperation::DirectoryPresence { .. }
        | LocalOperation::DirectoryHealth { .. }
        | LocalOperation::SetPreventSleep { .. }
        | LocalOperation::SetFileTransferPeer { .. }
        | LocalOperation::WakeLan { .. }
        | LocalOperation::DiscoverLan => {
            unreachable!("handled before database access")
        }
        LocalOperation::SetDeviceMac {
            origin,
            target,
            mac,
        } => {
            let mac = mac
                .map(|s| s.parse())
                .transpose()
                .map_err(|_| StoreError::Invalid)?;
            let (origin, target) = recent_target(origin.as_deref(), &target)?;
            store.set_device_mac(&origin, &target, mac)?;
            Ok(Value::Null)
        }
        LocalOperation::Recent => Ok(json!(store.recent()?)),
        LocalOperation::DirectoryRecent => Ok(json!(store.directory_recent()?)),
        LocalOperation::RecentGroup {
            origin,
            target,
            name,
        } => {
            let (origin, target) = recent_target(origin.as_deref(), &target)?;
            store.set_recent_group(&origin, &target, &name)?;
            Ok(Value::Null)
        }
        LocalOperation::DirectoryRename {
            origin,
            device,
            label,
        } => {
            store.directory_rename(
                &origin.parse().map_err(|_| StoreError::Invalid)?,
                &device.parse().map_err(|_| StoreError::Invalid)?,
                &label,
            )?;
            Ok(Value::Null)
        }
        LocalOperation::DirectoryForget {
            origin,
            device,
            remove_recent,
        } => {
            store.directory_forget(
                &origin.parse().map_err(|_| StoreError::Invalid)?,
                &device.parse().map_err(|_| StoreError::Invalid)?,
                remove_recent,
            )?;
            Ok(Value::Null)
        }
        LocalOperation::Rename { endpoint, label } => {
            store.rename(address(endpoint)?, &label)?;
            Ok(Value::Null)
        }
        LocalOperation::Forget {
            endpoint,
            remove_recent,
        } => {
            store.forget(address(endpoint)?, remove_recent)?;
            Ok(Value::Null)
        }
        LocalOperation::HostPreferences => Ok(json!(store.host_preferences()?)),
        LocalOperation::ClaimMacPermissionSetup => Ok(json!(store.claim_mac_permission_setup()?)),
        LocalOperation::AccessReviewPending => Ok(json!(store.access_review_pending()?)),
        LocalOperation::AcknowledgeAccessReview => {
            store.acknowledge_access_review()?;
            Ok(Value::Null)
        }
        LocalOperation::DesktopPreferences => Ok(json!(store.desktop_preferences()?)),
        LocalOperation::SaveDesktopPreferences { settings } => {
            let saved = store.save_desktop_preferences(settings)?;
            crate::file_transfer::notify_download_root(&saved.download_root);
            Ok(json!(saved))
        }
        LocalOperation::WorkspacePreferences => {
            Ok(workspace_snapshot(store.workspace_preferences()?))
        }
        LocalOperation::SaveWorkspacePreferences {
            settings,
            proxy_password,
        } => {
            let password = proxy_password.map(Zeroizing::new);
            Ok(workspace_snapshot(store.save_workspace_with_proxy(
                *settings,
                password.as_ref().map(|value| value.as_str()),
            )?))
        }
        LocalOperation::SetWorkspaceProxyPassword { proxy, password } => {
            let password = Zeroizing::new(password);
            store.set_workspace_proxy_password(proxy, &password)?;
            Ok(Value::Null)
        }
        LocalOperation::SessionPreset { mode, identity } => {
            Ok(json!(store.session_preset(&mode, &identity)?))
        }
        LocalOperation::SaveSessionPreset {
            mode,
            identity,
            preset,
        } => {
            store.save_session_preset(&mode, &identity, preset)?;
            Ok(Value::Null)
        }
        LocalOperation::ClearSessionPresets => {
            store.clear_session_presets()?;
            Ok(Value::Null)
        }
        LocalOperation::TrustedDevices => Ok(json!(store.trusted_devices()?)),
        LocalOperation::RevokeTrustedDevice { scope, identity } => {
            store.revoke_controller(&scope, &ControllerIdentity::parse(&identity)?)?;
            Ok(Value::Null)
        }
        LocalOperation::SessionHistory => Ok(json!(store.session_history()?)),
        LocalOperation::ClearSessionHistory => {
            store.clear_session_history()?;
            Ok(json!({}))
        }
        LocalOperation::AppendTransferHistory { entry } => {
            let id = store.append_transfer_history(&entry)?;
            crate::file_transfer::notify_transfer_history();
            Ok(json!(id))
        }
        LocalOperation::ListTransferHistory { before_id, limit } => {
            let limit = limit.unwrap_or(16);
            // Path strings can grow when escaped. Bound pages to the snapshot ABI limit.
            if limit > 24 {
                return Err(StoreError::Invalid);
            }
            Ok(json!(store.list_transfer_history(before_id, limit)?))
        }
        LocalOperation::TransferHistoryCount => Ok(json!(store.transfer_history_count()?)),
        LocalOperation::ClearTransferHistory => {
            crate::file_transfer::clear_history(&store)?;
            crate::file_transfer::notify_transfer_history();
            Ok(Value::Null)
        }
        LocalOperation::SaveHostPreferences { settings } => {
            LanEndpoint::parse(&settings.address, &settings.port.to_string())
                .map_err(|_| StoreError::Invalid)?;
            if settings.source.len() > 128
                || settings.share_root.len() > 2048
                || (!settings.share_root.is_empty()
                    && !std::path::Path::new(&settings.share_root).is_absolute())
            {
                return Err(StoreError::Invalid);
            }
            store.save_host_preferences(&settings)?;
            Ok(Value::Null)
        }
    }
}

pub(crate) unsafe fn write_json(value: &impl Serialize, output: *mut u8, capacity: usize) -> usize {
    if output.is_null() || capacity > MAX_OUTPUT {
        return 0;
    }
    let Ok(bytes) = serde_json::to_vec(value) else {
        return 0;
    };
    if bytes.len() > capacity {
        return 0;
    }
    // SAFETY: Maximum length was checked against diagnosed caller capacity; the Rust allocation is distinct.
    unsafe { ptr::copy_nonoverlapping(bytes.as_ptr(), output, bytes.len()) };
    bytes.len()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn desktop_snapshot_exposes_supported_reasons_without_changing_the_abi() {
        use nexdesk_session::control::{
            DisplayRate, DisplayRateCapReason, PrivacyAvailabilityReason, SessionSecurity,
        };
        let samples: serde_json::Value =
            serde_json::from_str(include_str!("../../../tools/contracts/protocol.json")).unwrap();
        let mut info = DesktopInfo::default();
        info.desktop.security = Some(Box::new(SessionSecurity {
            privacy_capabilities: Some(0),
            privacy_screen_reason: Some(PrivacyAvailabilityReason::CaptureUnfiltered as i32),
            local_mute_reason: Some(PrivacyAvailabilityReason::DeniedByHost as i32),
            ..Default::default()
        }));
        info.desktop.display_rate = Some(DisplayRate {
            requested: 120,
            effective: 60,
            cap_reason: Some(DisplayRateCapReason::MonitorRefresh as i32),
        });
        let snapshot = serde_json::to_value(info).unwrap();
        for key in ["security", "display_rate"] {
            assert_eq!(snapshot["desktop"][key], samples["desktop"][key]);
        }
    }

    #[test]
    fn device_mac_and_group_use_the_same_canonical_recent_key() {
        assert_eq!(
            recent_target(Some("https://OFFICE.Test/"), " 001234567 ").unwrap(),
            ("https://office.test".into(), "001234567".into())
        );
        for origin in [None, Some("")] {
            assert_eq!(
                recent_target(origin, " [2001:db8:0:0::1]:53980 ").unwrap(),
                (String::new(), "[2001:db8::1]:53980".into())
            );
            assert!(recent_target(origin, "001234567").is_err());
        }
        assert!(recent_target(Some("https://office.test/path"), "001234567").is_err());
        assert!(recent_target(Some("https://office.test"), "127.0.0.1:53980").is_err());
    }

    #[test]
    fn service_diagnostics_are_read_only_and_report_a_known_state() {
        let request = serde_json::from_value(json!({"operation":"service_status"})).unwrap();
        let status = local_operation(request).unwrap();
        assert!(matches!(
            status.as_str(),
            Some(
                "running"
                    | "stopped"
                    | "paused"
                    | "pending"
                    | "not_installed"
                    | "unavailable"
                    | "access_denied"
                    | "unsupported"
            )
        ));
        assert!(
            serde_json::from_value::<LocalOperation>(json!({"operation":"install_service"}))
                .is_err()
        );
    }

    #[test]
    fn only_ready_view_grants_can_request_control() {
        let mut state = DesktopState::default();
        assert!(!can_request_control(true, Grant::View, &state));
        state.generation = 1;
        assert!(can_request_control(true, Grant::View, &state));
        assert!(!can_request_control(false, Grant::View, &state));
        // A control grant with temporarily suspended input is not a view grant.
        assert!(!can_request_control(true, Grant::Control, &state));
        for reason in [
            "input_disabled",
            "input_requires_screen",
            "input_unavailable",
            "input_view_only",
        ] {
            state.notice = reason.into();
            assert!(!can_request_control(true, Grant::View, &state));
        }
        state.notice = "display_changed".into();
        assert!(can_request_control(true, Grant::View, &state));
    }

    #[cfg(feature = "webrtc")]
    #[test]
    fn a_stale_viewer_cannot_reuse_or_save_a_password_after_opt_out()
    -> Result<(), Box<dyn std::error::Error>> {
        let addr = "127.0.0.1:54013".parse()?;
        let pin = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA".parse()?;
        let code = ConnectionSecret::parse(b"test01", CredentialKind::Temporary)?;
        let request = |code| ConnectOptions {
            delivery: Vec::new(),
            credential_token: credential_write_token(),
            target: Target::Lan(addr),
            code,
            remember: true,
            control: false,
            capabilities: None,
            device_authorization: false,
            auto_confirm_identity: false,
            renders_system_cursor: false,
            force_relay: false,
            transport_engine: Some(TransportPreference::WebRtc),
            video_enabled: true,
            file_parent: None,
            approved_host: None,
            cloud_pin: None,
        };
        let profile = |enabled| -> Result<Store, StoreError> {
            let store = Store::open_in_memory()?;
            store.connected_secret(addr, pin, Some(&code))?;
            let mut prefs = store.workspace_preferences()?;
            prefs.save_passwords = enabled;
            store.save_workspace_preferences(prefs)?;
            Ok(store)
        };
        assert!(prepare_connection(request(None), profile(true)).is_ok());
        assert!(matches!(
            prepare_connection(request(None), profile(false)),
            Err(CREDENTIALS)
        ));
        assert!(matches!(
            prepare_connection(request(Some(code.clone())), profile(false)),
            Ok(prepared) if !prepared.options.remember && prepared.pin == Some(pin)
        ));
        assert!(matches!(
            prepare_connection(request(None), Err(StoreError::DataDirectory)),
            Err(SAVED_CREDENTIAL_UNAVAILABLE)
        ));
        Ok(())
    }

    #[test]
    fn history_uses_the_host_name_for_empty_and_default_labels_only() {
        let id = "123456782";
        for label in ["", id] {
            assert_eq!(history_label(id, label.into(), "Office".into()), "Office");
            assert_eq!(history_label(id, label.into(), String::new()), label);
        }
        assert_eq!(history_label(id, "Alias".into(), "Office".into()), "Alias");
    }

    #[tokio::test]
    async fn identity_before_and_after_the_first_frame_keeps_the_manual_label()
    -> Result<(), Box<dyn std::error::Error>> {
        let pin = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA".parse()?;
        for target in [
            Target::Lan("127.0.0.1:54006".parse()?),
            Target::Directory("https://metadata.test".parse()?, "123456782".parse()?),
        ] {
            let dir = tempfile::tempdir()?;
            let path = dir.path().to_owned();
            let open = move || Store::open_in(&path);
            let info = Arc::new(Mutex::new(DesktopInfo::default()));
            let first = DesktopState {
                host_name: Some("Workstation".to_owned()),
                os: "Windows".to_owned(),
                ..DesktopState::default()
            };
            info.lock().unwrap().desktop = first.clone();
            let initial = record_connected(
                info.clone(),
                target.clone(),
                pin,
                None,
                credential_write_token(),
                open.clone(),
            );
            let (_, _, saved) = initial.await?.unwrap();
            assert_eq!(saved.os.as_deref(), Some("windows"));
            let store = open()?;
            let id = target.history_device_id();
            assert_eq!(
                target.history_device_label(&store, &id).as_deref(),
                Some("Workstation")
            );
            match &target {
                Target::Lan(addr) => store.rename(*addr, "我的备注")?,
                Target::Directory(origin, device) => {
                    store.directory_rename(origin, device, "我的备注")?
                }
            }

            info.lock().unwrap().desktop = DesktopState::default();
            let (tx, rx) = watch::channel(RecentMetadata::default());
            let (start, wait) = oneshot::channel();
            let delayed = open.clone();
            let initial = record_connected(
                info.clone(),
                target.clone(),
                pin,
                None,
                credential_write_token(),
                move || {
                    wait.blocking_recv()
                        .map_err(|_| StoreError::DataDirectory)?;
                    delayed()
                },
            );
            let task = tokio::spawn(persist_metadata(initial, target.clone(), rx, open));
            let next = DesktopState {
                host_name: Some("Studio".into()),
                host_os: Some("macOS".into()),
                security: Some(Box::new(nexdesk_session::control::SessionSecurity {
                    mac_address: Some("02-03-04-05-06-07".into()),
                    ..Default::default()
                })),
                ..first
            };
            assert!(tx.send_if_modified(|m| m.observe(&next)));
            assert!(!tx.send_if_modified(|m| m.observe(&next)));
            start.send(()).unwrap();
            drop(tx);
            task.await?;
            assert_eq!(
                target.history_device_label(&store, &id).as_deref(),
                Some("我的备注")
            );
            let (name, os, mac) = match &target {
                Target::Lan(_) => {
                    let device = store.recent()?.remove(0);
                    (device.host_name, device.host_os, device.mac_address)
                }
                Target::Directory(..) => {
                    let device = store.directory_recent()?.remove(0);
                    (device.host_name, device.host_os, device.mac_address)
                }
            };
            assert_eq!((name.as_str(), os.as_str()), ("Studio", "macos"));
            assert_eq!(mac.as_deref(), Some("02:03:04:05:06:07"));
        }
        Ok(())
    }

    #[tokio::test]
    async fn delayed_first_frame_cannot_undo_forget_or_remove()
    -> Result<(), Box<dyn std::error::Error>> {
        let pin = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA".parse()?;
        let code = || ConnectionSecret::parse(b"test00", CredentialKind::Temporary);
        for target in [
            Target::Lan("127.0.0.1:54003".parse()?),
            Target::Directory("https://recent.test".parse()?, "123456782".parse()?),
        ] {
            for remove in [false, true] {
                let store = Store::open_in_memory()?;
                let info = Arc::new(Mutex::new(DesktopInfo::default()));
                let token = credential_write_token();
                assert_eq!(
                    target.connected_if_current(&store, pin, Some(&code()?), token)?,
                    Some(true)
                );
                let (release, wait) = std::sync::mpsc::channel();
                let old = record_connected(
                    info.clone(),
                    target.clone(),
                    pin,
                    Some(code()?),
                    token,
                    move || {
                        wait.recv_timeout(Duration::from_secs(5))
                            .map_err(|_| StoreError::DataDirectory)
                    },
                );
                match &target {
                    Target::Lan(addr) => store.forget(*addr, remove)?,
                    Target::Directory(origin, device) => {
                        store.directory_forget(origin, device, remove)?
                    }
                }
                assert!(target.remembered(&store)?.is_none());
                assert_eq!(target.connected_if_current(&store, pin, None, token)?, None);
                assert_eq!(
                    store.recent()?.len() + store.directory_recent()?.len(),
                    usize::from(!remove)
                );
                release.send(store).map_err(|_| StoreError::Invalid)?;
                old.await?;
                assert!(info.lock().is_ok_and(
                    |state| !state.storage_failed && state.saved_credentials == Some(false)
                ));
                record_connected(
                    info.clone(),
                    target.clone(),
                    pin,
                    Some(code()?),
                    credential_write_token(),
                    Store::open_in_memory,
                )
                .await?;
                assert!(info.lock().is_ok_and(
                    |state| !state.storage_failed && state.saved_credentials == Some(true)
                ));
            }
        }
        Ok(())
    }

    #[test]
    fn forgotten_between_credential_read_and_first_frame_stays_forgotten()
    -> Result<(), Box<dyn std::error::Error>> {
        let pin = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA".parse()?;
        let code = ConnectionSecret::parse(b"test01", CredentialKind::Temporary)?;
        let fresh = ConnectionSecret::parse(b"test02", CredentialKind::Temporary)?;
        for target in [
            Target::Lan("127.0.0.1:54004".parse()?),
            Target::Directory("https://early.test".parse()?, "123456782".parse()?),
        ] {
            let store = Store::open_in_memory()?;
            for remove in [false, true] {
                target.connected_if_current(&store, pin, Some(&code), credential_write_token())?;
                let token = credential_write_token();
                let (_, held) = target.remembered(&store)?.ok_or(StoreError::Invalid)?;
                match &target {
                    Target::Lan(addr) => store.forget(*addr, remove)?,
                    Target::Directory(origin, device) => {
                        store.directory_forget(origin, device, remove)?
                    }
                }
                assert_eq!(
                    target.connected_if_current(&store, pin, Some(&held), token)?,
                    None
                );
                assert!(target.remembered(&store)?.is_none());
                assert_eq!(
                    store.recent()?.len() + store.directory_recent()?.len(),
                    usize::from(!remove)
                );
                let first = credential_write_token();
                let second = credential_write_token();
                assert_eq!(
                    target.connected_if_current(&store, pin, Some(&fresh), second)?,
                    Some(true)
                );
                assert_eq!(
                    target.connected_if_current(&store, pin, Some(&held), first)?,
                    None
                );
                assert!(
                    target
                        .remembered(&store)?
                        .is_some_and(|(_, value)| value.keyring_bytes() == fresh.keyring_bytes())
                );
            }
        }
        Ok(())
    }

    #[tokio::test(flavor = "current_thread")]
    async fn slow_first_frame_storage_does_not_hold_the_viewer_thread()
    -> Result<(), Box<dyn std::error::Error>> {
        let directory = tempfile::tempdir()?;
        let path = directory.path().to_owned();
        let target = Target::Lan("127.0.0.1:53980".parse()?);
        let pin = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA".parse()?;
        let info = Arc::new(Mutex::new(DesktopInfo::default()));
        let (entered, started) = oneshot::channel();
        let (release, wait) = std::sync::mpsc::channel();
        let write = record_connected(
            info.clone(),
            target.clone(),
            pin,
            None,
            credential_write_token(),
            move || {
                let _ = entered.send(thread::current().id());
                wait.recv_timeout(Duration::from_secs(3))
                    .map_err(|_| StoreError::DataDirectory)?;
                Store::open_in(&path)
            },
        );
        assert_ne!(started.await?, thread::current().id());
        assert!(!write.is_finished());
        assert!(info.try_lock().is_ok());
        release.send(())?;
        write.await?;
        assert_eq!(
            info.lock().ok().and_then(|state| state.saved_credentials),
            Some(false)
        );
        let store = Store::open_in(directory.path())?;
        assert_eq!(store.session_history()?.len(), 1);
        assert_eq!(store.recent()?.len(), 1);

        record_connected(
            info.clone(),
            target,
            pin,
            None,
            credential_write_token(),
            || Err(StoreError::DataDirectory),
        )
        .await?;
        assert!(
            info.lock()
                .is_ok_and(|state| state.storage_failed && state.saved_credentials.is_none())
        );
        Ok(())
    }

    #[test]
    fn companion_requires_explicit_action_to_request_missing_file_access() {
        let files = Capabilities::FILE_READ.with(Capabilities::FILE_WRITE);
        for grant in [Capabilities::default(), Capabilities::CLIPBOARD] {
            assert_eq!(companion_file_request(grant, false), None);
            assert_eq!(companion_file_request(grant, true), Some(files));
        }
        assert_eq!(nexdesk_m4_connect_files(0), 0);
        assert_eq!(nexdesk_m4_request_files(0), 0);
    }

    #[test]
    fn companion_preserves_partial_grants_and_never_inherits_non_file_capabilities() {
        let files = Capabilities::FILE_READ.with(Capabilities::FILE_WRITE);
        for request_access in [false, true] {
            assert_eq!(
                companion_file_request(Capabilities::FILE_DROP, request_access),
                None
            );
            for granted in [Capabilities::FILE_READ, Capabilities::FILE_WRITE, files] {
                let desktop = Capabilities::ALL
                    .without(Capabilities::FILE_DROP)
                    .without(files)
                    .with(granted);
                assert_eq!(
                    companion_file_request(desktop, request_access),
                    Some(granted)
                );
            }
        }
    }

    #[test]
    fn file_only_ice_recovers_without_waiting_for_video() {
        let info = Mutex::new(DesktopInfo {
            media_interrupted: true,
            ..DesktopInfo::default()
        });
        let mut stalled = true;
        let connected = PeerConnectionState::Connected;
        assert!(
            resume_media(PeerConnectionState::Disconnected, true, &mut stalled, &info).is_none()
        );
        assert!(resume_media(connected, false, &mut stalled, &info).is_none());
        assert!(stalled);
        assert!(info.lock().is_ok_and(|info| info.media_interrupted));

        assert!(matches!(
            resume_media(connected, true, &mut stalled, &info),
            Some(RecoveryStage::MediaResumed)
        ));
        assert!(!stalled);
        assert!(info.lock().is_ok_and(|info| !info.media_interrupted));
        assert!(resume_media(connected, true, &mut stalled, &info).is_none());
    }

    #[test]
    fn automatic_turn_fallback_is_directory_only_and_needs_no_history() {
        for sent in [false, true] {
            let error = SessionError::Native(NativeFallbackReason::UnsupportedTurnTransport);
            assert!(may_switch_to_webrtc(&error, sent, true, || false));
            assert!(!may_switch_to_webrtc(&error, sent, false, || true));
            assert_eq!(status(error), 55);
        }
    }

    #[test]
    fn auto_switch_requires_pre_approval_evidence() {
        assert!(may_switch_to_webrtc(
            &SessionError::TransportMismatch,
            true,
            true,
            || false
        ));
        for sent in [true, false] {
            for reason in [
                NativeFallbackReason::NoCommonCodec,
                NativeFallbackReason::LocalGatherTimeout,
                NativeFallbackReason::LocalGatherFailed,
            ] {
                assert_eq!(
                    may_switch_to_webrtc(&reason.into(), sent, true, || true),
                    !sent
                );
                assert!(!may_switch_to_webrtc(&reason.into(), sent, true, || false));
            }
            for issue in [
                SessionError::Rejected,
                SessionError::Unconfirmed,
                SessionError::Declined,
                SessionError::UserDeclined,
                SessionError::ApprovalTimeout,
                SessionError::Pairing(PairingError::IdentityChanged),
                SessionError::ResumeExpired,
                SessionError::RelayUnavailable,
                SessionError::Files(FileSessionIssue::Disabled),
                NativeFallbackReason::RemoteVideo(NativeVideoIssue::ScreenRecordingDenied).into(),
                NativeFallbackReason::IceTimeout.into(),
                NativeFallbackReason::FirstFrameTimeout.into(),
            ] {
                assert!(!may_switch_to_webrtc(&issue, sent, true, || true));
            }
        }
        assert_eq!(status(SessionError::UserDeclined), 52);
        assert_eq!(status(SessionError::ApprovalTimeout), 53);
        assert_eq!(status(SessionError::PairingDowngrade), 54);
    }

    #[test]
    fn diagnostic_timings_require_a_matching_source_and_reset_on_reconnect() {
        let mut info = DesktopInfo::default();
        info.begin_attempt(None);
        let start = info.timings.started.unwrap();
        let end = start + Duration::from_millis(42);
        info.timings.first_frame(end);
        info.timings.selection = Some((start, "secret".into(), 1));
        let mut state = DesktopState {
            selected: "other".into(),
            generation: 2,
            ..Default::default()
        };
        info.timings.observe(&state, end);
        assert_eq!(json!(info.timings), json!({"first_frame_ms":42}));
        info.timings.selection = Some((start, "secret".into(), 2));
        state.selected = "secret".into();
        info.timings.observe(&state, end);
        assert!(info.timings.source_switch_ms.is_none());
        state.generation = 3;
        info.timings.observe(&state, end);
        assert_eq!(
            json!(info.timings),
            json!({"first_frame_ms":42,"source_switch_ms":42})
        );
        info.begin_attempt(None);
        assert_eq!(json!(info.timings), json!({}));
    }

    #[test]
    fn route_statuses_do_not_blame_the_device_for_directory_errors() {
        assert_eq!(status(SessionError::Busy), BUSY);
        assert_eq!(status(SessionError::DirectoryLimited), 56);
        assert_eq!(status(SessionError::DirectoryNotReady), 57);
        assert_eq!(status(SessionError::ForwardUnavailable), 58);
    }

    #[test]
    fn file_approval_errors_have_distinct_non_retryable_statuses() {
        for (issue, expected) in [
            (FileSessionIssue::ShareUnavailable, 45),
            (FileSessionIssue::ReceiveUnavailable, 46),
            (FileSessionIssue::Disabled, 47),
            (FileSessionIssue::TrustedOnly, 48),
            (FileSessionIssue::Declined, 49),
            (FileSessionIssue::ApprovalTimeout, 50),
            (FileSessionIssue::Unspecified, 10),
        ] {
            let error = SessionError::Files(issue);
            assert!(!retryable_resume_error(&error, false));
            assert!(!retryable_resume_error(&error, true));
            assert_eq!(status(error), expected);
        }
        assert_eq!(status(SessionError::FileDropUnconfirmed), 51);
        assert_eq!(status(SessionError::Declined), 10);
        assert_eq!(
            status(SessionError::Media(nexdesk_media::MediaError::IceTimeout)),
            UNREACHABLE
        );
    }

    #[test]
    fn consent_progress_is_scoped_to_the_current_pending_native_attempt() {
        let mut info = DesktopInfo::default();
        let native = NativeDiagnostics::default();
        info.begin_attempt(Some(native.clone()));
        assert_eq!(info.native_startup_stage(WAITING_CONSENT), None);
        for (stage, expected) in [
            (NativeStartupStage::Accepted, "accepted"),
            (NativeStartupStage::IceSelected, "ice_selected"),
            (NativeStartupStage::FirstFrameWait, "first_frame_wait"),
            (NativeStartupStage::FirstFrameDecoded, "first_frame_decoded"),
        ] {
            native.advance_startup(stage);
            assert_eq!(
                serde_json::to_value(info.native_startup_stage(WAITING_CONSENT)).unwrap(),
                expected
            );
            assert_eq!(info.native_startup_stage(preview::STREAMING), None);
            assert_eq!(info.native_startup_stage(RECONNECTING), None);
        }
        info.begin_attempt(Some(NativeDiagnostics::default()));
        assert_eq!(info.native_startup_stage(WAITING_CONSENT), None);
        info.begin_attempt(None);
        assert_eq!(info.native_startup_stage(WAITING_CONSENT), None);
    }

    #[test]
    fn file_peer_snapshots_reflect_revocation_and_new_registration() {
        let publish = |code: &str| {
            local_operation(LocalOperation::SetFileTransferPeer {
                label: "Office".into(),
                code: code.into(),
            })
            .unwrap();
            current_file_transfer_peer().unwrap()
        };
        let first = publish("012345678");
        let revoked = publish("");
        let registered = publish("987654321");
        *FILE_TRANSFER_PEER.lock().unwrap() = None;

        assert_eq!(first.code, "012345678");
        assert_eq!(revoked.label, "Office");
        assert!(revoked.code.is_empty());
        assert_eq!(registered.code, "987654321");
    }

    #[test]
    fn shared_viewer_snapshot_distinguishes_reconnects_from_source_changes() {
        let (context, _, _) = DesktopContext::for_visibility_test();
        let info = context.info.clone();
        info.lock().unwrap().revision = context.info_revision.clone();
        let (id, viewer) = Viewer::create(Some(context), oneshot::channel().0).unwrap();
        let snapshot = || desktop_snapshot(id, |s| serde_json::to_value(s).unwrap()).unwrap();
        assert_eq!(snapshot()["connection_attempt"], 0);
        assert!(preview::nexdesk_m2_retain_viewer(id));

        // The remote capture generation starts at one again on a new link.
        // Both owners still observe the same viewer and its local attempt.
        for (attempt, native) in [(1, true), (2, true), (3, false)] {
            let revision = nexdesk_m2_info_revision(id);
            {
                let mut info = info.lock().unwrap();
                info.begin_attempt(native.then(NativeDiagnostics::default));
                info.desktop.generation = 1;
            }
            assert_ne!(nexdesk_m2_info_revision(id), revision);
            viewer.set_status(preview::STREAMING);
            let ready = snapshot();
            assert_eq!(ready["connection_attempt"], attempt);
            assert_eq!(ready["desktop"]["generation"], 1);

            info.lock().unwrap().desktop.generation = 2;
            let switched = snapshot();
            assert_eq!(switched["connection_attempt"], attempt);
            assert_eq!(switched["desktop"]["generation"], 2);
            viewer.set_status(RECONNECTING);
            assert_eq!(snapshot()["connection_attempt"], attempt);
        }
        assert!(!preview::nexdesk_m2_release_viewer(id));
        assert_eq!(snapshot()["connection_attempt"], 3);
        assert!(preview::nexdesk_m2_release_viewer(id));
        assert_eq!(nexdesk_m2_info_revision(id), 0);
    }

    #[test]
    fn connection_snapshot_only_reports_the_current_attempt_code() {
        let mut info = DesktopInfo::default();
        let native = NativeDiagnostics::default();
        info.begin_attempt(Some(native.clone()));
        native.fail_terminal("first_frame_decode_error", "private details");
        native.fail("ice_receive_closed", "closing");
        info.native_failure(NativeFallbackReason::FirstFrameTimeout);
        let snapshot = serde_json::to_value(&info).unwrap();
        assert_eq!(
            snapshot["native_diagnostic_code"],
            "first_frame_decode_error"
        );
        assert!(!snapshot.to_string().contains("private details"));
        info.begin_attempt(Some(NativeDiagnostics::default()));
        assert!(
            serde_json::to_value(&info)
                .unwrap()
                .get("native_diagnostic_code")
                .is_none()
        );
        info.native_failure(NativeFallbackReason::FirstFrameTimeout);
        assert_eq!(info.native_diagnostic_code, Some("first_frame_timeout"));
        info.begin_attempt(None);
        assert_eq!(info.native_diagnostic_code, None);
    }

    #[test]
    fn exclusive_transport_flags_and_failure_statuses() {
        assert_eq!(
            connect_viewer(
                "127.0.0.1",
                53980,
                "T5kq8V",
                NATIVE_UDP_ONLY | WEBRTC_ONLY,
                None
            ),
            0
        );
        assert_eq!(status(SessionError::TransportMismatch), TRANSPORT_MISMATCH);
        for (issue, expected) in [
            (NativeVideoIssue::NoDisplay, 38),
            (NativeVideoIssue::ScreenRecordingDenied, 44),
            (NativeVideoIssue::SystemPicker, 39),
            (NativeVideoIssue::MacosVersion, 40),
            (NativeVideoIssue::SoftwareEncoding, 41),
            (NativeVideoIssue::Vp8, 42),
            (NativeVideoIssue::Unknown, 26),
        ] {
            assert_eq!(
                status(NativeFallbackReason::RemoteVideo(issue).into()),
                expected
            );
        }
        assert_eq!(status(NativeFallbackReason::NegotiationFailed.into()), 43);
        assert_eq!(status(SessionError::WebRtcUnavailable), WEBRTC_UNAVAILABLE);
        assert_eq!(
            status(NativeFallbackReason::LocalGatherFailed.into()),
            NATIVE_LOCAL_GATHER_FAILED
        );
        assert_eq!(
            status(NativeFallbackReason::IceTimeout.into()),
            NATIVE_ICE_TIMEOUT
        );
        assert_eq!(
            status(NativeFallbackReason::FirstFrameTimeout.into()),
            NATIVE_FIRST_FRAME_TIMEOUT
        );
    }

    #[test]
    fn release_discards_earlier_input_and_preserves_display_selection() {
        let (sender, mut epoch) = watch::channel(0);
        let queued = |kind| QueuedAction {
            release_epoch: *sender.borrow(),
            action: Action::simple(kind),
        };
        let key = queued(ActionKind::Key);
        sender.send_replace(1);
        let selection = queued(ActionKind::Select);
        let mut releases = 0;
        assert!(key.after_release(&mut epoch, || releases += 1).is_none());
        assert_eq!(
            selection
                .after_release(&mut epoch, || releases += 1)
                .map(|action| action.kind()),
            Some(ActionKind::Select)
        );
        assert_eq!(releases, 1);

        let selection = queued(ActionKind::Select);
        sender.send_replace(2);
        // Rebuilding the input surface can issue a second release after selecting.
        assert!(
            selection
                .after_release(&mut epoch, || releases += 1)
                .is_some()
        );
        assert!(
            queued(ActionKind::Key)
                .after_release(&mut epoch, || releases += 1)
                .is_some()
        );
        assert_eq!(releases, 2);
    }
}
