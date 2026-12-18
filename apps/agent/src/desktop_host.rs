use std::{
    collections::HashMap,
    io::{self, BufRead},
    net::{IpAddr, SocketAddr},
    path::PathBuf,
    sync::{
        Arc, Mutex,
        atomic::{AtomicU64, Ordering},
    },
    time::Duration,
};

use axum::http::StatusCode;
use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD as BASE64};
use nexdesk_directory::RemoteIdentity;
use nexdesk_files::{Root, TransferStore};
use nexdesk_media::{CaptureKind, CaptureTarget, EncodingPreference, capture_sources};
use nexdesk_session::{
    collaboration::{Capabilities, QuickFiles},
    control::{Grant, RESUME_TIME},
    controller::ControllerIdentity,
    pairing::{AccessCode, ConnectionSecret, CredentialKind, HostPairing},
    transport::FileSessionIssue,
};
use nexdesk_store::{ApprovalPolicy, Store, StoreError};
use ring::{
    digest,
    rand::{SecureRandom, SystemRandom},
};
use serde::Deserialize;
use serde_json::json;
use tokio::{
    sync::{OwnedSemaphorePermit, Semaphore, mpsc, oneshot, watch},
    time::{Instant, sleep_until},
};
use zeroize::Zeroizing;

use crate::{
    receivers::{ManagedReceivers, ReceiverSettings},
    server::Host,
};

pub(crate) mod events;
mod file_access;
pub(crate) use events::report;
use file_access::FileGrant;
pub(crate) use file_access::FilePolicy;

const CONSENT_TIME: Duration = Duration::from_secs(24);
const MAX_RESUMES: usize = 8;

fn revoked_controller(epoch: &Option<watch::Receiver<()>>) -> bool {
    epoch
        .as_ref()
        .is_some_and(|value| value.has_changed().unwrap_or(true))
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub(crate) enum ApprovalError {
    Status(StatusCode),
    Files(FileSessionIssue),
    UserDeclined,
    ApprovalTimeout,
}

impl From<StatusCode> for ApprovalError {
    fn from(status: StatusCode) -> Self {
        Self::Status(status)
    }
}

pub(crate) struct DesktopHost {
    capture: watch::Sender<Option<CaptureTarget>>,
    encoding: watch::Sender<Option<EncodingPreference>>,
    share: watch::Sender<Option<Arc<Root>>>,
    file_policy: watch::Sender<Option<FilePolicy>>,
    file_changes: watch::Sender<bool>,
    inbox: watch::Sender<String>,
    permissions: watch::Sender<(bool, Capabilities)>,
    pub(crate) virtual_display: watch::Sender<bool>,
    pub(crate) privacy: watch::Sender<u32>,
    persistent: bool,
    approval_policy: watch::Sender<ApprovalPolicy>,
    trust_changes: Arc<Mutex<()>>,
    desktop_slot: Arc<Semaphore>,
    file_slots: Arc<Semaphore>,
    next_request: AtomicU64,
    local: Mutex<LocalState>,
    revoked: [watch::Sender<u64>; 2],
    #[cfg(debug_assertions)]
    fixture_drop: watch::Sender<u64>,
}

#[derive(Default)]
struct LocalState {
    controllers: HashMap<(String, String), watch::Sender<()>>,
    // Keep the previous session's stop action valid while a single-use
    // resume token is in flight and neither session is in the active map.
    file_handoffs: HashMap<u64, watch::Sender<()>>,
    pending: HashMap<u64, PendingApproval>,
    active: HashMap<u64, Active>,
    resume: HashMap<[u8; 32], Resume>,
    lock_after_resume: Option<u64>,
}

pub(crate) struct SessionSlot {
    permit: OwnedSemaphorePermit,
    video_enabled: bool,
    history: SessionHistory,
}

// The slot outlives revocation and cleanup of the active/resume maps. Keep
// history separate from the live grant for companion file connections.
enum SessionHistory {
    Starting,
    Revoked,
    Connected(Option<tokio::task::JoinHandle<()>>),
}

impl SessionSlot {
    pub(crate) fn connected(&self) -> bool {
        matches!(self.history, SessionHistory::Connected(_))
    }

    pub(crate) fn activate(&mut self, owner: &DesktopHost, id: u64, directory: bool) -> bool {
        if !matches!(self.history, SessionHistory::Starting) || !owner.control_ready(id, true) {
            return false;
        }
        self.history = SessionHistory::Connected(owner.record(directory, "connected"));
        true
    }

    pub(crate) fn revoke_startup(&mut self) {
        if !self.connected() {
            self.history = SessionHistory::Revoked;
        }
    }
}

struct Active {
    quick: Option<Arc<crate::quick_files::QuickSession>>,
    manager: Option<file_access::ManagerLink>,
    digest: Option<[u8; 32]>,
    ip: IpAddr,
    access: Access,
    connected: bool,
    abort_file: watch::Sender<u64>,
    // Closing this sender invalidates just this session, including
    // workers that are already hashing or committing a transfer.
    lifetime: watch::Sender<u64>,
}

impl Active {
    fn report(&self, event: &'static str, id: u64) {
        let access = &self.access;
        report(json!({
            "event": event, "request": id, "peer": self.ip.to_string(),
            "grant": access.input, "capabilities": access.capabilities,
            "allow_file_changes": access.allow_file_changes,
            "mode": if access.remote.is_some() { "id" } else { "lan" },
            "unattended": access.approval != ApprovalPolicy::Manual,
            "video_enabled": access.video_enabled,
            "quick_files": self.quick.as_ref().map(|q| q.mode()).unwrap_or_default(),
            "share": access.file_grant.as_ref().map(FileGrant::label),
        }));
    }

    fn companion_for(
        &self,
        ip: IpAddr,
        remote: Option<&RemoteIdentity>,
        controller: Option<&ControllerIdentity>,
    ) -> bool {
        self.connected
            && self.access.video_enabled
            && self.access.remote.as_ref() == remote
            && match (self.access.controller.as_ref(), controller) {
                (Some(approved), Some(requesting)) => approved == requesting,
                (None, None) => remote.is_none() && self.ip == ip,
                _ => false,
            }
    }
}

struct Resume {
    id: u64,
    ip: IpAddr,
    access: Access,
    expires: Instant,
}

#[derive(Clone)]
pub(crate) struct Access {
    pub input: Grant,
    pub trusted_view_only: bool,
    pub capabilities: Capabilities,
    pub clipboard_media: bool,
    pub quick_files: QuickFiles,
    pub allow_file_changes: bool,
    delivery_revision: Option<watch::Receiver<String>>,
    // Snapshot the desktop's ceiling, even while the transport is starting.
    manager_scope: Option<(Capabilities, watch::Receiver<Option<FilePolicy>>)>,
    quick_revision: Option<QuickRevision>,
    pub files: Option<Arc<Mutex<TransferStore>>>,
    file_grant: Option<FileGrant>,
    controller_epoch: Option<watch::Receiver<()>>,
    pub inbox: Option<Arc<Root>>,
    pub save_to: Option<String>,
    pub lock_on_disconnect: Option<bool>,
    video_enabled: bool,
    remote: Option<RemoteIdentity>,
    controller: Option<ControllerIdentity>,
    approval: ApprovalPolicy,
}

/// An approval may be followed by a slow transport handshake. A change
/// to the destination, sharing policy or delivery permission retires the
/// old decision even when the setting is immediately switched back.
#[derive(Clone)]
struct QuickRevision {
    inbox: watch::Receiver<String>,
    policy: watch::Receiver<Option<FilePolicy>>,
}

impl QuickRevision {
    fn current(&self) -> bool {
        !self.inbox.has_changed().unwrap_or(true) && !self.policy.has_changed().unwrap_or(true)
    }

    fn matches(&self, settings: &nexdesk_store::DesktopPreferences) -> bool {
        use nexdesk_files::FileAccessScope;
        let scope_matches = match self.policy.borrow().as_ref() {
            Some(FilePolicy::Ask) => {
                settings.file_access_scope == FileAccessScope::AskEachTime
                    || (settings.file_access_scope == FileAccessScope::ShareRoot
                        && settings.share_root.is_empty())
            }
            Some(FilePolicy::Folder(path, _)) => {
                settings.file_access_scope == FileAccessScope::ShareRoot
                    && path == &settings.share_root
            }
            Some(FilePolicy::Full) => settings.file_access_scope == FileAccessScope::FullSystem,
            _ => false,
        };
        scope_matches && *self.inbox.borrow() == settings.download_root && self.current()
    }
}

#[derive(Clone, Copy)]
pub(crate) enum InputRestriction {
    TrustedViewOnly,
    Unavailable,
}

impl Access {
    fn permitted_by(&self, policy: ApprovalPolicy) -> bool {
        self.approval == policy
            || (self.approval == ApprovalPolicy::Manual && policy != ApprovalPolicy::TrustedOnly)
    }
}

fn access(
    input: Grant,
    capabilities: Capabilities,
    remote: Option<RemoteIdentity>,
    controller: Option<ControllerIdentity>,
    approval: ApprovalPolicy,
    video_enabled: bool,
) -> Access {
    let capabilities = if input == Grant::Control {
        capabilities
    } else {
        capabilities.without(Capabilities::TEXT)
    };
    Access {
        input,
        file_grant: None,
        controller_epoch: None,
        trusted_view_only: false,
        inbox: None,
        save_to: None,
        capabilities,
        quick_files: QuickFiles::Off,
        quick_revision: None,
        delivery_revision: None,
        manager_scope: None,
        allow_file_changes: false,
        clipboard_media: video_enabled && capabilities.includes(Capabilities::CLIPBOARD),
        files: capabilities
            .any_files()
            .then(|| Arc::new(Mutex::new(TransferStore::default()))),
        lock_on_disconnect: None,
        video_enabled,
        remote,
        controller,
        approval,
    }
}

pub(crate) struct Incoming {
    pub ip: IpAddr,
    pub quick_requested: bool,
    pub request_input: bool,
    pub can_input: bool,
    pub capabilities: Capabilities,
    pub remote: Option<RemoteIdentity>,
    pub controller: Option<ControllerIdentity>,
    pub video_enabled: bool,
}

struct Approval {
    quick_files: QuickFiles,
    save_to: Option<String>,
    decision: Decision,
    capabilities: Capabilities,
    remember_controller: bool,
}

struct PendingApproval {
    directory: bool,
    controller_epoch: Option<watch::Receiver<()>>,
    file_manager: bool,
    delivery_only: bool,
    confirm_file_access: bool,
    send: oneshot::Sender<Approval>,
}

#[derive(Clone, Copy, Deserialize)]
#[serde(rename_all = "snake_case")]
enum Decision {
    Deny,
    View,
    Control,
}

#[derive(Deserialize)]
#[serde(tag = "command", rename_all = "snake_case", deny_unknown_fields)]
enum LocalCommand {
    Decide {
        request: u64,
        decision: Decision,
        #[serde(default)]
        save_to: Option<String>,
        #[serde(default)]
        capabilities: Capabilities,
        #[serde(default)]
        remember_controller: bool,
        #[serde(default)]
        quick_files: QuickFiles,
        #[serde(default)]
        confirm_file_access: bool,
    },
    Revoke,
    SetQuickFiles {
        session: u64,
        mode: QuickFiles,
    },
    StopFileAccess {
        session: u64,
    },
    AbortFileTransfer {
        session: u64,
    },
    Rotate {
        #[serde(default)]
        directory: bool,
        #[serde(default)]
        request: Option<u64>,
        #[serde(default)]
        password: Option<String>,
    },
    PasswordPolicy {
        directory: bool,
        mode: nexdesk_store::PasswordMode,
        password: Option<String>,
        request: u64,
    },
    EnrollDirectory {
        request: u64,
        generation: u64,
        origin: String,
        key: String,
    },
    ReloadDirectoryProxy,
    SetSource {
        source: String,
    },
    RefreshSource {
        request: u64,
        source: String,
    },
    Configure {
        source: String,
        path: String,
    },
    ApplySettings {
        config: Box<ReceiverSettings>,
    },
    SettingsStatus {
        request: u64,
    },
    #[cfg(target_os = "macos")]
    PermissionStatus {
        request: u64,
    },
    RevokeController {
        request: u64,
        scope: String,
        identity: String,
    },
    Stop,
    #[cfg(debug_assertions)]
    FixtureDropTransport,
}

impl DesktopHost {
    pub(crate) fn new(
        capture: CaptureTarget,
        persistent: bool,
        share: Option<Arc<Root>>,
    ) -> Arc<Self> {
        let permissions = nexdesk_store::DesktopPermissions::default();
        Arc::new(Self {
            capture: watch::channel(Some(capture)).0,
            encoding: watch::channel(None).0,
            // A standalone --share-root is an explicit read/write grant, still
            // subject to manual approval. Managed receivers start without it.
            file_changes: watch::channel(share.is_some()).0,
            share: watch::channel(share).0,
            file_policy: watch::channel(None).0,
            inbox: watch::channel(String::new()).0,
            virtual_display: watch::channel(true).0,
            privacy: watch::channel(0).0,
            permissions: watch::channel((
                permissions.allow_control,
                permissions.allowed_capabilities,
            ))
            .0,
            persistent,
            approval_policy: watch::channel(ApprovalPolicy::Manual).0,
            trust_changes: Arc::new(Mutex::new(())),
            desktop_slot: Arc::new(Semaphore::new(1)),
            file_slots: Arc::new(Semaphore::new(4)),
            next_request: AtomicU64::new(1),
            local: Mutex::new(LocalState::default()),
            revoked: std::array::from_fn(|_| watch::channel(0).0),
            #[cfg(debug_assertions)]
            fixture_drop: watch::channel(0).0,
        })
    }

    pub(crate) fn ready(
        &self,
        address: Option<SocketAddr>,
        local: (
            &AccessCode,
            &HostPairing,
            &nexdesk_store::HostAuthentication,
        ),
        directory: Option<(
            &AccessCode,
            &HostPairing,
            &nexdesk_store::HostAuthentication,
        )>,
        shell: bool,
        lan_label: Option<String>,
    ) {
        let (code, pairing, auth) = local;
        let mut event = json!({"event":"ready", "managed":address.is_none(),
            "identity":pairing.identity().to_string(), "code":code_text(code),
            "lan_discovery_label":lan_label,
            "password_mode":auth.mode, "security_configured":auth.security.is_some()});
        #[cfg(target_os = "macos")]
        {
            event["supports_permission_status"] = json!(true);
        }
        if let Some(address) = address {
            event["address"] = json!(address.ip().to_string());
            event["port"] = json!(address.port());
        }
        if let Some((code, pairing, auth)) = directory {
            event["directory_code"] = json!(code_text(code));
            event["directory_identity"] = json!(pairing.identity().to_string());
            event["directory_password_mode"] = json!(auth.mode);
            event["directory_security_configured"] = json!(auth.security.is_some());
            event["shell_allowed"] = json!(shell);
        }
        report(event);
    }

    pub(crate) fn reserve(&self, video_enabled: bool) -> Result<SessionSlot, StatusCode> {
        let slots = if video_enabled {
            &self.desktop_slot
        } else {
            &self.file_slots
        };
        let permit = slots
            .clone()
            .try_acquire_owned()
            .map_err(|_| StatusCode::TOO_MANY_REQUESTS)?;
        Ok(SessionSlot {
            permit,
            video_enabled,
            history: SessionHistory::Starting,
        })
    }

    pub(crate) fn revocation(&self, directory: bool) -> watch::Receiver<u64> {
        self.revoked[usize::from(directory)].subscribe()
    }

    pub(crate) fn capture(&self) -> Option<CaptureTarget> {
        *self.capture.borrow()
    }

    pub(crate) fn capture_changes(&self) -> watch::Receiver<Option<CaptureTarget>> {
        self.capture.subscribe()
    }

    // A revoked recording grant cannot wait for a running screen session to
    // finish. Notify only video sessions. Pure file sessions don't use capture.
    pub(crate) fn deny_capture(&self) {
        self.capture.send_replace(None);
        if let Ok(mut local) = self.local.lock() {
            local
                .resume
                .retain(|_, resume| !resume.access.video_enabled);
        }
    }

    pub(crate) fn share(&self) -> Option<Arc<Root>> {
        self.share.borrow().clone()
    }

    pub(crate) fn quick_session(&self, id: u64) -> Option<Arc<crate::quick_files::QuickSession>> {
        self.local.lock().ok()?.active.get(&id)?.quick.clone()
    }

    fn set_quick_files(&self, id: u64, mode: QuickFiles) {
        if let Ok(mut local) = self.local.lock()
            && let Some(active) = local.active.get_mut(&id)
            && active.connected
            && active.digest.is_some()
            && let Some(q) = &active.quick
            && q.change(mode)
        {
            active.access.quick_files = mode;
            if mode != QuickFiles::Both {
                active.manager = None;
                active.access.manager_scope = None;
                active
                    .abort_file
                    .send_modify(|stamp| *stamp = stamp.wrapping_add(1));
            }
            active.report("active", id);
        }
    }

    fn retire_quick_files(local: &mut LocalState) {
        for resume in local.resume.values_mut() {
            resume.access.quick_files = QuickFiles::Off;
            resume.access.manager_scope = None;
        }
        for (id, active) in &mut local.active {
            active.manager = None;
            active.access.manager_scope = None;
            if let Some(q) = active.quick.take() {
                q.stop();
                active.access.quick_files = QuickFiles::Off;
                active
                    .abort_file
                    .send_modify(|stamp| *stamp = stamp.wrapping_add(1));
                if active.connected {
                    active.report("active", *id)
                }
            }
        }
    }

    pub(crate) fn configure_inbox(&self, path: &str) {
        if self.inbox.send_if_modified(|previous| {
            if previous == path {
                return false;
            }
            path.clone_into(previous);
            true
        }) && let Ok(mut local) = self.local.lock()
        {
            Self::retire_inbox(&mut local);
        }
    }

    fn retire_inbox(local: &mut LocalState) {
        Self::retire_quick_files(local);
        local.pending.retain(|_, p| !p.delivery_only);
        local
            .active
            .retain(|_, s| !s.access.capabilities.includes(Capabilities::FILE_DROP));
        local
            .resume
            .retain(|_, s| !s.access.capabilities.includes(Capabilities::FILE_DROP));
    }

    pub(crate) fn inbox(&self) -> String {
        self.inbox.borrow().clone()
    }

    pub(crate) fn allows_control(&self) -> bool {
        self.permissions.borrow().0
    }

    // The approval prompt and the connected viewer must agree on whether a
    // fresh control request is meaningful. A view grant alone is not a fault.
    pub(crate) fn input_notice(
        &self,
        screen: bool,
        restriction: Option<InputRestriction>,
    ) -> Option<&'static str> {
        if !self.allows_control() {
            Some("input_disabled")
        } else if matches!(restriction, Some(InputRestriction::TrustedViewOnly)) {
            Some("input_view_only")
        } else if !screen {
            Some("input_requires_screen")
        } else if matches!(restriction, Some(InputRestriction::Unavailable)) {
            Some("input_unavailable")
        } else {
            None
        }
    }

    pub(crate) fn allows_files(&self, requested: Capabilities) -> bool {
        self.permissions
            .borrow()
            .1
            .intersection(requested)
            .any_files()
    }

    pub(crate) async fn fixture_interruption(&self) {
        #[cfg(debug_assertions)]
        if !self.persistent {
            let mut receiver = self.fixture_drop.subscribe();
            let _ = receiver.changed().await;
            return;
        }
        std::future::pending::<()>().await;
    }

    // Existing desktop and resume tests exercise the status-only contract.
    #[cfg(test)]
    pub(crate) async fn authorize(
        &self,
        incoming: Incoming,
        token: Option<&str>,
    ) -> Result<(u64, Access), StatusCode> {
        self.authorize_request(incoming, token, &[])
            .await
            .map_err(|error| match error {
                ApprovalError::Status(status) => status,
                ApprovalError::Files(_)
                | ApprovalError::UserDeclined
                | ApprovalError::ApprovalTimeout => StatusCode::FORBIDDEN,
            })
    }

    pub(crate) async fn authorize_request(
        &self,
        incoming: Incoming,
        token: Option<&str>,
        delivery: &[(String, Option<u64>)],
    ) -> Result<(u64, Access), ApprovalError> {
        events::ready().await;
        self.authorize_with_store(incoming, token, Store::open, delivery)
            .await
    }

    async fn authorize_with_store(
        &self,
        incoming: Incoming,
        token: Option<&str>,
        open_store: impl Fn() -> Result<Store, StoreError> + Clone + Send + 'static,
        delivery: &[(String, Option<u64>)],
    ) -> Result<(u64, Access), ApprovalError> {
        // Register before reading storage so revocation also wins against a
        // delayed trust lookup, unanswered prompt or pending handshake.
        let epoch = if let Some(controller) = &incoming.controller {
            let scope = incoming
                .remote
                .as_ref()
                .map_or("lan", |peer| peer.origin.as_str());
            let mut local = self
                .local
                .lock()
                .map_err(|_| StatusCode::SERVICE_UNAVAILABLE)?;
            local
                .controllers
                .retain(|_, sender| sender.receiver_count() > 0);
            Some(
                local
                    .controllers
                    .entry((scope.to_owned(), controller.encoded()))
                    .or_insert_with(|| watch::channel(()).0)
                    .subscribe(),
            )
        } else {
            None
        };
        let delivery_revision =
            (incoming.capabilities == Capabilities::FILE_DROP).then(|| self.inbox.subscribe());
        let changes = self.file_changes.subscribe();
        let quick_revision = incoming.quick_requested.then(|| QuickRevision {
            inbox: self.inbox.subscribe(),
            policy: self.file_policy.subscribe(),
        });
        let (id, mut access) = self
            .authorize_inner(
                incoming,
                token,
                open_store,
                delivery,
                epoch.clone(),
                quick_revision.clone(),
            )
            .await?;
        if !quick_revision.as_ref().is_some_and(QuickRevision::current) {
            access.quick_files = QuickFiles::Off;
        }
        access.quick_revision = quick_revision;
        access.allow_file_changes = access.capabilities.includes(Capabilities::FILE_WRITE)
            && *changes.borrow()
            && !changes.has_changed().unwrap_or(true)
            && (token.is_none() || access.allow_file_changes);
        if token.is_none() {
            access.delivery_revision = delivery_revision;
            access.controller_epoch = epoch;
        }
        if !access.valid_file_access() || revoked_controller(&access.controller_epoch) {
            return Err(StatusCode::FORBIDDEN.into());
        }
        Ok((id, access))
    }

    async fn authorize_inner(
        &self,
        incoming: Incoming,
        token: Option<&str>,
        open_store: impl Fn() -> Result<Store, StoreError> + Clone + Send + 'static,
        delivery: &[(String, Option<u64>)],
        controller_epoch: Option<watch::Receiver<()>>,
        quick_revision: Option<QuickRevision>,
    ) -> Result<(u64, Access), ApprovalError> {
        let Incoming {
            quick_requested,
            ip,
            request_input,
            can_input,
            capabilities,
            remote,
            controller,
            video_enabled,
        } = incoming;
        let revision = self.file_policy.subscribe();
        let file_policy = revision.borrow().clone();
        let managed = file_policy.is_some();
        let requested = if video_enabled && managed {
            capabilities.without(file_access::manager_bits())
        } else {
            capabilities
        };
        let deny = |issue| {
            if video_enabled {
                match issue {
                    FileSessionIssue::ApprovalTimeout => ApprovalError::ApprovalTimeout,
                    FileSessionIssue::Declined => ApprovalError::UserDeclined,
                    _ => ApprovalError::Status(StatusCode::FORBIDDEN),
                }
            } else {
                ApprovalError::Files(issue)
            }
        };
        let (allow_control, allowed) = *self.permissions.borrow();
        let can_input = video_enabled && can_input && allow_control;
        let grant = if request_input && can_input {
            Grant::Control
        } else {
            Grant::View
        };
        let capabilities = requested.intersection(allowed.with(Capabilities::SHELL));
        let capabilities = if can_input {
            capabilities
        } else {
            capabilities.without(Capabilities::TEXT)
        };
        let policy = *self.approval_policy.borrow();
        let quick_limit = if !quick_requested
            || !managed
            || grant != Grant::Control
            || requested.any_files()
            || requested.includes(Capabilities::SHELL)
            || !allowed.includes(Capabilities::FILE_DROP)
        {
            QuickFiles::Off
        } else if !matches!(file_policy, Some(FilePolicy::Unavailable))
            && (policy != ApprovalPolicy::PasswordAccess
                || (allowed.includes(Capabilities::FILE_READ)
                    && file_policy.as_ref().and_then(FilePolicy::binding).is_some()))
            && capabilities.includes(Capabilities::CLIPBOARD)
            && nexdesk_platform::Clipboard::media_supported()
        {
            QuickFiles::Both
        } else {
            QuickFiles::Receive
        };
        let id = self.next_request.fetch_add(1, Ordering::Relaxed);
        if let Some(token) = token {
            if token.len() != 43 {
                return Err(StatusCode::GONE.into());
            }
            let digest = token_digest(token);
            let mut local = self
                .local
                .lock()
                .map_err(|_| StatusCode::SERVICE_UNAVAILABLE)?;
            let now = Instant::now();
            local
                .resume
                .retain(|_, resume| resume.expires > now && resume.access.valid_file_access());
            let Some(resume) = local.resume.get(&digest) else {
                return Err(StatusCode::GONE.into());
            };
            if (remote.is_none() && resume.ip != ip)
                || resume.access.remote != remote
                || resume.access.controller.is_some() && resume.access.controller != controller
                || resume.access.video_enabled != video_enabled
                || resume.access.capabilities.includes(Capabilities::FILE_DROP)
                    != capabilities.includes(Capabilities::FILE_DROP)
                || !resume.access.permitted_by(*self.approval_policy.borrow())
            {
                return Err(StatusCode::GONE.into());
            }
            let mut access = resume.access.clone();
            let previous = access.capabilities;
            if !request_input || !can_input {
                access.input = Grant::View;
            }
            access.capabilities = access
                .capabilities
                .intersection(capabilities)
                .without(Capabilities::SHELL);
            if access.input != Grant::Control {
                access.capabilities = access.capabilities.without(Capabilities::TEXT);
            }
            // The new connection cannot inherit the previous clipboard or
            // per-connection decision, even during a concurrent revocation.
            access.quick_files = if access.approval == ApprovalPolicy::PasswordAccess
                && access.input == Grant::Control
            {
                access.quick_files.limited(quick_limit)
            } else {
                QuickFiles::Off
            };
            access.clipboard_media &= access.capabilities.includes(Capabilities::CLIPBOARD);
            if !access.capabilities.any_files() {
                access.files = None;
            } else if previous.without(access.capabilities).any_files() {
                access.files = Some(Arc::new(Mutex::new(TransferStore::default())));
            }
            let previous_id = resume.id;
            local.resume.remove(&digest);
            if let Some(lease) = &mut access.file_grant {
                let (stop, guard) = watch::channel(());
                lease.handoff = Some(guard);
                local
                    .file_handoffs
                    .retain(|_, stop| stop.receiver_count() > 0);
                local.file_handoffs.insert(previous_id, stop);
            }
            return Ok((id, access));
        }
        if !video_enabled && !capabilities.any_files() {
            return Err(ApprovalError::Files(FileSessionIssue::Disabled));
        }
        // The authenticated offer was checked before this point. Delivery
        // remains manifest-only even on a password-authorized connection.
        let delivery_only = capabilities.includes(Capabilities::FILE_DROP);
        let file_manager = managed && !video_enabled && !delivery_only;
        if file_manager && matches!(file_policy, Some(FilePolicy::Unavailable)) {
            return Err(deny(FileSessionIssue::ShareUnavailable));
        }
        let mut file_grant = file_manager.then(|| FileGrant::new(revision.clone()));
        let file_binding = file_policy
            .as_ref()
            .filter(|_| file_manager)
            .and_then(FilePolicy::binding);
        // Only the new policy can authorize a manager with a bound root or
        // receipt into the configured inbox. Never inherit a shell or prompt
        // for a missing/invalid root as though it were FullSystem.
        if managed
            && policy == ApprovalPolicy::PasswordAccess
            && !capabilities.includes(Capabilities::SHELL)
            && (video_enabled || file_binding.is_some() || (delivery_only && !delivery.is_empty()))
        {
            let mut approved = access(
                grant,
                capabilities,
                remote,
                controller,
                policy,
                video_enabled,
            );
            if video_enabled && grant == Grant::Control {
                approved.manager_scope =
                    Some((allowed.intersection(file_access::manager_bits()), revision));
            }
            approved.quick_files = quick_limit;
            approved.file_grant = file_grant;
            return Ok((id, approved));
        }
        if policy == ApprovalPolicy::Password
            && !file_manager
            && !delivery_only
            && !capabilities.includes(Capabilities::SHELL)
        {
            return Ok((
                id,
                access(
                    grant,
                    capabilities,
                    remote,
                    controller,
                    policy,
                    video_enabled,
                ),
            ));
        }
        if !video_enabled
            && !file_manager
            && !delivery_only
            && matches!(
                policy,
                ApprovalPolicy::Manual | ApprovalPolicy::TrustedDevices
            )
            && requested.any_files()
            && capabilities.includes(requested)
        {
            let local = self
                .local
                .lock()
                .map_err(|_| StatusCode::SERVICE_UNAVAILABLE)?;
            if let Some(desktop) = local.active.values().find(|active| {
                active.companion_for(ip, remote.as_ref(), controller.as_ref())
                    && active.access.capabilities.includes(requested)
            }) {
                return Ok((
                    id,
                    access(
                        Grant::View,
                        requested,
                        remote,
                        controller,
                        desktop.access.approval,
                        false,
                    ),
                ));
            }
        }
        let trust_devices = policy == ApprovalPolicy::TrustedDevices;
        let can_remember_files = self.persistent
            && trust_devices
            && file_binding.is_some()
            && capabilities.includes(Capabilities::FILE_READ);
        let can_enroll = (trust_devices && video_enabled && !delivery_only) || can_remember_files;
        let trusted_only = policy == ApprovalPolicy::TrustedOnly;
        let trust_epoch = self.revocation(remote.is_some());
        let scope = remote
            .as_ref()
            .map_or("lan", |identity| identity.origin.as_str());
        if self.persistent
            && (trust_devices || trusted_only)
            && let Some((kind, path, pinned)) = file_binding.clone()
            && let Some(identity) = controller.clone()
        {
            let mode = scope.to_owned();
            let open_store = open_store.clone();
            let stored = tokio::task::spawn_blocking(move || {
                open_store()?.file_controller_grant(
                    &mode,
                    &identity,
                    kind,
                    &path,
                    pinned.as_deref(),
                )
            })
            .await;
            if let Ok(Ok(Some((permitted, expiry)))) = stored
                && let granted = permitted.intersection(capabilities)
                && granted.includes(Capabilities::FILE_READ)
                && let Some(lease) = file_grant.clone().and_then(|g| g.with_expiry(expiry))
                && lease.valid()
            {
                let mut approved = access(Grant::View, granted, remote, controller, policy, false);
                approved.file_grant = Some(lease);
                return Ok((id, approved));
            }
        }
        if self.persistent
            && !file_manager
            && !delivery_only
            && (trust_devices || trusted_only)
            && let Some(identity) = controller.clone()
        {
            let mode = scope.to_owned();
            let open_store = open_store.clone();
            let stored = tokio::task::spawn_blocking(move || {
                open_store().and_then(|store| store.session_grant(&mode, &identity))
            })
            .await;
            if let Ok(Ok(Some((control, permitted, clipboard_media, quick_files)))) = stored
                && (grant == Grant::View || control)
                && permitted.includes(capabilities)
            {
                let mut accepted = access(
                    grant,
                    capabilities,
                    remote,
                    controller,
                    policy,
                    video_enabled,
                );
                accepted.quick_files = quick_files.limited(quick_limit);
                accepted.clipboard_media &= clipboard_media;
                // In trusted-only mode a fresh request would be refused without
                // a prompt. Preserve this restriction across view resumes.
                accepted.trusted_view_only = video_enabled && trusted_only && !control;
                return Ok((id, accepted));
            }
        }
        if trusted_only {
            return Err(deny(FileSessionIssue::TrustedOnly));
        }
        let ask_file_access = file_manager && matches!(file_policy, Some(FilePolicy::Ask));
        let (send, receive) = oneshot::channel();
        {
            let mut local = self
                .local
                .lock()
                .map_err(|_| StatusCode::SERVICE_UNAVAILABLE)?;
            if revoked_controller(&controller_epoch) {
                return Err(StatusCode::FORBIDDEN.into());
            }
            let current = *self.approval_policy.borrow();
            if current == ApprovalPolicy::TrustedOnly {
                return Err(deny(FileSessionIssue::TrustedOnly));
            }
            // A concurrent settings change can retire the old prompt before
            // this request is registered. Do not enqueue it under a new rule.
            if (file_manager || delivery_only) && current != policy {
                return Err(StatusCode::FORBIDDEN.into());
            }
            if file_grant.as_ref().is_some_and(|lease| !lease.valid()) {
                return Err(deny(FileSessionIssue::ShareUnavailable));
            }
            local.pending.insert(
                id,
                PendingApproval {
                    directory: remote.is_some(),
                    controller_epoch: controller_epoch.clone(),
                    file_manager,
                    delivery_only,
                    confirm_file_access: ask_file_access,
                    send,
                },
            );
        }
        let _prompt = Prompt { owner: self, id };
        let displays = video_enabled
            && matches!(
                self.capture(),
                Some(CaptureTarget::Source {
                    kind: CaptureKind::Screen,
                    ..
                })
            );
        let mut event = json!({"event":"request", "request":id, "peer":ip.to_string(),
            "request_input":request_input, "can_input":can_input, "displays":displays, "capabilities":capabilities,
            "mode": if remote.is_some() {"id"} else {"lan"}, "video_enabled": video_enabled});
        if video_enabled
            && request_input
            && !can_input
            && let Some(notice) = self.input_notice(displays, Some(InputRestriction::Unavailable))
        {
            event["input_notice"] = json!(notice);
        }
        if quick_limit != QuickFiles::Off {
            event["quick_limit"] = json!(quick_limit);
        }
        if !delivery.is_empty() {
            event["delivery"] = json!(delivery);
            event["inbox"] = json!(self.inbox());
        } else if file_manager && let Some(files) = file_policy {
            event["share"] = json!(files.label());
            event["ask_file_access"] = json!(ask_file_access);
            event["can_remember_files"] = json!(can_remember_files && controller.is_some());
        } else if !video_enabled && let Some(root) = self.share() {
            // This label is local only. An empty display path represents all mounts.
            event["share"] = json!(root.display_path(&Default::default()));
        }
        if can_enroll && let Some(identity) = &controller {
            event["controller"] = json!(identity.encoded());
        }
        report(event);
        let approval = match tokio::time::timeout(CONSENT_TIME, receive).await {
            Ok(Ok(approval)) => approval,
            // A prompt withdrawn by the host is neither a timeout nor an explicit denial.
            Ok(Err(_)) => return Err(StatusCode::FORBIDDEN.into()),
            Err(_) => return Err(deny(FileSessionIssue::ApprovalTimeout)),
        };
        let input = match approval.decision {
            Decision::Deny => return Err(deny(FileSessionIssue::Declined)),
            Decision::Control => grant,
            Decision::View => Grant::View,
        };
        let mut accepted = approval.capabilities.intersection(capabilities);
        if input != Grant::Control {
            accepted = accepted.without(Capabilities::TEXT);
        }
        if !video_enabled && !accepted.any_files() {
            return Err(deny(FileSessionIssue::Declined));
        }
        let quick_files = if input == Grant::Control {
            let grant = approval.quick_files.limited(quick_limit);
            if accepted.includes(Capabilities::CLIPBOARD) {
                grant
            } else {
                grant.limited(QuickFiles::Receive)
            }
        } else {
            QuickFiles::Off
        };
        if can_enroll
            && approval.remember_controller
            && let Some(identity) = controller.clone()
        {
            let mode = scope.to_owned();
            let changes = self.trust_changes.clone();
            let lease = file_grant.clone();
            let saved = tokio::task::spawn_blocking(move || {
                let _guard = changes
                    .lock()
                    .map_err(|_| nexdesk_store::StoreError::Invalid)?;
                if trust_epoch.has_changed().unwrap_or(true)
                    || revoked_controller(&controller_epoch)
                    || lease.as_ref().is_some_and(|grant| !grant.valid())
                {
                    return Err(StoreError::Invalid);
                }
                let store = open_store()?;
                if let Some((kind, path, pinned)) = file_binding {
                    return store
                        .trust_file_controller(
                            &mode,
                            &identity,
                            kind,
                            &path,
                            pinned.as_deref(),
                            accepted,
                        )
                        .map(Some);
                }
                store
                    .trust_session_checked(
                        &mode,
                        &identity,
                        input == Grant::Control,
                        accepted
                            .without(Capabilities::SHELL)
                            .without(file_access::manager_bits()),
                        nexdesk_platform::Clipboard::media_supported(),
                        |settings| {
                            if quick_revision
                                .as_ref()
                                .is_some_and(|revision| revision.matches(settings))
                            {
                                quick_files
                            } else {
                                QuickFiles::Off
                            }
                        },
                    )
                    .map(|_| None)
            })
            .await;
            match saved {
                Ok(Ok(Some(end))) => {
                    file_grant = Some(
                        file_grant
                            .and_then(|lease| lease.with_expiry(end))
                            .ok_or(StatusCode::FORBIDDEN)?,
                    );
                }
                Ok(Ok(None)) => {}
                _ => report(json!({"event":"issue", "code":"trust_store"})),
            }
        }
        let mut granted = access(
            input,
            accepted,
            remote,
            controller,
            ApprovalPolicy::Manual,
            video_enabled,
        );
        granted.quick_files = quick_files;
        granted.file_grant = file_grant;
        if !delivery.is_empty() && accepted == Capabilities::FILE_DROP {
            granted.save_to = approval.save_to.filter(|path| !path.is_empty());
        }
        Ok((id, granted))
    }

    pub(crate) fn begin(
        &self,
        id: u64,
        ip: IpAddr,
        mut access: Access,
        epoch: u64,
    ) -> Result<Zeroizing<String>, StatusCode> {
        let mut local = self
            .local
            .lock()
            .map_err(|_| StatusCode::SERVICE_UNAVAILABLE)?;
        let (allow_control, allowed) = *self.permissions.borrow();
        if *self.revoked[usize::from(access.remote.is_some())].borrow() != epoch
            || revoked_controller(&access.controller_epoch)
            || !access.valid_file_access()
            || access.allow_file_changes && !*self.file_changes.borrow()
            || !access.permitted_by(*self.approval_policy.borrow())
            || (!allow_control && access.input == Grant::Control)
            || !allowed
                .with(Capabilities::SHELL)
                .includes(access.capabilities)
        {
            return Err(StatusCode::FORBIDDEN);
        }
        let mut token = Zeroizing::new([0; 32]);
        SystemRandom::new()
            .fill(&mut *token)
            .map_err(|_| StatusCode::SERVICE_UNAVAILABLE)?;
        let token = Zeroizing::new(BASE64.encode(token.as_slice()));
        let managed = self.file_policy.subscribe();
        let quick = if let Some(revision) = access.quick_revision.take()
            && access.video_enabled
            && access.input == Grant::Control
            && !access.capabilities.any_files()
            && !access.capabilities.includes(Capabilities::SHELL)
            && managed.borrow().is_some()
            && allowed.includes(Capabilities::FILE_DROP)
        {
            if !revision.current() {
                access.quick_files = QuickFiles::Off;
            }
            let limit = if (access.approval != ApprovalPolicy::PasswordAccess
                || (allowed.includes(Capabilities::FILE_READ)
                    && managed
                        .borrow()
                        .as_ref()
                        .and_then(FilePolicy::binding)
                        .is_some()))
                && access.clipboard_media
                && access.capabilities.includes(Capabilities::CLIPBOARD)
                && nexdesk_platform::Clipboard::media_supported()
                && !matches!(*managed.borrow(), Some(FilePolicy::Unavailable))
            {
                QuickFiles::Both
            } else {
                QuickFiles::Receive
            };
            Some(Arc::new(crate::quick_files::QuickSession::new(
                id,
                access.quick_files,
                limit,
                self.inbox.subscribe(),
                managed.clone(),
            )))
        } else {
            None
        };
        let manager = file_access::ManagerLink::new(&access, allowed, &managed, &token)?;
        let session = Active {
            manager,
            quick,
            digest: Some(token_digest(&token)),
            ip,
            access,
            connected: false,
            abort_file: watch::channel(0).0,
            lifetime: watch::channel(0).0,
        };
        // Make startup revocable in the UI without announcing a working link.
        session.report("starting", id);
        local.active.insert(id, session);
        Ok(token)
    }

    pub(crate) fn file_abort(&self, id: u64) -> Option<watch::Receiver<u64>> {
        let local = self.local.lock().ok()?;
        Some(local.active.get(&id)?.abort_file.subscribe())
    }

    fn abort_file_transfer(&self, id: u64) {
        if let Ok(local) = self.local.lock()
            && let Some(active) = local.active.get(&id)
            && active.digest.is_some()
        {
            active
                .abort_file
                .send_modify(|stamp| *stamp = stamp.wrapping_add(1));
        }
    }

    pub(crate) fn control_ready(&self, id: u64, connected: bool) -> bool {
        if let Ok(mut local) = self.local.lock()
            && let Some(session) = local.active.get_mut(&id)
        {
            if connected && !session.connected {
                session.report("active", id);
            }
            if session.connected && !connected {
                session.manager = None;
            }
            session.connected = connected && session.digest.is_some();
            if session.connected && session.access.video_enabled {
                local.lock_after_resume = None;
            }
            return true;
        }
        false
    }

    pub(crate) async fn end(
        self: &Arc<Self>,
        id: u64,
        resumable: bool,
        directory: bool,
        lock_on_disconnect: Option<bool>,
        slot: SessionSlot,
        lock_screen: impl FnOnce() -> bool + Send + 'static,
    ) {
        let lock_requested = slot.video_enabled && lock_on_disconnect == Some(true);
        let now = Instant::now();
        let deadline = now + RESUME_TIME;
        let mut expire = None;
        if let Ok(mut local) = self.local.lock() {
            let previous = local.active.remove(&id);
            if resumable
                && let Some(mut previous) = previous
                && let Some(digest) = previous.digest
            {
                if slot.video_enabled && lock_on_disconnect.is_some() {
                    previous.access.lock_on_disconnect = lock_on_disconnect;
                }
                local.resume.retain(|_, resume| resume.expires > now);
                local.resume.insert(
                    digest,
                    Resume {
                        id,
                        ip: previous.ip,
                        access: previous.access,
                        expires: deadline,
                    },
                );
                if local.resume.len() > MAX_RESUMES
                    && let Some(oldest) = local
                        .resume
                        .iter()
                        .min_by_key(|(_, resume)| {
                            (resume.access.video_enabled, resume.expires, resume.id)
                        })
                        .map(|(key, _)| *key)
                {
                    local.resume.remove(&oldest);
                }
                if local.resume.contains_key(&digest) {
                    if lock_requested {
                        // The token can be consumed before the new desktop transport is ready.
                        local.lock_after_resume = Some(id);
                    }
                    expire = Some(digest);
                }
            }
        }
        let _slot = if let Some(digest) = expire {
            let owner = Arc::downgrade(self);
            tokio::spawn(async move {
                sleep_until(deadline).await;
                if let Some(owner) = owner.upgrade() {
                    owner.expire_resume(digest, id, lock_screen).await;
                }
            });
            Some(slot.permit)
        } else if lock_requested {
            lock_with_slot(slot.permit, lock_screen).await
        } else {
            Some(slot.permit)
        };
        report(json!({"event":"ended", "request":id}));
        drop(_slot);
        // Never hold a desktop permit, a lock, or a Tokio worker waiting for
        // SQLite. A quick disconnect must not write "ended" before "connected".
        let outcome = match slot.history {
            SessionHistory::Starting => "transport",
            SessionHistory::Revoked => "revoked",
            SessionHistory::Connected(write) => {
                if let Some(write) = write {
                    let _ = write.await;
                }
                "ended"
            }
        };
        self.record(directory, outcome);
    }

    async fn expire_resume(
        &self,
        digest: [u8; 32],
        id: u64,
        lock_screen: impl FnOnce() -> bool + Send + 'static,
    ) {
        let pending_lock = if let Ok(mut local) = self.local.lock() {
            local.resume.remove(&digest);
            local.lock_after_resume == Some(id)
        } else {
            false
        };
        if !pending_lock {
            return;
        }
        let Ok(slot) = self.desktop_slot.clone().acquire_owned().await else {
            return;
        };
        // A controller may have established a new session while we were
        // waiting for the desktop permit. Recheck with the permit held.
        let lock = match self.local.lock() {
            Ok(mut local) if local.lock_after_resume == Some(id) => {
                local.lock_after_resume = None;
                true
            }
            _ => false,
        };
        if lock {
            lock_with_slot(slot, lock_screen).await;
        }
    }

    pub(crate) fn record(
        &self,
        directory: bool,
        outcome: &'static str,
    ) -> Option<tokio::task::JoinHandle<()>> {
        self.persistent.then(|| {
            tokio::task::spawn_blocking(move || {
                let mode = if directory { "id" } else { "lan" };
                let _ = nexdesk_store::Store::shared()
                    .and_then(|store| store.record_session("incoming", mode, outcome));
            })
        })
    }

    pub(crate) fn configure_approval(&self, policy: ApprovalPolicy) {
        let policy = if !self.persistent && policy == ApprovalPolicy::TrustedDevices {
            ApprovalPolicy::Manual
        } else {
            policy
        };
        if let Ok(mut local) = self.local.lock() {
            let previous = self.approval_policy.send_replace(policy);
            if policy == ApprovalPolicy::TrustedOnly {
                local.pending.clear();
            } else if previous != policy {
                // Close stale file dialogs even with no active desktop. A new
                // request must authenticate under the new policy.
                local
                    .pending
                    .retain(|_, pending| !pending.file_manager && !pending.delivery_only);
            }
            for directory in [false, true] {
                if local
                    .active
                    .values()
                    .map(|active| &active.access)
                    .chain(local.resume.values().map(|resume| &resume.access))
                    .any(|access| {
                        access.remote.is_some() == directory && !access.permitted_by(policy)
                    })
                {
                    self.revoke_mode_locked(&mut local, directory);
                }
            }
        }
    }

    pub(crate) fn configure_permissions(&self, permissions: nexdesk_store::DesktopPermissions) {
        if self
            .file_changes
            .send_replace(permissions.allow_file_changes)
            != permissions.allow_file_changes
        {
            self.invalidate_files();
        }
        let next = (permissions.allow_control, permissions.allowed_capabilities);
        let (control, caps) = self.permissions.send_replace(next);
        let files = file_access::manager_bits();
        let drop = Capabilities::FILE_DROP;
        if caps.includes(drop) && !next.1.includes(drop) {
            self.inbox.send_modify(|_| {});
        }
        if (control && !next.0) || !next.1.includes(caps.without(files.with(drop))) {
            self.revoke();
            return;
        }
        if caps.includes(drop)
            && !next.1.includes(drop)
            && let Ok(mut local) = self.local.lock()
        {
            Self::retire_inbox(&mut local);
        }
        if !next.1.includes(caps.intersection(files)) {
            if self.file_policy.borrow().is_some() {
                self.invalidate_files();
            } else {
                self.revoke();
            }
        }
    }

    pub(crate) fn configure_encoding(&self, preference: EncodingPreference) {
        self.encoding.send_replace(Some(preference));
    }

    pub(crate) fn encoding(&self) -> Option<EncodingPreference> {
        *self.encoding.borrow()
    }

    fn revoke(&self) {
        drop(self.revoke_with_lock(nexdesk_platform::lock_screen));
    }

    fn revoke_with_lock(
        &self,
        lock_screen: impl FnOnce() -> bool + Send + 'static,
    ) -> Option<tokio::task::JoinHandle<bool>> {
        let lock = {
            let mut local = self.local.lock().ok()?;
            for revoked in &self.revoked {
                revoked.send_modify(|epoch| *epoch = epoch.wrapping_add(1));
            }
            local.pending.clear();
            local.active.clear();
            local.resume.clear();
            local.lock_after_resume.take().is_some()
        };
        lock.then(|| tokio::task::spawn_blocking(lock_screen))
    }

    pub(crate) fn revoke_mode(&self, directory: bool) {
        if let Ok(mut local) = self.local.lock() {
            self.revoke_mode_locked(&mut local, directory);
        }
    }

    fn revoke_controller(
        &self,
        scope: &str,
        controller: &ControllerIdentity,
    ) -> Result<(), StoreError> {
        let mut local = self.local.lock().map_err(|_| StoreError::Invalid)?;
        local
            .controllers
            .remove(&(scope.to_owned(), controller.encoded()));
        local
            .pending
            .retain(|_, pending| !revoked_controller(&pending.controller_epoch));
        local
            .active
            .retain(|_, active| !revoked_controller(&active.access.controller_epoch));
        local
            .resume
            .retain(|_, resume| !revoked_controller(&resume.access.controller_epoch));
        Ok(())
    }

    fn revoke_mode_locked(&self, local: &mut LocalState, directory: bool) {
        self.revoked[usize::from(directory)].send_modify(|epoch| *epoch = epoch.wrapping_add(1));
        local
            .pending
            .retain(|_, pending| pending.directory != directory);
        local
            .active
            .retain(|_, active| active.access.remote.is_some() != directory);
        local
            .resume
            .retain(|_, resume| resume.access.remote.is_some() != directory);
    }

    pub(crate) fn clear_resume(&self, directory: bool) {
        if let Ok(mut local) = self.local.lock() {
            local
                .resume
                .retain(|_, resume| resume.access.remote.is_some() != directory);
            for active in local
                .active
                .values_mut()
                .filter(|session| session.access.remote.is_some() == directory)
            {
                active.manager = None;
                active.digest = None;
                active.connected = false;
            }
        }
    }

    /// A resource refresh must not revoke a running file transfer, or move
    /// a live desktop to another screen. The next video handshake reads the
    /// target only after it holds the same slot.
    pub(crate) fn refresh_capture(&self, target: Option<CaptureTarget>) -> bool {
        if target == self.capture() {
            return true;
        }
        let Ok(_slot) = self.reserve(true) else {
            return false;
        };
        let Ok(mut local) = self.local.lock() else {
            return false;
        };
        local
            .resume
            .retain(|_, resume| !resume.access.video_enabled);
        self.capture.send_replace(target);
        true
    }

    pub(crate) fn configure_shared(
        &self,
        target: Option<Option<CaptureTarget>>,
        share: Option<Option<Arc<Root>>>,
    ) {
        let target = target.filter(|target| *target != self.capture());
        let changed = target.is_some() || share.is_some();
        if let Some(target) = target {
            self.capture.send_replace(target);
        }
        if let Some(share) = share {
            self.share.send_replace(share);
        }
        if changed {
            self.revoke();
        }
    }

    pub(crate) fn listen_local(
        self: Arc<Self>,
        host: Arc<Host>,
        shutdown: watch::Sender<bool>,
        managed: bool,
    ) {
        let (send, mut receive) = mpsc::channel(16);
        let reader = std::thread::Builder::new()
            .name("nexdesk-local-ipc".into())
            .spawn(move || {
                let mut stdin = io::stdin().lock();
                let mut line = Vec::with_capacity(256);
                while let Some(size) = read_command(&mut stdin, &mut line) {
                    if size == CommandSize::TooLarge {
                        report(json!({"error":"command_too_large"}));
                        continue;
                    }
                    let command = serde_json::from_slice::<LocalCommand>(&line);
                    zeroize::Zeroize::zeroize(line.as_mut_slice());
                    if let Ok(command) = command
                        && send.blocking_send(command).is_err()
                    {
                        break;
                    }
                    line.clear();
                }
            });
        if reader.is_err() {
            let _ = shutdown.send(true);
            return;
        }
        // A single ordered worker owns ManagedReceivers. Never wait for
        // settings, credential rotation or display probes in the approval loop.
        let (settings, mut queued) = mpsc::channel(16);
        let mut shutdown_in = shutdown.subscribe();
        let owner = self.clone();
        let worker = tokio::spawn(async move {
            let mut receivers = managed.then(ManagedReceivers::default);
            while let Some(command) = queued.recv().await {
                match command {
                    LocalCommand::ApplySettings { config } => {
                        if let Some(receivers) = &mut receivers {
                            receivers.apply(&owner, &host, *config).await;
                        }
                    }
                    LocalCommand::EnrollDirectory {
                        request,
                        generation,
                        origin,
                        key,
                    } => {
                        let key = zeroize::Zeroizing::new(key);
                        let ok = receivers
                            .as_ref()
                            .is_some_and(|state| state.enroll(generation, &origin, key));
                        report(json!({"event":"settings_result","request":request,"ok":ok}));
                    }
                    LocalCommand::SettingsStatus { request } => {
                        if let Some(status) = receivers
                            .as_ref()
                            .and_then(|state| state.settings_status(request))
                        {
                            report(status);
                        }
                    }
                    #[cfg(target_os = "macos")]
                    LocalCommand::PermissionStatus { request } => {
                        if managed {
                            // A slow TCC service must not hold up approval or revocation.
                            tokio::task::spawn_blocking(move || {
                                let mut event = crate::mac_permission_status();
                                event["event"] = json!("permission_status");
                                event["request"] = json!(request);
                                report(event);
                            });
                        }
                    }
                    LocalCommand::RefreshSource { request, source } => {
                        if let Some(receivers) = &mut receivers {
                            receivers.refresh_source(&owner, request, source).await;
                        }
                    }
                    LocalCommand::RevokeController {
                        request,
                        scope,
                        identity,
                    } => {
                        let owner = owner.clone();
                        let result = tokio::task::spawn_blocking(move || {
                            let _guard = owner
                                .trust_changes
                                .lock()
                                .map_err(|_| nexdesk_store::StoreError::Invalid)?;
                            let identity = ControllerIdentity::parse(&identity)?;
                            nexdesk_store::Store::shared()?.revoke_controller(&scope, &identity)?;
                            owner.revoke_controller(&scope, &identity)
                        })
                        .await;
                        let ok = matches!(result, Ok(Ok(())));
                        report(json!({"event":"settings_result", "request":request, "ok":ok}));
                    }
                    LocalCommand::Configure { source, path } => {
                        let selected = tokio::task::spawn_blocking(move || {
                            let target = capture_target(&source)?;
                            let root = if path.is_empty() {
                                None
                            } else {
                                Some(Arc::new(Root::open(&PathBuf::from(path)).ok()?))
                            };
                            Some((target, root))
                        })
                        .await;
                        if let Ok(Some((target, root))) = selected {
                            owner.configure_shared(Some(Some(target)), Some(root));
                            report(json!({"event":"configure_result", "ok":true}));
                        } else {
                            report(json!({"event":"configure_result", "ok":false}));
                        }
                    }
                    LocalCommand::SetSource { source } => {
                        let selection = source.clone();
                        if let Ok(Some(target)) =
                            tokio::task::spawn_blocking(move || capture_target(&selection)).await
                        {
                            owner.configure_shared(Some(Some(target)), None);
                            report(json!({"event":"source_result", "source":source, "ok":true}));
                        } else {
                            report(json!({"event":"source_result", "source":source, "ok":false}));
                        }
                    }
                    #[cfg(debug_assertions)]
                    LocalCommand::FixtureDropTransport => {
                        if !owner.persistent {
                            owner
                                .fixture_drop
                                .send_modify(|value| *value = value.wrapping_add(1));
                        }
                    }
                    LocalCommand::Rotate {
                        directory,
                        request,
                        password,
                    } => {
                        let chosen = password
                            .map(|password| {
                                let password = zeroize::Zeroizing::new(password);
                                AccessCode::parse(password.as_bytes())
                            })
                            .transpose();
                        let Ok(chosen) = chosen else {
                            if let Some(request) = request {
                                report(
                                    json!({"event":"settings_result", "request":request, "error":"invalid_code"}),
                                );
                            }
                            continue;
                        };
                        let config_host = host.clone();
                        let persist = owner.persistent;
                        match tokio::task::spawn_blocking(move || {
                            config_host.rotate(persist, directory, chosen)
                        })
                        .await
                        {
                            Ok(Ok(code)) => {
                                owner.revoke_mode(directory);
                                report(
                                    json!({"event":"code", "code":code_text(&code), "directory":directory}),
                                );
                                if let Some(request) = request {
                                    report(
                                        json!({"event":"settings_result", "request":request, "ok":true}),
                                    );
                                }
                            }
                            _ if request.is_some() => report(
                                json!({"event":"settings_result", "request":request, "error":"credential_store"}),
                            ),
                            _ => report(json!({"event":"issue", "code":"credential_store"})),
                        }
                    }
                    LocalCommand::PasswordPolicy {
                        directory,
                        mode,
                        password,
                        request,
                    } => {
                        let password = password
                            .map(|password| {
                                let password = zeroize::Zeroizing::new(password);
                                ConnectionSecret::parse(
                                    password.as_bytes(),
                                    CredentialKind::Security,
                                )
                            })
                            .transpose();
                        if !owner.persistent {
                            report(
                                json!({"event":"settings_result", "request":request, "error":"credential_store"}),
                            );
                            continue;
                        }
                        let Ok(password) = password else {
                            report(
                                json!({"event":"settings_result", "request":request, "error":"invalid_security_password"}),
                            );
                            continue;
                        };
                        let config_host = host.clone();
                        match tokio::task::spawn_blocking(move || {
                            config_host.configure_authentication(directory, mode, password)
                        })
                        .await
                        {
                            Ok(Ok((mode, configured))) => {
                                owner.revoke_mode(directory);
                                report_password_policy(directory, mode, configured);
                                report(
                                    json!({"event":"settings_result", "request":request, "ok":true}),
                                );
                            }
                            _ => report(
                                json!({"event":"settings_result", "request":request, "error":"credential_store"}),
                            ),
                        }
                    }
                    LocalCommand::ReloadDirectoryProxy => {
                        host.proxy_revision.send_replace(());
                    }
                    _ => unreachable!("urgent commands are handled by the dispatcher"),
                }
            }
        });
        tokio::spawn(async move {
            loop {
                let command = tokio::select! {
                    _ = shutdown_in.changed() => None,
                    command = async { events::ready().await; receive.recv().await } => command,
                };
                match command {
                    Some(LocalCommand::Decide {
                        request,
                        decision,
                        save_to,
                        capabilities,
                        remember_controller,
                        quick_files,
                        confirm_file_access,
                    }) => {
                        if let Ok(mut local) = self.local.lock()
                            && let Some(pending) = local.pending.remove(&request)
                        {
                            let _ = pending.send.send(Approval {
                                decision: if pending.confirm_file_access && !confirm_file_access {
                                    Decision::Deny
                                } else {
                                    decision
                                },
                                save_to,
                                quick_files,
                                capabilities,
                                remember_controller,
                            });
                        }
                    }
                    Some(LocalCommand::SetQuickFiles { session, mode }) => {
                        self.set_quick_files(session, mode)
                    }
                    Some(LocalCommand::Revoke) => self.revoke(),
                    Some(LocalCommand::StopFileAccess { session }) => {
                        self.stop_file_access(session)
                    }
                    Some(LocalCommand::AbortFileTransfer { session }) => {
                        self.abort_file_transfer(session);
                    }
                    Some(LocalCommand::Stop) | None => break,
                    Some(command) => match settings.try_send(command) {
                        Ok(()) => {}
                        Err(mpsc::error::TrySendError::Full(_)) => {
                            report(json!({"error":"command_queue_full"}))
                        }
                        Err(mpsc::error::TrySendError::Closed(_)) => break,
                    },
                }
            }
            worker.abort();
            let _ = worker.await;
            // Let a pending disconnect lock finish before signalling shutdown.
            if let Some(lock) = self.revoke_with_lock(nexdesk_platform::lock_screen) {
                let _ = lock.await;
            }
            let _ = shutdown.send(true);
        });
    }
}

fn report_password_policy(directory: bool, mode: nexdesk_store::PasswordMode, configured: bool) {
    report(
        json!({"event":"password_policy", "directory":directory, "mode":mode, "configured":configured}),
    );
}

struct Prompt<'a> {
    owner: &'a DesktopHost,
    id: u64,
}

impl Drop for Prompt<'_> {
    fn drop(&mut self) {
        if let Ok(mut local) = self.owner.local.lock() {
            local.pending.remove(&self.id);
        }
        report(json!({"event":"request_closed", "request":self.id}));
    }
}

#[derive(Debug, PartialEq)]
enum CommandSize {
    Valid,
    TooLarge,
}

fn read_command(stdin: &mut impl BufRead, line: &mut Vec<u8>) -> Option<CommandSize> {
    loop {
        let bytes = stdin.fill_buf().ok()?;
        if bytes.is_empty() {
            return None;
        }
        let newline = bytes.iter().position(|byte| *byte == b'\n');
        let length = newline.map_or(bytes.len(), |i| i + 1);
        if line.len() + length > 12 * 1024 {
            zeroize::Zeroize::zeroize(line);
            stdin.skip_until(b'\n').ok()?;
            return Some(CommandSize::TooLarge);
        }
        line.extend_from_slice(&bytes[..length]);
        stdin.consume(length);
        if newline.is_some() {
            return Some(CommandSize::Valid);
        }
    }
}

async fn lock_with_slot(
    slot: OwnedSemaphorePermit,
    lock_screen: impl FnOnce() -> bool + Send + 'static,
) -> Option<OwnedSemaphorePermit> {
    // Keep the desktop reserved even if the async caller is canceled.
    tokio::task::spawn_blocking(move || {
        lock_screen();
        slot
    })
    .await
    .ok()
}

fn token_digest(token: &str) -> [u8; 32] {
    let mut result = [0; 32];
    result.copy_from_slice(digest::digest(&digest::SHA256, token.as_bytes()).as_ref());
    result
}

pub(crate) fn capture_target(source: &str) -> Option<CaptureTarget> {
    probe_capture_target(source).ok().flatten()
}

pub(crate) fn probe_capture_target(source: &str) -> Result<Option<CaptureTarget>, &'static str> {
    #[cfg(any(target_os = "macos", target_os = "linux"))]
    if source == "picker" {
        return Ok(Some(CaptureTarget::SystemPicker));
    }
    #[cfg(target_os = "macos")]
    if !nexdesk_platform::screen_recording_allowed() {
        return Err("recording_denied");
    }
    let Some(id) = source
        .strip_prefix("screen:")
        .and_then(|id| id.parse().ok())
    else {
        return Ok(None);
    };
    Ok(capture_sources(CaptureKind::Screen)
        .map_err(|_| "discovery")?
        .iter()
        .any(|display| display.id == id)
        .then_some(CaptureTarget::Source {
            kind: CaptureKind::Screen,
            id,
        }))
}

fn code_text(code: &AccessCode) -> &str {
    std::str::from_utf8(code.as_bytes()).unwrap_or_default()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn oversized_command_drains_only_that_line() {
        let mut input = vec![b'x'; 32 * 1024];
        input.extend_from_slice(b"\n{\"command\":\"revoke\"}\n");
        let mut stdin = io::BufReader::with_capacity(127, input.as_slice());
        let mut line = Vec::new();
        assert_eq!(
            read_command(&mut stdin, &mut line),
            Some(CommandSize::TooLarge)
        );
        assert!(line.is_empty());
        assert_eq!(
            read_command(&mut stdin, &mut line),
            Some(CommandSize::Valid)
        );
        assert!(matches!(
            serde_json::from_slice(&line),
            Ok(LocalCommand::Revoke)
        ));
        assert_eq!(read_command(&mut stdin, &mut line), None);
    }

    #[test]
    fn source_refresh_preserves_file_sessions_and_waits_for_video() -> Result<(), StatusCode> {
        let host = DesktopHost::new(CaptureTarget::Pattern, false, None);
        let revoked = host.revocation(true);
        let _file = host.reserve(false)?;
        let video = host.reserve(true)?;
        assert!(!host.refresh_capture(None));
        assert_eq!(host.capture(), Some(CaptureTarget::Pattern));
        drop(video);
        assert!(host.refresh_capture(None));
        assert!(host.capture().is_none());
        assert!(host.refresh_capture(Some(CaptureTarget::Pattern)));
        let _video = host.reserve(true)?;
        let capture = host.capture_changes();
        host.deny_capture();
        assert!(matches!(capture.has_changed(), Ok(true)));
        assert!(host.capture().is_none());
        assert!(matches!(revoked.has_changed(), Ok(false)));
        Ok(())
    }

    fn incoming(video_enabled: bool, capabilities: Capabilities) -> Incoming {
        Incoming {
            ip: IpAddr::from([127, 0, 0, 1]),
            quick_requested: false,
            request_input: false,
            can_input: false,
            capabilities,
            remote: None,
            controller: None,
            video_enabled,
        }
    }

    async fn approve_manager(
        host: &DesktopHost,
        controller: Option<ControllerIdentity>,
    ) -> (u64, Access) {
        let request = Incoming {
            controller,
            ..incoming(false, file_access::manager_bits())
        };
        let pending = host.authorize(request, None);
        tokio::pin!(pending);
        assert!(futures_util::poll!(&mut pending).is_pending());
        let prompt = {
            let mut local = host.local.lock().unwrap();
            let id = *local.pending.keys().next().unwrap();
            local.pending.remove(&id).unwrap()
        };
        assert!(prompt.file_manager);
        assert_eq!(
            prompt.confirm_file_access,
            matches!(*host.file_policy.borrow(), Some(FilePolicy::Ask))
        );
        assert!(
            prompt
                .send
                .send(Approval {
                    decision: Decision::View,
                    save_to: None,
                    capabilities: Capabilities::FILE_READ,
                    quick_files: QuickFiles::Off,
                    remember_controller: false,
                })
                .is_ok()
        );
        pending.await.unwrap()
    }

    #[tokio::test]
    async fn verified_password_links_files_to_a_live_control_session_only() -> Result<(), StatusCode>
    {
        let host = DesktopHost::new(CaptureTarget::Pattern, false, None);
        host.configure_files(FilePolicy::Full);
        host.configure_approval(ApprovalPolicy::PasswordAccess);
        let video = Incoming {
            quick_requested: true,
            request_input: true,
            can_input: true,
            ..incoming(true, Capabilities::CLIPBOARD)
        };
        let ip = video.ip;
        let (id, access) = host.authorize(video, None).await?;
        assert_ne!(access.quick_files, QuickFiles::Off);
        assert!(!access.capabilities.any_files());
        host.begin(id, ip, access, 0)?;
        let (key, bits) = host.manager_hint(id).unwrap();
        assert_eq!(bits, file_access::manager_bits());
        let (fid, mut files) = host.authorize(incoming(false, bits), None).await?;
        assert!(!files.allow_file_changes);
        assert!(host.bind_manager(&mut files, Some(key), ip).is_err());
        assert!(host.control_ready(id, true));
        assert!(
            host.bind_manager(&mut files, Some(key), [127, 0, 0, 2].into())
                .is_err()
        );
        assert!(host.bind_manager(&mut files, Some(!key), ip).is_err());
        let mut other_controller = files.clone();
        other_controller.controller =
            Some(ControllerIdentity::parse(&BASE64.encode([7; 32])).unwrap());
        assert!(
            host.bind_manager(&mut other_controller, Some(key), ip)
                .is_err()
        );
        host.bind_manager(&mut files, Some(key), ip)?;
        host.begin(fid, ip, files.clone(), 0)?;
        let mut stopped = host.revoked[0].subscribe();
        host.watch_session(fid, &mut stopped)?;
        assert!(host.control_ready(id, false));
        assert!(!files.valid_file_access());
        assert!(host.manager_hint(id).is_none());
        tokio::time::timeout(Duration::from_secs(2), stopped.changed())
            .await
            .unwrap()
            .unwrap_err();
        assert!(host.local.lock().unwrap().pending.is_empty());
        Ok(())
    }

    #[tokio::test]
    async fn manager_grants_do_not_expand_across_policy_changes_or_resume() -> Result<(), StatusCode>
    {
        let host = DesktopHost::new(CaptureTarget::Pattern, false, None);
        host.configure_files(FilePolicy::Full);
        host.configure_approval(ApprovalPolicy::PasswordAccess);
        let request = || Incoming {
            quick_requested: true,
            request_input: true,
            can_input: true,
            ..incoming(true, Capabilities::CLIPBOARD)
        };
        let ip = request().ip;
        let (id, access) = host.authorize(request(), None).await?;
        let token = host.begin(id, ip, access, 0)?;
        assert!(host.manager_hint(id).is_some());
        host.end(id, true, false, None, host.reserve(true)?, || false)
            .await;
        host.configure_files(FilePolicy::Ask);
        host.configure_files(FilePolicy::Full);
        let (next, resumed) = host.authorize(request(), Some(&token)).await?;
        assert_eq!(resumed.quick_files, QuickFiles::Off);
        host.begin(next, ip, resumed, 0)?;
        assert!(host.manager_hint(next).is_none());

        let manager = || incoming(false, file_access::manager_bits());
        let (first_id, first) = host.authorize(manager(), None).await?;
        assert!(!first.allow_file_changes);
        host.configure_permissions(Default::default());
        assert!(host.begin(first_id, ip, first, 0).is_err());
        let (new_id, grant) = host.authorize(manager(), None).await?;
        assert!(grant.allow_file_changes);
        host.begin(new_id, ip, grant, 0)?;
        host.configure_permissions(nexdesk_store::DesktopPermissions {
            allow_file_changes: false,
            ..Default::default()
        });
        assert!(!host.control_ready(new_id, true));
        assert!(host.control_ready(next, true));
        Ok(())
    }

    #[tokio::test]
    async fn enabling_password_files_retires_old_prompts_and_covers_all_three_paths()
    -> Result<(), StatusCode> {
        for directory in [false, true] {
            let host = DesktopHost::new(CaptureTarget::Pattern, false, None);
            host.configure_files(FilePolicy::Full);
            host.configure_approval(ApprovalPolicy::Password);
            let request = |video, capabilities| Incoming {
                remote: directory.then(|| RemoteIdentity {
                    origin: "https://directory.test".into(),
                    device: "162534897".into(),
                }),
                quick_requested: video,
                request_input: video,
                can_input: video,
                ..incoming(video, capabilities)
            };
            let manager = || request(false, file_access::manager_bits());
            let batch = || request(false, Capabilities::FILE_DROP);
            let control = || request(true, Capabilities::CLIPBOARD);
            let manifest = [("example.txt".into(), Some(5))];
            let (_, old) = host.authorize(control(), None).await?;
            assert_eq!(old.quick_files, QuickFiles::Off);
            let old_manager = host.authorize(manager(), None);
            let old_batch = host.authorize_request(batch(), None, &manifest);
            tokio::pin!(old_manager, old_batch);
            assert!(futures_util::poll!(&mut old_manager).is_pending());
            assert!(futures_util::poll!(&mut old_batch).is_pending());
            host.configure_approval(ApprovalPolicy::Password);
            assert_eq!(host.local.lock().unwrap().pending.len(), 2);
            host.configure_approval(ApprovalPolicy::PasswordAccess);
            assert!(host.local.lock().unwrap().pending.is_empty());
            assert!(old_manager.await.is_err());
            assert!(old_batch.await.is_err());

            let (id, video) = host.authorize(control(), None).await?;
            let ip = control().ip;
            host.begin(id, ip, video, 0)?;
            assert!(host.control_ready(id, true));
            let quick = host.quick_session(id).unwrap();
            assert!(quick.active());
            assert!(quick.ask().is_err());
            let (key, _) = host.manager_hint(id).unwrap();
            let (_, mut files) = host.authorize(manager(), None).await?;
            host.bind_manager(&mut files, Some(key), ip)?;
            assert_eq!(files.capabilities, file_access::manager_bits());
            assert!(!files.allow_file_changes);
            let (_, delivery) = host
                .authorize_request(batch(), None, &manifest)
                .await
                .unwrap();
            assert_eq!(delivery.capabilities, Capabilities::FILE_DROP);
            assert!(delivery.file_grant.is_none());
            assert!(host.local.lock().unwrap().pending.is_empty());

            host.configure_approval(ApprovalPolicy::Password);
            assert!(!files.valid_file_access());
            assert!(host.manager_hint(id).is_none());
            assert!(host.quick_session(id).is_none());
        }
        Ok(())
    }

    #[tokio::test]
    async fn verified_delivery_keeps_its_manifest_scope_and_inbox_revision()
    -> Result<(), StatusCode> {
        let host = DesktopHost::new(CaptureTarget::Pattern, false, None);
        host.configure_files(FilePolicy::Full);
        host.configure_approval(ApprovalPolicy::PasswordAccess);
        let offer = || incoming(false, Capabilities::FILE_DROP);
        let (id, delivery) = host
            .authorize_request(offer(), None, &[("file".into(), Some(2))])
            .await
            .unwrap();
        assert_eq!(delivery.capabilities, Capabilities::FILE_DROP);
        assert!(delivery.file_grant.is_none() && !delivery.allow_file_changes);
        host.configure_inbox("other");
        host.configure_inbox("");
        assert!(host.begin(id, offer().ip, delivery, 0).is_err());
        let (id, delivery) = host
            .authorize_request(offer(), None, &[("file".into(), Some(2))])
            .await
            .unwrap();
        host.begin(id, offer().ip, delivery, 0)?;
        host.configure_inbox("changed");
        assert!(!host.control_ready(id, true));
        Ok(())
    }

    #[tokio::test]
    async fn verified_password_respects_view_only_read_only_and_ask() -> Result<(), StatusCode> {
        let host = DesktopHost::new(CaptureTarget::Pattern, false, None);
        host.configure_files(FilePolicy::Full);
        host.configure_approval(ApprovalPolicy::PasswordAccess);
        host.configure_permissions(nexdesk_store::DesktopPermissions {
            allowed_capabilities: Capabilities::FILE_READ,
            ..Default::default()
        });
        let view = Incoming {
            quick_requested: true,
            ..incoming(true, Capabilities::CLIPBOARD)
        };
        let ip = view.ip;
        let (id, access) = host.authorize(view, None).await?;
        assert_eq!(access.quick_files, QuickFiles::Off);
        let epoch = *host.revocation(false).borrow();
        host.begin(id, ip, access, epoch)?;
        assert!(host.manager_hint(id).is_none());
        let (_, files) = host
            .authorize(incoming(false, file_access::manager_bits()), None)
            .await?;
        assert_eq!(files.capabilities, Capabilities::FILE_READ);
        assert!(
            host.authorize(incoming(false, Capabilities::FILE_DROP), None)
                .await
                .is_err()
        );
        host.configure_files(FilePolicy::Ask);
        assert!(!files.valid_file_access());
        host.configure_permissions(Default::default());
        let (_, manual) = approve_manager(&host, None).await;
        assert!(!manual.allow_file_changes);
        Ok(())
    }

    #[tokio::test]
    async fn password_does_not_grant_files_and_only_host_can_approve_once() -> Result<(), StatusCode>
    {
        let host = DesktopHost::new(CaptureTarget::Pattern, false, None);
        host.configure_approval(ApprovalPolicy::Password);
        host.configure_files(FilePolicy::Ask);
        let video = Incoming {
            quick_requested: true,
            request_input: true,
            can_input: true,
            ..incoming(true, Capabilities::CLIPBOARD)
        };
        let ip = video.ip;
        let (id, access) = host.authorize(video, None).await?;
        assert_eq!(access.quick_files, QuickFiles::Off);
        host.begin(id, ip, access, 0)?;
        assert!(host.control_ready(id, true));
        let q = host.quick_session(id).unwrap();
        host.set_quick_files(id, QuickFiles::Receive);
        assert!(!q.active());
        assert!(q.ask().is_ok());
        assert!(q.ask().is_err());
        assert!(!q.active());
        host.set_quick_files(id, QuickFiles::Receive);
        assert!(q.active() && !q.can_export());
        host.set_quick_files(id, QuickFiles::Both);
        assert_eq!(q.mode(), QuickFiles::Receive);
        host.set_quick_files(id, QuickFiles::Off);
        assert!(!q.active() && q.ask().is_err());
        assert!(host.control_ready(id, true));
        Ok(())
    }

    #[tokio::test]
    async fn changing_the_inbox_retires_a_pending_or_connecting_quick_grant()
    -> Result<(), StatusCode> {
        for pending in [true, false] {
            let host = DesktopHost::new(CaptureTarget::Pattern, false, None);
            host.configure_files(FilePolicy::Ask);
            let video = Incoming {
                quick_requested: true,
                request_input: true,
                can_input: true,
                ..incoming(true, Capabilities::CLIPBOARD)
            };
            let ip = video.ip;
            let request = host.authorize(video, None);
            tokio::pin!(request);
            assert!(futures_util::poll!(&mut request).is_pending());
            let prompt = host.local.lock().unwrap().pending.remove(&1).unwrap();
            if pending {
                host.configure_inbox("new");
            }
            assert!(
                prompt
                    .send
                    .send(Approval {
                        decision: Decision::Control,
                        capabilities: Capabilities::CLIPBOARD,
                        quick_files: QuickFiles::Receive,
                        remember_controller: false,
                        save_to: None,
                    })
                    .is_ok()
            );
            let (id, access) = request.await?;
            if !pending {
                assert_eq!(access.quick_files, QuickFiles::Receive);
                host.configure_inbox("new");
                host.configure_inbox("");
            }
            host.begin(id, ip, access, 0)?;
            assert!(host.control_ready(id, true));
            let quick = host.quick_session(id).unwrap();
            assert_eq!(quick.mode(), QuickFiles::Off);
            assert!(quick.ask().is_ok());
            host.set_quick_files(id, QuickFiles::Receive);
            assert!(quick.active());
        }
        Ok(())
    }

    #[tokio::test]
    async fn delayed_approval_cannot_remember_a_different_inbox()
    -> Result<(), Box<dyn std::error::Error>> {
        let db = tempfile::tempdir()?;
        let folder = tempfile::tempdir()?;
        let store = Store::open_in(db.path())?;
        let identity = ControllerIdentity::parse(&BASE64.encode([8; 32]))?;
        let host = DesktopHost::new(CaptureTarget::Pattern, true, None);
        host.configure_files(FilePolicy::Ask);
        let revision = QuickRevision {
            inbox: host.inbox.subscribe(),
            policy: host.file_policy.subscribe(),
        };
        let mut settings = nexdesk_store::DesktopPreferences {
            approval_policy: ApprovalPolicy::TrustedDevices,
            file_access_scope: nexdesk_files::FileAccessScope::AskEachTime,
            ..Default::default()
        };
        let enroll = || {
            store.trust_session_checked(
                "lan",
                &identity,
                true,
                Capabilities::CLIPBOARD,
                true,
                |current| {
                    if revision.matches(current) {
                        QuickFiles::Receive
                    } else {
                        QuickFiles::Off
                    }
                },
            )
        };
        store.save_desktop_preferences(settings.clone())?;
        enroll()?;
        assert_eq!(
            store.session_grant("lan", &identity)?.unwrap().3,
            QuickFiles::Receive
        );
        settings.download_root = folder.path().to_string_lossy().into_owned();
        store.save_desktop_preferences(settings)?;
        // The live receiver has not yet seen the new setting.
        enroll()?;
        assert_eq!(
            store.session_grant("lan", &identity)?.unwrap().3,
            QuickFiles::Off
        );
        Ok(())
    }

    #[tokio::test]
    async fn disabling_delivery_retires_quick_files_without_ending_control()
    -> Result<(), StatusCode> {
        let host = DesktopHost::new(CaptureTarget::Pattern, false, None);
        host.configure_approval(ApprovalPolicy::Password);
        host.configure_files(FilePolicy::Ask);
        let video = Incoming {
            quick_requested: true,
            request_input: true,
            can_input: true,
            ..incoming(true, Capabilities::CLIPBOARD)
        };
        let ip = video.ip;
        let (id, access) = host.authorize(video, None).await?;
        host.begin(id, ip, access, 0)?;
        assert!(host.control_ready(id, true));
        let q = host.quick_session(id).unwrap();
        assert_eq!(q.advertised(), Some(0));
        assert!(q.ask().is_ok());
        host.set_quick_files(id, QuickFiles::Receive);
        assert_eq!(q.mode(), QuickFiles::Receive);
        let (allow_control, allowed) = *host.permissions.borrow();
        host.configure_permissions(nexdesk_store::DesktopPermissions {
            allow_control,
            allowed_capabilities: allowed.without(Capabilities::FILE_DROP),
            ..Default::default()
        });
        assert!(host.control_ready(id, true));
        assert!(host.quick_session(id).is_none());
        assert!(q.advertised().is_none() && !q.active() && q.ask().is_err());
        Ok(())
    }

    #[tokio::test]
    async fn managed_file_access_never_inherits_a_desktop_or_a_password() -> Result<(), StatusCode>
    {
        let host = DesktopHost::new(CaptureTarget::Pattern, false, None);
        host.configure_approval(ApprovalPolicy::Password);
        host.configure_files(
            FilePolicy::managed(nexdesk_files::FileAccessScope::ShareRoot, String::new()).unwrap(),
        );
        assert!(!host.offers_file_manager(true));
        assert!(host.offers_file_manager(false));
        let video = incoming(
            true,
            file_access::manager_bits().with(Capabilities::CLIPBOARD),
        );
        let ip = video.ip;
        let (screen, access) = host.authorize(video, None).await?;
        assert_eq!(access.capabilities, Capabilities::CLIPBOARD);
        host.begin(screen, ip, access, 0)?;
        assert!(host.control_ready(screen, true));
        let mut desktop = host.revocation(false);
        host.watch_session(screen, &mut desktop)?;
        let (first, read) = approve_manager(&host, None).await;
        assert_eq!(read.capabilities, Capabilities::FILE_READ);
        assert!(host.share().is_none());
        let token = host.begin(first, ip, read, 0)?;
        let mut first_end = host.revocation(false);
        host.watch_session(first, &mut first_end)?;
        let (second, read) = approve_manager(&host, None).await;
        host.begin(second, ip, read, 0)?;
        let mut second_end = host.revocation(false);
        host.watch_session(second, &mut second_end)?;
        host.stop_file_access(screen);
        host.stop_file_access(first);
        assert!(first_end.has_changed().is_err());
        assert!(!second_end.has_changed().unwrap());
        host.end(first, true, false, None, host.reserve(false)?, || false)
            .await;
        assert_eq!(
            host.authorize(incoming(false, Capabilities::FILE_READ), Some(&token))
                .await
                .err(),
            Some(StatusCode::GONE)
        );
        host.configure_permissions(nexdesk_store::DesktopPermissions {
            allowed_capabilities: nexdesk_store::DesktopPermissions::default()
                .allowed_capabilities
                .without(Capabilities::FILE_WRITE),
            ..Default::default()
        });
        assert!(second_end.has_changed().is_err());
        assert!(!desktop.has_changed().unwrap());
        assert!(host.control_ready(screen, true));
        assert!(host.offers_file_manager(false));
        Ok(())
    }

    #[tokio::test]
    async fn managed_folder_resume_stays_pinned_and_cannot_outlive_a_scope_change()
    -> Result<(), Box<dyn std::error::Error>> {
        let temp = tempfile::tempdir()?;
        let path = temp.path().to_string_lossy().into_owned();
        let host = DesktopHost::new(CaptureTarget::Pattern, false, None);
        host.configure_files(
            FilePolicy::managed(nexdesk_files::FileAccessScope::ShareRoot, path).unwrap(),
        );
        let ip = incoming(false, Capabilities::FILE_READ).ip;
        let (first, mut grant) = approve_manager(&host, None).await;
        let pinned = grant.approved_root(&host).await.unwrap();
        let token = host.begin(first, ip, grant, 0).unwrap();
        host.end(
            first,
            true,
            false,
            None,
            host.reserve(false).unwrap(),
            || false,
        )
        .await;
        let request = || incoming(false, file_access::manager_bits());
        let (second, mut resumed) = host.authorize(request(), Some(&token)).await.unwrap();
        assert_eq!(resumed.capabilities, Capabilities::FILE_READ);
        assert!(Arc::ptr_eq(
            &pinned,
            &resumed.approved_root(&host).await.unwrap()
        ));
        host.configure_files(FilePolicy::Ask);
        assert!(resumed.approved_root(&host).await.is_none());
        assert_eq!(
            host.begin(second, ip, resumed, 0).err(),
            Some(StatusCode::FORBIDDEN)
        );
        let pending = host.authorize(request(), None);
        tokio::pin!(pending);
        assert!(futures_util::poll!(&mut pending).is_pending());
        host.configure_files(FilePolicy::Unavailable);
        assert_eq!(pending.await.err(), Some(StatusCode::FORBIDDEN));
        assert!(!host.offers_file_manager(false));
        assert_eq!(
            host.authorize_request(request(), None, &[]).await.err(),
            Some(ApprovalError::Files(FileSessionIssue::ShareUnavailable))
        );
        Ok(())
    }

    #[tokio::test(start_paused = true)]
    async fn stopping_the_previous_file_session_also_cancels_its_inflight_resume()
    -> Result<(), StatusCode> {
        let host = DesktopHost::new(CaptureTarget::Pattern, false, None);
        host.configure_files(FilePolicy::Ask);
        let (id, grant) = approve_manager(&host, None).await;
        let request = incoming(false, Capabilities::FILE_READ);
        let ip = request.ip;
        let token = host.begin(id, ip, grant, 0)?;
        host.end(id, true, false, None, host.reserve(false)?, || false)
            .await;
        let (next, mut resumed) = host.authorize(request, Some(&token)).await?;
        assert!(resumed.valid_file_access());
        host.stop_file_access(id);
        assert!(!resumed.valid_file_access());
        assert!(resumed.approved_root(&host).await.is_none());
        assert_eq!(
            host.begin(next, ip, resumed, 0).err(),
            Some(StatusCode::FORBIDDEN)
        );
        Ok(())
    }

    #[tokio::test(start_paused = true)]
    async fn revoking_one_controller_and_expiring_another_are_isolated() {
        let host = DesktopHost::new(CaptureTarget::Pattern, false, None);
        host.configure_files(FilePolicy::Full);
        let ip = incoming(false, Capabilities::FILE_READ).ip;
        let device = |byte| ControllerIdentity::parse(&BASE64.encode([byte; 32])).unwrap();
        let (one, grant) = approve_manager(&host, Some(device(1))).await;
        host.begin(one, ip, grant, 0).unwrap();
        let mut first = host.revocation(false);
        host.watch_session(one, &mut first).unwrap();
        let (two, mut grant) = approve_manager(&host, Some(device(2))).await;
        let now = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap();
        grant.file_grant = grant
            .file_grant
            .unwrap()
            .with_expiry(now.as_secs() as i64 + 3);
        host.begin(two, ip, grant, 0).unwrap();
        let mut second = host.revocation(false);
        host.watch_session(two, &mut second).unwrap();
        let (stale, lease) = approve_manager(&host, Some(device(1))).await;
        host.revoke_controller("lan", &device(1)).unwrap();
        assert_eq!(
            host.begin(stale, ip, lease, 0).err(),
            Some(StatusCode::FORBIDDEN)
        );
        assert!(first.has_changed().is_err());
        assert!(!second.has_changed().unwrap());
        tokio::time::advance(Duration::from_secs(4)).await;
        tokio::task::yield_now().await;
        assert!(second.has_changed().is_err());
    }

    #[tokio::test]
    async fn viewing_never_inherits_control_on_resume_and_a_fresh_request_may_be_denied()
    -> Result<(), StatusCode> {
        let host = DesktopHost::new(CaptureTarget::Pattern, false, None);
        let audio = Capabilities::AUDIO;
        let request = |control| Incoming {
            quick_requested: false,
            request_input: control,
            can_input: control,
            ..incoming(
                true,
                if control {
                    audio.with(Capabilities::TEXT)
                } else {
                    audio
                },
            )
        };
        let decide = |decision, capabilities| {
            let mut local = host.local.lock().unwrap();
            assert_eq!(local.pending.len(), 1);
            let id = *local.pending.keys().next().unwrap();
            assert!(
                local
                    .pending
                    .remove(&id)
                    .unwrap()
                    .send
                    .send(Approval {
                        save_to: None,
                        decision,
                        capabilities,
                        quick_files: QuickFiles::Off,
                        remember_controller: false,
                    })
                    .is_ok()
            );
        };
        for requested_control in [false, true] {
            let viewing = host.authorize(request(requested_control), None);
            tokio::pin!(viewing);
            assert!(futures_util::poll!(&mut viewing).is_pending());
            decide(Decision::View, audio.with(Capabilities::TEXT));
            let (id, access) = viewing.await?;
            assert_eq!(access.input, Grant::View);
            assert_eq!(access.capabilities, audio);
            let token = host.begin(id, request(true).ip, access, 0)?;
            host.end(id, true, false, None, host.reserve(true)?, || false)
                .await;
            let (_, resumed) = host.authorize(request(true), Some(&token)).await?;
            assert_eq!(resumed.input, Grant::View);
            assert_eq!(resumed.capabilities, audio);

            let upgrade = host.authorize(request(true), None);
            tokio::pin!(upgrade);
            assert!(futures_util::poll!(&mut upgrade).is_pending());
            decide(Decision::Deny, Capabilities::default());
            assert_eq!(upgrade.await.err(), Some(StatusCode::FORBIDDEN));
        }
        Ok(())
    }

    #[tokio::test]
    async fn disabling_control_revokes_the_session_and_enabling_does_not_restore_it()
    -> Result<(), StatusCode> {
        let host = DesktopHost::new(CaptureTarget::Pattern, false, None);
        host.configure_approval(ApprovalPolicy::Password);
        let request = || Incoming {
            quick_requested: false,
            request_input: true,
            can_input: true,
            ..incoming(true, Capabilities::TEXT)
        };
        assert_eq!(host.input_notice(true, None), None);
        assert_eq!(
            host.input_notice(false, Some(InputRestriction::Unavailable)),
            Some("input_requires_screen")
        );
        assert_eq!(
            host.input_notice(true, Some(InputRestriction::Unavailable)),
            Some("input_unavailable")
        );
        assert_eq!(
            host.input_notice(true, Some(InputRestriction::TrustedViewOnly)),
            Some("input_view_only")
        );
        let revoked = host.revocation(false);
        let (id, access) = host.authorize(request(), None).await?;
        let token = host.begin(id, request().ip, access, *revoked.borrow())?;
        host.configure_permissions(nexdesk_store::DesktopPermissions {
            allow_control: false,
            ..Default::default()
        });
        assert!(revoked.has_changed().unwrap());
        assert_eq!(
            host.input_notice(false, Some(InputRestriction::TrustedViewOnly)),
            Some("input_disabled")
        );
        let (_, viewing) = host.authorize(request(), None).await?;
        assert_eq!(viewing.input, Grant::View);
        assert!(!viewing.capabilities.includes(Capabilities::TEXT));
        host.configure_permissions(Default::default());
        assert_eq!(host.input_notice(true, None), None);
        assert_eq!(
            host.authorize(request(), Some(&token)).await.err(),
            Some(StatusCode::GONE)
        );
        Ok(())
    }

    #[tokio::test]
    async fn file_policy_disables_unavailable_operations_before_prompting() {
        let host = DesktopHost::new(CaptureTarget::Pattern, true, None);
        host.configure_permissions(nexdesk_store::DesktopPermissions {
            allowed_capabilities: Capabilities::FILE_READ,
            ..Default::default()
        });
        assert!(host.allows_files(Capabilities::FILE_READ.with(Capabilities::FILE_WRITE)));
        assert!(!host.allows_files(Capabilities::FILE_WRITE));
        let request = incoming(false, Capabilities::FILE_WRITE);
        assert_eq!(
            host.authorize_request(request, None, &[]).await.err(),
            Some(ApprovalError::Files(FileSessionIssue::Disabled))
        );
        assert!(host.local.lock().unwrap().pending.is_empty());
    }

    #[tokio::test(start_paused = true)]
    async fn file_approval_distinguishes_denial_timeout_and_withdrawal() {
        let host = DesktopHost::new(CaptureTarget::Pattern, false, None);
        let request =
            || host.authorize_request(incoming(false, Capabilities::FILE_READ), None, &[]);
        let timed = request();
        tokio::pin!(timed);
        assert!(futures_util::poll!(&mut timed).is_pending());
        tokio::time::advance(CONSENT_TIME).await;
        assert_eq!(
            timed.await.err(),
            Some(ApprovalError::Files(FileSessionIssue::ApprovalTimeout))
        );
        assert!(host.local.lock().unwrap().pending.is_empty());
        let denied = request();
        tokio::pin!(denied);
        assert!(futures_util::poll!(&mut denied).is_pending());
        let pending = host.local.lock().unwrap().pending.remove(&2).unwrap();
        let _ = pending.send.send(Approval {
            save_to: None,
            decision: Decision::Deny,
            capabilities: Capabilities::default(),
            quick_files: QuickFiles::Off,
            remember_controller: false,
        });
        assert_eq!(
            denied.await.err(),
            Some(ApprovalError::Files(FileSessionIssue::Declined))
        );
        let withdrawn = request();
        tokio::pin!(withdrawn);
        assert!(futures_util::poll!(&mut withdrawn).is_pending());
        host.local.lock().unwrap().pending.clear();
        assert_eq!(
            withdrawn.await.err(),
            Some(ApprovalError::Status(StatusCode::FORBIDDEN))
        );
    }

    #[tokio::test]
    async fn approval_is_revocable_before_activation_and_connection_is_recorded_once()
    -> Result<(), StatusCode> {
        let host = DesktopHost::new(CaptureTarget::Pattern, false, None);
        host.configure_approval(ApprovalPolicy::Password);
        let ip = incoming(true, Capabilities::FILE_READ).ip;
        for cancel in [true, false] {
            let mut slot = host.reserve(true)?;
            let (id, access) = host
                .authorize(incoming(true, Capabilities::FILE_READ), None)
                .await?;
            host.begin(id, ip, access, *host.revocation(false).borrow())?;
            assert!(!slot.connected());
            assert!(!host.local.lock().unwrap().active[&id].companion_for(ip, None, None));
            if cancel {
                host.revoke();
                assert!(!slot.activate(&host, id, false));
                slot.revoke_startup();
                assert!(matches!(slot.history, SessionHistory::Revoked));
            } else {
                assert!(slot.activate(&host, id, false));
                assert!(!slot.activate(&host, id, false));
                assert!(host.local.lock().unwrap().active[&id].companion_for(ip, None, None));
                host.control_ready(id, false);
                assert!(slot.connected());
            }
            host.end(id, false, false, None, slot, || false).await;
        }
        Ok(())
    }

    #[tokio::test(start_paused = true)]
    async fn desktop_and_file_slots_keep_independent_grants_and_resume_tokens()
    -> Result<(), StatusCode> {
        let host = DesktopHost::new(CaptureTarget::Pattern, false, None);
        host.configure_approval(ApprovalPolicy::Password);
        let caps = Capabilities::FILE_READ;
        let desktop_slot = host.reserve(true)?;
        let (desktop, grant) = host.authorize(incoming(true, caps), None).await?;
        let ip = incoming(true, caps).ip;
        let desktop_token = host.begin(desktop, ip, grant, 0)?;
        host.control_ready(desktop, true);
        assert_eq!(
            host.reserve(true).err(),
            Some(StatusCode::TOO_MANY_REQUESTS)
        );

        let mut files = Vec::new();
        for _ in 0..4 {
            let slot = host.reserve(false)?;
            let (id, grant) = host.authorize(incoming(false, caps), None).await?;
            let store = grant.files.clone().unwrap();
            let token = host.begin(id, ip, grant, 0)?;
            host.control_ready(id, true);
            files.push((id, token, slot, store));
        }
        assert_eq!(
            host.reserve(false).err(),
            Some(StatusCode::TOO_MANY_REQUESTS)
        );
        let (first, first_token, slot, store) = files.pop().unwrap();
        let file_abort = host.file_abort(first).unwrap();
        let desktop_abort = host.file_abort(desktop).unwrap();
        host.abort_file_transfer(first);
        assert!(file_abort.has_changed().unwrap());
        assert!(!desktop_abort.has_changed().unwrap());
        assert!(host.local.lock().unwrap().active[&first].connected);
        host.end(first, true, false, None, slot, || false).await;
        assert!(host.local.lock().unwrap().active[&desktop].connected);
        assert!(host.reserve(false).is_ok());
        tokio::time::advance(Duration::from_secs(1)).await;
        host.end(desktop, true, false, None, desktop_slot, || false)
            .await;
        assert!(
            files
                .iter()
                .all(|(id, ..)| host.local.lock().unwrap().active[id].connected)
        );
        assert!(host.reserve(true).is_ok());

        let (second, second_token, slot, second_store) = files.pop().unwrap();
        host.end(second, true, false, None, slot, || false).await;
        let (_, second_grant) = host
            .authorize(incoming(false, caps), Some(&second_token))
            .await?;
        let (_, first_grant) = host
            .authorize(incoming(false, caps), Some(&first_token))
            .await?;
        let (_, desktop_grant) = host
            .authorize(incoming(true, caps), Some(&desktop_token))
            .await?;
        assert!(Arc::ptr_eq(&first_grant.files.unwrap(), &store));
        assert!(Arc::ptr_eq(&second_grant.files.unwrap(), &second_store));
        assert!(!Arc::ptr_eq(&desktop_grant.files.unwrap(), &store));
        assert_eq!(
            host.authorize(incoming(false, caps), Some(&second_token))
                .await
                .err(),
            Some(StatusCode::GONE)
        );
        Ok(())
    }

    #[tokio::test(start_paused = true)]
    async fn resume_retains_eight_recent_sessions_with_individual_expiry() -> Result<(), StatusCode>
    {
        let host = DesktopHost::new(CaptureTarget::Pattern, false, None);
        host.configure_approval(ApprovalPolicy::Password);
        let request = || incoming(false, Capabilities::FILE_READ);
        let mut tokens = Vec::new();
        for _ in 0..=MAX_RESUMES {
            let slot = host.reserve(false)?;
            let (id, access) = host.authorize(request(), None).await?;
            tokens.push(host.begin(id, request().ip, access, 0)?);
            host.end(id, true, false, None, slot, || false).await;
            tokio::time::advance(Duration::from_secs(1)).await;
        }
        assert_eq!(host.local.lock().unwrap().resume.len(), MAX_RESUMES);
        assert_eq!(
            host.authorize(request(), Some(&tokens[0])).await.err(),
            Some(StatusCode::GONE)
        );
        tokio::time::advance(Duration::from_secs(12)).await;
        assert_eq!(
            host.authorize(request(), Some(&tokens[1])).await.err(),
            Some(StatusCode::GONE)
        );
        assert!(
            host.authorize(request(), Some(&tokens[MAX_RESUMES]))
                .await
                .is_ok()
        );
        let revoked = host.revocation(false);
        host.revoke();
        assert!(revoked.has_changed().unwrap());
        assert!(host.local.lock().unwrap().resume.is_empty());
        assert_eq!(
            host.authorize(request(), Some(&tokens[3])).await.err(),
            Some(StatusCode::GONE)
        );
        Ok(())
    }

    #[tokio::test(start_paused = true)]
    async fn file_resume_pressure_preserves_desktop_tokens() -> Result<(), StatusCode> {
        async fn disconnect(
            host: &Arc<DesktopHost>,
            video_enabled: bool,
        ) -> Result<Zeroizing<String>, StatusCode> {
            let slot = host.reserve(video_enabled)?;
            let request = incoming(video_enabled, Capabilities::FILE_READ);
            let ip = request.ip;
            let (id, grant) = host.authorize(request, None).await?;
            let token = host.begin(id, ip, grant, 0)?;
            host.end(id, true, false, None, slot, || false).await;
            Ok(token)
        }

        let host = DesktopHost::new(CaptureTarget::Pattern, false, None);
        host.configure_approval(ApprovalPolicy::Password);
        let desktop = disconnect(&host, true).await?;
        let oldest_file = disconnect(&host, false).await?;
        for _ in 1..MAX_RESUMES {
            disconnect(&host, false).await?;
        }
        let file_request = || incoming(false, Capabilities::FILE_READ);
        assert_eq!(host.local.lock().unwrap().resume.len(), MAX_RESUMES);
        assert_eq!(
            host.authorize(file_request(), Some(&oldest_file))
                .await
                .err(),
            Some(StatusCode::GONE)
        );

        for _ in 1..MAX_RESUMES {
            disconnect(&host, true).await?;
        }
        let overflow_file = disconnect(&host, false).await?;
        assert_eq!(host.local.lock().unwrap().resume.len(), MAX_RESUMES);
        assert_eq!(
            host.authorize(file_request(), Some(&overflow_file))
                .await
                .err(),
            Some(StatusCode::GONE)
        );
        assert!(
            host.authorize(incoming(true, Capabilities::FILE_READ), Some(&desktop))
                .await
                .is_ok()
        );
        Ok(())
    }

    #[tokio::test(start_paused = true)]
    async fn file_connect_and_close_cannot_lock_or_clear_a_desktop_pending_lock()
    -> Result<(), StatusCode> {
        let host = DesktopHost::new(CaptureTarget::Pattern, false, None);
        host.configure_approval(ApprovalPolicy::Password);
        let ip = incoming(true, Capabilities::FILE_READ).ip;
        let slot = host.reserve(true)?;
        let (desktop, grant) = host
            .authorize(incoming(true, Capabilities::FILE_READ), None)
            .await?;
        host.begin(desktop, ip, grant, 0)?;
        let (on_lock, mut desktop_locked) = oneshot::channel();
        host.end(desktop, true, false, Some(true), slot, || {
            on_lock.send(()).is_ok()
        })
        .await;

        let spare = host.reserve(false)?;
        let (id, grant) = host
            .authorize(incoming(false, Capabilities::FILE_READ), None)
            .await?;
        host.begin(id, ip, grant, 0)?;
        host.control_ready(id, true);
        let (on_lock, mut file_locked) = oneshot::channel();
        host.end(id, false, false, Some(true), spare, || {
            on_lock.send(()).is_ok()
        })
        .await;
        assert_eq!(
            file_locked.try_recv(),
            Err(oneshot::error::TryRecvError::Closed)
        );
        assert_eq!(
            desktop_locked.try_recv(),
            Err(oneshot::error::TryRecvError::Empty)
        );
        let _files_remain_connected = host.reserve(false)?;
        tokio::time::advance(RESUME_TIME).await;
        assert_eq!(desktop_locked.await, Ok(()));
        Ok(())
    }

    #[tokio::test(start_paused = true)]
    async fn companions_inherit_only_the_live_matching_desktop_grant() -> Result<(), StatusCode> {
        let file_read = Capabilities::FILE_READ;
        let host = DesktopHost::new(CaptureTarget::Pattern, false, None);
        let ip = incoming(true, file_read).ip;
        let controller = ControllerIdentity::parse(&BASE64.encode([2; 32])).unwrap();
        let remote = RemoteIdentity {
            origin: "https://directory.test".into(),
            device: "162534897".into(),
        };
        let matched = |capabilities| Incoming {
            controller: Some(controller.clone()),
            remote: Some(remote.clone()),
            ..incoming(false, capabilities)
        };
        let start = |id, caps, policy| {
            host.begin(
                id,
                ip,
                access(
                    Grant::View,
                    caps,
                    Some(remote.clone()),
                    Some(controller.clone()),
                    policy,
                    true,
                ),
                0,
            )
        };
        let slot = host.reserve(true)?;
        start(1, file_read, ApprovalPolicy::Manual)?;
        assert_eq!(
            host.authorize(matched(file_read), None).await.err(),
            Some(StatusCode::FORBIDDEN)
        );
        host.control_ready(1, true);

        for policy in [ApprovalPolicy::Manual, ApprovalPolicy::TrustedDevices] {
            host.approval_policy.send_replace(policy);
            let (_, grant) = host.authorize(matched(file_read), None).await?;
            assert_eq!(grant.capabilities, file_read);
            assert_eq!(grant.input, Grant::View);
            assert!(host.local.lock().unwrap().pending.is_empty());
        }
        let foreign = ControllerIdentity::parse(&BASE64.encode([3; 32])).unwrap();
        assert_eq!(
            host.authorize(
                Incoming {
                    controller: Some(foreign),
                    ..matched(file_read)
                },
                None
            )
            .await
            .err(),
            Some(StatusCode::FORBIDDEN)
        );
        assert_eq!(
            host.authorize(
                Incoming {
                    controller: None,
                    ..matched(file_read)
                },
                None
            )
            .await
            .err(),
            Some(StatusCode::FORBIDDEN)
        );
        host.end(1, false, true, None, slot, || false).await;
        Ok(())
    }

    #[tokio::test]
    async fn trusted_text_grants_never_inherit_media_without_fresh_consent()
    -> Result<(), Box<dyn std::error::Error>> {
        let directory = tempfile::tempdir()?;
        let store = Store::open_in(directory.path())?;
        let controller = ControllerIdentity::parse(&BASE64.encode([6; 32]))?;
        let mut settings = nexdesk_store::DesktopPreferences {
            approval_policy: ApprovalPolicy::TrustedDevices,
            ..Default::default()
        };
        let clipboard = Capabilities::CLIPBOARD;
        let request = || Incoming {
            controller: Some(controller.clone()),
            ..incoming(true, clipboard)
        };
        let path = directory.path().to_owned();
        let open_store = move || Store::open_in(&path);
        for consent in [false, true, false] {
            settings.approval_policy = ApprovalPolicy::TrustedDevices;
            store.save_desktop_preferences(settings.clone())?;
            if consent {
                store.trust_controller_with_media("lan", &controller, true, clipboard, true)?;
            } else {
                store.trust_controller("lan", &controller, true, clipboard)?;
            }
            let records = store.trusted_devices()?;
            assert_eq!(records[0].clipboard_media, consent);
            assert_eq!(records[0].capabilities, clipboard.bits());
            for policy in [ApprovalPolicy::TrustedDevices, ApprovalPolicy::TrustedOnly] {
                settings.approval_policy = policy;
                store.save_desktop_preferences(settings.clone())?;
                let host = DesktopHost::new(CaptureTarget::Pattern, true, None);
                host.configure_approval(policy);
                let (_, grant) = host
                    .authorize_with_store(request(), None, open_store.clone(), &[])
                    .await
                    .unwrap();
                assert_eq!(grant.capabilities, clipboard);
                assert_eq!(grant.clipboard_media, consent);
            }
        }
        store.revoke_controller("lan", &controller)?;
        assert!(
            store
                .controller_grant_with_media("lan", &controller)?
                .is_none()
        );
        Ok(())
    }

    #[tokio::test]
    async fn trusted_view_can_reapply_unless_the_saved_grant_is_a_hard_limit()
    -> Result<(), Box<dyn std::error::Error>> {
        let directory = tempfile::tempdir()?;
        let store = Store::open_in(directory.path())?;
        let controller = ControllerIdentity::parse(&BASE64.encode([5; 32]))?;
        let path = directory.path().to_owned();
        let open_store = move || Store::open_in(&path);
        let request = |control| Incoming {
            controller: Some(controller.clone()),
            quick_requested: false,
            request_input: control,
            can_input: control,
            ..incoming(true, Capabilities::AUDIO)
        };
        for control in [false, true] {
            let mut settings = nexdesk_store::DesktopPreferences {
                approval_policy: ApprovalPolicy::TrustedDevices,
                ..Default::default()
            };
            store.save_desktop_preferences(settings.clone())?;
            store.trust_controller("lan", &controller, control, Capabilities::AUDIO)?;
            for policy in [ApprovalPolicy::TrustedDevices, ApprovalPolicy::TrustedOnly] {
                settings.approval_policy = policy;
                store.save_desktop_preferences(settings.clone())?;
                let host = DesktopHost::new(CaptureTarget::Pattern, true, None);
                host.configure_approval(policy);
                let (_, viewing) = host
                    .authorize_with_store(request(false), None, open_store.clone(), &[])
                    .await
                    .unwrap();
                assert_eq!(viewing.input, Grant::View);
                let blocked = !control && policy == ApprovalPolicy::TrustedOnly;
                assert_eq!(viewing.trusted_view_only, blocked);
                if blocked {
                    assert_eq!(
                        host.authorize_with_store(request(true), None, open_store.clone(), &[])
                            .await
                            .err(),
                        Some(ApprovalError::Status(StatusCode::FORBIDDEN))
                    );
                    assert!(host.local.lock().unwrap().pending.is_empty());
                }
            }
        }
        Ok(())
    }

    #[tokio::test]
    async fn remember_file_approval_only_reuses_the_approved_read_access()
    -> Result<(), Box<dyn std::error::Error>> {
        let directory = tempfile::tempdir()?;
        let folder = tempfile::tempdir()?;
        let store = Store::open_in(directory.path())?;
        let controller = ControllerIdentity::parse(&BASE64.encode([8; 32]))?;
        let mut settings = nexdesk_store::DesktopPreferences {
            approval_policy: ApprovalPolicy::TrustedDevices,
            file_access_scope: nexdesk_files::FileAccessScope::ShareRoot,
            share_root: folder.path().to_string_lossy().into_owned(),
            ..Default::default()
        };
        store.save_desktop_preferences(settings.clone())?;
        let host = DesktopHost::new(CaptureTarget::Pattern, true, None);
        host.configure_files(
            FilePolicy::managed(settings.file_access_scope, settings.share_root.clone()).unwrap(),
        );
        host.configure_approval(settings.approval_policy);
        let path = directory.path().to_owned();
        let open = move || Store::open_in(&path);
        let request = || Incoming {
            controller: Some(controller.clone()),
            ..incoming(false, file_access::manager_bits())
        };
        let decide = async {
            loop {
                let prompt = host.local.lock().unwrap().pending.remove(&1);
                if let Some(prompt) = prompt {
                    assert!(prompt.file_manager && !prompt.confirm_file_access);
                    assert!(
                        prompt
                            .send
                            .send(Approval {
                                decision: Decision::View,
                                capabilities: Capabilities::FILE_READ,
                                quick_files: QuickFiles::Off,
                                remember_controller: true,
                                save_to: None,
                            })
                            .is_ok()
                    );
                    break;
                }
                tokio::task::yield_now().await;
            }
        };
        let first = host.authorize_with_store(request(), None, open.clone(), &[]);
        let (first, decision) =
            tokio::join!(first, tokio::time::timeout(Duration::from_secs(5), decide));
        decision?;
        let (_, grant) = first.unwrap();
        assert_eq!(grant.capabilities, Capabilities::FILE_READ);
        assert!(store.controller_grant("lan", &controller)?.is_none());
        settings.approval_policy = ApprovalPolicy::TrustedOnly;
        store.save_desktop_preferences(settings)?;
        host.configure_approval(ApprovalPolicy::TrustedOnly);
        let (_, mut second) = host
            .authorize_with_store(request(), None, open.clone(), &[])
            .await
            .unwrap();
        assert_eq!(second.approval, ApprovalPolicy::TrustedOnly);
        assert_eq!(second.capabilities, Capabilities::FILE_READ);
        assert!(second.approved_root(&host).await.is_some());
        host.configure_files(FilePolicy::Ask);
        assert_eq!(
            host.authorize_with_store(request(), None, open, &[])
                .await
                .err(),
            Some(ApprovalError::Files(FileSessionIssue::TrustedOnly))
        );
        assert!(host.local.lock().unwrap().pending.is_empty());
        Ok(())
    }

    #[tokio::test]
    async fn trusted_only_checks_the_stored_grant_with_a_live_desktop()
    -> Result<(), Box<dyn std::error::Error>> {
        let directory = tempfile::tempdir()?;
        let store = Store::open_in(directory.path())?;
        let controller = ControllerIdentity::parse(&BASE64.encode([4; 32]))?;
        let mut settings = nexdesk_store::DesktopPreferences {
            approval_policy: ApprovalPolicy::TrustedDevices,
            file_access_scope: nexdesk_files::FileAccessScope::FullSystem,
            ..Default::default()
        };
        let read = Capabilities::FILE_READ;
        let files = read.with(Capabilities::FILE_WRITE);
        store.save_desktop_preferences(settings.clone())?;
        store.trust_controller("lan", &controller, false, Capabilities::default())?;
        store.trust_file_controller(
            "lan",
            &controller,
            settings.file_access_scope,
            "",
            None,
            files,
        )?;
        settings.approval_policy = ApprovalPolicy::TrustedOnly;
        store.save_desktop_preferences(settings)?;

        let host = DesktopHost::new(CaptureTarget::Pattern, true, None);
        host.configure_files(FilePolicy::Full);
        host.configure_approval(ApprovalPolicy::TrustedOnly);
        let _slot = host.reserve(true).unwrap();
        let request = || Incoming {
            controller: Some(controller.clone()),
            ..incoming(false, files)
        };
        host.local.lock().unwrap().active.insert(
            0,
            Active {
                manager: None,
                quick: None,
                digest: Some([0; 32]),
                ip: request().ip,
                access: access(
                    Grant::View,
                    read,
                    None,
                    Some(controller.clone()),
                    ApprovalPolicy::TrustedOnly,
                    true,
                ),
                connected: true,
                abort_file: watch::channel(0).0,
                lifetime: watch::channel(0).0,
            },
        );
        let path = directory.path().to_owned();
        let open_store = move || Store::open_in(&path);
        let (_, grant) = host
            .authorize_with_store(request(), None, open_store.clone(), &[])
            .await
            .unwrap();
        assert_eq!(grant.capabilities, files);
        assert_eq!(grant.approval, ApprovalPolicy::TrustedOnly);
        assert!(host.local.lock().unwrap().pending.is_empty());
        store.revoke_controller("lan", &controller)?;
        assert_eq!(
            host.authorize_with_store(request(), None, open_store, &[])
                .await
                .err(),
            Some(ApprovalError::Files(FileSessionIssue::TrustedOnly))
        );
        Ok(())
    }

    #[tokio::test]
    async fn trusted_companion_is_revoked_when_policy_becomes_manual() -> Result<(), StatusCode> {
        let host = DesktopHost::new(CaptureTarget::Pattern, false, None);
        host.approval_policy
            .send_replace(ApprovalPolicy::TrustedDevices);
        let read = Capabilities::FILE_READ;
        let ip = incoming(true, read).ip;
        let desktop_slot = host.reserve(true)?;
        host.begin(
            0,
            ip,
            access(
                Grant::View,
                read,
                None,
                None,
                ApprovalPolicy::TrustedDevices,
                true,
            ),
            0,
        )?;
        host.control_ready(0, true);
        let _file_slot = host.reserve(false)?;
        let (file, grant) = host.authorize(incoming(false, read), None).await?;
        assert_eq!(grant.approval, ApprovalPolicy::TrustedDevices);
        host.begin(file, ip, grant, 0)?;
        host.control_ready(file, true);
        host.end(0, false, false, None, desktop_slot, || false)
            .await;
        let revoked = host.revocation(false);

        host.configure_approval(ApprovalPolicy::Manual);

        assert!(revoked.has_changed().unwrap());
        assert!(!host.local.lock().unwrap().active.contains_key(&file));
        Ok(())
    }

    #[tokio::test]
    async fn companion_beyond_desktop_file_grant_can_use_manual_approval() -> Result<(), StatusCode>
    {
        let read = Capabilities::FILE_READ;
        let requested = read.with(Capabilities::FILE_WRITE);
        for granted in [Capabilities::default(), read] {
            let host = DesktopHost::new(CaptureTarget::Pattern, false, None);
            let _desktop_slot = host.reserve(true)?;
            let ip = incoming(true, granted).ip;
            host.begin(
                0,
                ip,
                access(
                    Grant::View,
                    granted,
                    None,
                    None,
                    ApprovalPolicy::Manual,
                    true,
                ),
                0,
            )?;
            host.control_ready(0, true);
            let request = host.authorize(incoming(false, requested), None);
            tokio::pin!(request);
            assert!(futures_util::poll!(&mut request).is_pending());
            let pending = host.local.lock().unwrap().pending.remove(&1).unwrap();
            assert!(
                pending
                    .send
                    .send(Approval {
                        save_to: None,
                        decision: Decision::View,
                        capabilities: requested,
                        quick_files: QuickFiles::Off,
                        remember_controller: false,
                    })
                    .is_ok()
            );
            assert_eq!(request.await?.1.capabilities, requested);
        }
        Ok(())
    }

    #[tokio::test]
    async fn concurrent_approval_requests_can_be_answered_independently() {
        let host = DesktopHost::new(CaptureTarget::Pattern, false, None);
        let first = host.authorize(incoming(true, Capabilities::CLIPBOARD), None);
        let second = host.authorize(incoming(false, Capabilities::FILE_READ), None);
        tokio::pin!(first, second);
        assert!(futures_util::poll!(&mut first).is_pending());
        assert!(futures_util::poll!(&mut second).is_pending());
        let finish = |id, decision, capabilities| {
            let pending = host.local.lock().unwrap().pending.remove(&id).unwrap();
            assert!(
                pending
                    .send
                    .send(Approval {
                        save_to: None,
                        decision,
                        capabilities,
                        quick_files: QuickFiles::Off,
                        remember_controller: false
                    })
                    .is_ok()
            );
        };
        finish(2, Decision::View, Capabilities::FILE_READ);
        assert_eq!(
            second.await.unwrap().1.capabilities,
            Capabilities::FILE_READ
        );
        assert!(futures_util::poll!(&mut first).is_pending());
        finish(1, Decision::Deny, Capabilities::default());
        assert_eq!(first.await.err(), Some(StatusCode::FORBIDDEN));
    }

    #[tokio::test]
    async fn file_resume_cannot_become_a_screen_session_and_scope_changes_revoke_it()
    -> Result<(), StatusCode> {
        let host = DesktopHost::new(CaptureTarget::Pattern, false, None);
        host.configure_approval(ApprovalPolicy::Password);
        let request = |video_enabled| Incoming {
            ip: IpAddr::from([127, 0, 0, 1]),
            quick_requested: false,
            request_input: false,
            can_input: false,
            capabilities: Capabilities::FILE_READ,
            remote: None,
            controller: None,
            video_enabled,
        };
        let (id, grant) = host.authorize(request(false), None).await?;
        let revoked = host.revocation(false);
        let directory_revoked = host.revocation(true);
        let token = host.begin(id, request(false).ip, grant, *revoked.borrow())?;
        host.end(id, true, false, None, host.reserve(false)?, || false)
            .await;
        assert_eq!(
            host.authorize(request(true), Some(&token)).await.err(),
            Some(StatusCode::GONE)
        );
        host.configure_shared(None, Some(None));
        assert!(revoked.has_changed().unwrap());
        assert!(directory_revoked.has_changed().unwrap());
        assert_eq!(
            host.authorize(request(false), Some(&token)).await.err(),
            Some(StatusCode::GONE)
        );
        Ok(())
    }

    #[tokio::test]
    async fn password_policy_limits_automatic_access_and_revokes_it_on_change()
    -> Result<(), StatusCode> {
        let host = DesktopHost::new(CaptureTarget::Pattern, true, None);
        let ip = IpAddr::from([127, 0, 0, 1]);
        let clipboard = Capabilities::CLIPBOARD;
        host.configure_permissions(nexdesk_store::DesktopPermissions {
            allowed_capabilities: clipboard.with(Capabilities::TEXT),
            ..Default::default()
        });
        host.configure_approval(ApprovalPolicy::Password);
        let request = |can_input| Incoming {
            ip,
            quick_requested: false,
            request_input: true,
            can_input,
            capabilities: Capabilities::ALL
                .without(Capabilities::SHELL)
                .without(Capabilities::FILE_DROP),
            remote: None,
            controller: None,
            video_enabled: true,
        };
        let (_, viewing) = host.authorize(request(false), None).await?;
        assert_eq!(viewing.input, Grant::View);
        assert_eq!(viewing.capabilities, clipboard);

        let (id, control) = host.authorize(request(true), None).await?;
        assert_eq!(control.input, Grant::Control);
        assert_eq!(control.capabilities, clipboard.with(Capabilities::TEXT));
        let revoked = host.revocation(false);
        let token = host.begin(id, ip, control.clone(), *revoked.borrow())?;
        host.configure_approval(ApprovalPolicy::Manual);
        assert!(revoked.has_changed().unwrap());
        assert_eq!(
            host.begin(id, ip, control, *revoked.borrow()).err(),
            Some(StatusCode::FORBIDDEN)
        );
        assert_eq!(
            host.authorize(request(true), Some(&token)).await.err(),
            Some(StatusCode::GONE)
        );
        Ok(())
    }

    #[tokio::test]
    async fn trusted_only_revokes_manual_sessions_and_refuses_new_untrusted_requests()
    -> Result<(), StatusCode> {
        let host = DesktopHost::new(CaptureTarget::Pattern, true, None);
        let ip = IpAddr::from([127, 0, 0, 1]);
        let revoked = host.revocation(false);
        let manual = access(
            Grant::Control,
            Capabilities::default(),
            None,
            None,
            ApprovalPolicy::Manual,
            true,
        );
        let token = host.begin(1, ip, manual.clone(), *revoked.borrow())?;
        host.configure_approval(ApprovalPolicy::TrustedOnly);
        assert!(revoked.has_changed().unwrap());
        assert_eq!(
            host.begin(1, ip, manual, *revoked.borrow()).err(),
            Some(StatusCode::FORBIDDEN)
        );
        let request = || Incoming {
            ip,
            quick_requested: false,
            request_input: true,
            can_input: true,
            capabilities: Capabilities::default(),
            remote: None,
            controller: None,
            video_enabled: true,
        };
        assert_eq!(
            host.authorize(request(), None).await.err(),
            Some(StatusCode::FORBIDDEN)
        );
        assert_eq!(
            host.authorize(request(), Some(&token)).await.err(),
            Some(StatusCode::GONE)
        );
        assert!(host.local.lock().unwrap().pending.is_empty());
        Ok(())
    }

    #[tokio::test]
    async fn new_deliveries_never_inherit_password_or_trusted_device_approval() {
        let controller = ControllerIdentity::parse(&BASE64.encode([9; 32])).unwrap();
        let manifest = [("offer.txt".to_owned(), Some(8))];
        for policy in [
            ApprovalPolicy::Manual,
            ApprovalPolicy::Password,
            ApprovalPolicy::TrustedDevices,
            ApprovalPolicy::TrustedOnly,
        ] {
            let host = DesktopHost::new(CaptureTarget::Pattern, true, None);
            host.configure_approval(policy);
            let request = Incoming {
                controller: Some(controller.clone()),
                ..incoming(false, Capabilities::FILE_DROP)
            };
            let approval = host.authorize_with_store(
                request,
                None,
                || panic!("A one-time delivery must never use the trust store"),
                &manifest,
            );
            tokio::pin!(approval);
            if policy == ApprovalPolicy::TrustedOnly {
                assert_eq!(
                    approval.await.err(),
                    Some(ApprovalError::Files(FileSessionIssue::TrustedOnly))
                );
                assert!(host.local.lock().unwrap().pending.is_empty());
            } else {
                assert!(futures_util::poll!(&mut approval).is_pending());
                assert_eq!(host.local.lock().unwrap().pending.len(), 1);
            }
        }
    }

    #[tokio::test(start_paused = true)]
    async fn approved_delivery_resumes_only_the_same_batch() -> Result<(), StatusCode> {
        let host = DesktopHost::new(CaptureTarget::Pattern, false, None);
        host.configure_approval(ApprovalPolicy::Password);
        let caps = Capabilities::FILE_DROP;
        let manifest = [("offer.txt".to_owned(), Some(8))];
        let slot = host.reserve(false)?;
        let grant = access(Grant::View, caps, None, None, ApprovalPolicy::Manual, false);
        let files = grant.files.clone().unwrap();
        files.lock().unwrap().bind_delivery(&manifest).unwrap();
        let token = host.begin(0, incoming(false, caps).ip, grant, 0)?;
        host.control_ready(0, true);
        host.end(0, true, false, None, slot, || false).await;
        let (_, resumed) = host
            .authorize_request(incoming(false, caps), Some(&token), &manifest)
            .await
            .unwrap();
        assert_eq!(resumed.capabilities, caps);
        let resumed_files = resumed.files.unwrap();
        assert!(Arc::ptr_eq(&files, &resumed_files));
        let mut transfer = resumed_files.lock().unwrap();
        assert!(transfer.bind_delivery(&manifest).is_ok());
        assert!(
            transfer
                .bind_delivery(&[("another.txt".to_owned(), Some(8))])
                .is_err()
        );
        assert!(host.local.lock().unwrap().pending.is_empty());
        Ok(())
    }

    #[tokio::test]
    async fn password_policy_still_requires_shell_approval() {
        let host = DesktopHost::new(CaptureTarget::Pattern, true, None);
        host.configure_approval(ApprovalPolicy::Password);
        let request = Incoming {
            ip: IpAddr::from([127, 0, 0, 1]),
            quick_requested: false,
            request_input: false,
            can_input: false,
            capabilities: Capabilities::SHELL,
            remote: Some(RemoteIdentity {
                origin: "https://directory.test".into(),
                device: "162534897".into(),
            }),
            controller: None,
            video_enabled: true,
        };
        let approval = host.authorize(request, None);
        tokio::pin!(approval);
        tokio::select! {
            biased;
            _ = &mut approval => panic!("Shell must wait for an explicit decision"),
            _ = tokio::task::yield_now() => {},
        }
        let pending = host.local.lock().unwrap().pending.remove(&1).unwrap();
        assert!(pending.directory);
        let _ = pending.send.send(Approval {
            save_to: None,
            decision: Decision::Deny,
            capabilities: Capabilities::default(),
            quick_files: QuickFiles::Off,
            remember_controller: false,
        });
        assert_eq!(approval.await.err(), Some(StatusCode::FORBIDDEN));
    }

    #[tokio::test]
    async fn resume_keeps_grant_and_is_single_use_and_revocable() -> Result<(), StatusCode> {
        let host = DesktopHost::new(CaptureTarget::Pattern, false, None);
        let ip = IpAddr::from([127, 0, 0, 1]);
        let caps = Capabilities::TEXT.with(Capabilities::CLIPBOARD);
        let access = |input| Access {
            allow_file_changes: false,
            quick_revision: None,
            delivery_revision: None,
            manager_scope: None,
            file_grant: None,
            controller_epoch: None,
            inbox: None,
            save_to: None,
            input,
            trusted_view_only: false,
            capabilities: caps,
            clipboard_media: false,
            quick_files: QuickFiles::Off,
            files: None,
            lock_on_disconnect: None,
            video_enabled: true,
            remote: None,
            controller: None,
            approval: ApprovalPolicy::Manual,
        };
        let request = |ip, can_input| Incoming {
            ip,
            quick_requested: false,
            request_input: true,
            can_input,
            capabilities: caps,
            remote: None,
            controller: None,
            video_enabled: true,
        };
        let token = host.begin(1, ip, access(Grant::Control), 0)?;
        assert_eq!(
            host.authorize(request(ip, true), Some(&token)).await.err(),
            Some(StatusCode::GONE)
        );
        host.end(1, true, false, None, host.reserve(true)?, || false)
            .await;
        assert_eq!(
            host.authorize(request(IpAddr::from([127, 0, 0, 2]), true), Some(&token))
                .await
                .err(),
            Some(StatusCode::GONE)
        );
        let (_, grant) = host.authorize(request(ip, false), Some(&token)).await?;
        assert_eq!(grant.input, Grant::View);
        assert!(!grant.clipboard_media);
        assert_eq!(grant.capabilities, Capabilities::CLIPBOARD);
        assert_eq!(
            host.authorize(request(ip, true), Some(&token)).await.err(),
            Some(StatusCode::GONE)
        );

        let token = host.begin(2, ip, access(Grant::View), 0)?;
        host.end(2, true, false, None, host.reserve(true)?, || false)
            .await;
        host.revoke();
        assert_eq!(
            host.authorize(request(ip, true), Some(&token)).await.err(),
            Some(StatusCode::GONE)
        );
        Ok(())
    }

    #[tokio::test(start_paused = true)]
    async fn revoke_during_resume_locks_once_before_expiry() -> Result<(), StatusCode> {
        let host = DesktopHost::new(CaptureTarget::Pattern, false, None);
        let id = 1;
        host.begin(
            id,
            IpAddr::from([127, 0, 0, 1]),
            access(
                Grant::Control,
                Capabilities::default(),
                None,
                None,
                ApprovalPolicy::Manual,
                true,
            ),
            0,
        )?;
        let (on_expiry, mut expired) = oneshot::channel();
        host.end(id, true, false, Some(true), host.reserve(true)?, || {
            on_expiry.send(()).is_ok()
        })
        .await;
        tokio::time::advance(Duration::from_secs(1)).await;
        assert_eq!(expired.try_recv(), Err(oneshot::error::TryRecvError::Empty));

        let (on_revoke, locked) = oneshot::channel();
        let task = host.revoke_with_lock(|| on_revoke.send(()).is_ok());
        assert!(task.expect("pending disconnect lock").await.unwrap());
        assert_eq!(locked.await, Ok(()));
        assert!(host.local.lock().unwrap().resume.is_empty());
        assert!(
            host.revoke_with_lock(|| panic!("already locked on revoke"))
                .is_none()
        );

        tokio::time::advance(RESUME_TIME).await;
        assert!(expired.await.is_err());
        Ok(())
    }

    #[tokio::test]
    async fn directory_resume_after_network_change_keeps_original_route_scope()
    -> Result<(), StatusCode> {
        let host = DesktopHost::new(CaptureTarget::Pattern, false, None);
        let remote = RemoteIdentity {
            origin: "https://directory.test".into(),
            device: "162534897".into(),
        };
        let token = host.begin(
            1,
            IpAddr::from([192, 168, 0, 10]),
            access(
                Grant::View,
                Capabilities::CLIPBOARD,
                Some(remote.clone()),
                None,
                ApprovalPolicy::Manual,
                true,
            ),
            0,
        )?;
        host.end(1, true, true, None, host.reserve(true)?, || false)
            .await;
        let request = |origin: RemoteIdentity| Incoming {
            ip: IpAddr::from([192, 168, 3, 10]),
            quick_requested: false,
            request_input: true,
            can_input: true,
            capabilities: Capabilities::CLIPBOARD.with(Capabilities::SHELL),
            remote: Some(origin),
            controller: None,
            video_enabled: true,
        };
        let different = RemoteIdentity {
            origin: "https://different.test".into(),
            ..remote.clone()
        };
        assert_eq!(
            host.authorize(request(different), Some(&token)).await.err(),
            Some(StatusCode::GONE)
        );
        let (_, grant) = host.authorize(request(remote), Some(&token)).await?;
        assert_eq!(grant.input, Grant::View);
        assert_eq!(grant.capabilities, Capabilities::CLIPBOARD);
        Ok(())
    }
}
