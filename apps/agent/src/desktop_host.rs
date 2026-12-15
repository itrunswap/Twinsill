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
    collaboration::Capabilities,
    control::{Grant, RESUME_TIME},
    controller::ControllerIdentity,
    pairing::{AccessCode, ConnectionSecret, CredentialKind, HostPairing},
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
pub(crate) use events::report;

const CONSENT_TIME: Duration = Duration::from_secs(24);
const MAX_RESUMES: usize = 8;

pub(crate) struct DesktopHost {
    capture: watch::Sender<Option<CaptureTarget>>,
    encoding: watch::Sender<Option<EncodingPreference>>,
    share: watch::Sender<Option<Arc<Root>>>,
    permissions: watch::Sender<(bool, Capabilities)>,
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
    digest: Option<[u8; 32]>,
    ip: IpAddr,
    access: Access,
    connected: bool,
    abort_file: watch::Sender<u64>,
}

impl Active {
    fn report(&self, event: &'static str, id: u64) {
        let access = &self.access;
        report(json!({
            "event": event, "request": id, "peer": self.ip.to_string(),
            "grant": access.input, "capabilities": access.capabilities,
            "mode": if access.remote.is_some() { "id" } else { "lan" },
            "unattended": access.approval != ApprovalPolicy::Manual,
            "video_enabled": access.video_enabled,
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
    pub capabilities: Capabilities,
    pub clipboard_media: bool,
    pub files: Option<Arc<Mutex<TransferStore>>>,
    pub lock_on_disconnect: Option<bool>,
    video_enabled: bool,
    remote: Option<RemoteIdentity>,
    controller: Option<ControllerIdentity>,
    approval: ApprovalPolicy,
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
        capabilities,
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
    pub request_input: bool,
    pub can_input: bool,
    pub capabilities: Capabilities,
    pub remote: Option<RemoteIdentity>,
    pub controller: Option<ControllerIdentity>,
    pub video_enabled: bool,
}

struct Approval {
    decision: Decision,
    capabilities: Capabilities,
    remember_controller: bool,
}

struct PendingApproval {
    directory: bool,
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
        capabilities: Capabilities,
        #[serde(default)]
        remember_controller: bool,
    },
    Revoke,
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
            share: watch::channel(share).0,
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

    pub(crate) fn allows_control(&self) -> bool {
        self.permissions.borrow().0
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

    pub(crate) async fn authorize(
        &self,
        incoming: Incoming,
        token: Option<&str>,
    ) -> Result<(u64, Access), StatusCode> {
        events::ready().await;
        self.authorize_with_store(incoming, token, Store::open)
            .await
    }

    async fn authorize_with_store(
        &self,
        incoming: Incoming,
        token: Option<&str>,
        open_store: impl Fn() -> Result<Store, StoreError> + Clone + Send + 'static,
    ) -> Result<(u64, Access), StatusCode> {
        let Incoming {
            ip,
            request_input,
            can_input,
            capabilities,
            remote,
            controller,
            video_enabled,
        } = incoming;
        let requested = capabilities;
        let (allow_control, allowed) = *self.permissions.borrow();
        let can_input = video_enabled && can_input && allow_control;
        let grant = if request_input && can_input {
            Grant::Control
        } else {
            Grant::View
        };
        let capabilities = capabilities.intersection(allowed.with(Capabilities::SHELL));
        let capabilities = if can_input {
            capabilities
        } else {
            capabilities.without(Capabilities::TEXT)
        };
        let id = self.next_request.fetch_add(1, Ordering::Relaxed);
        if let Some(token) = token {
            if token.len() != 43 {
                return Err(StatusCode::GONE);
            }
            let digest = token_digest(token);
            let mut local = self
                .local
                .lock()
                .map_err(|_| StatusCode::SERVICE_UNAVAILABLE)?;
            let now = Instant::now();
            local.resume.retain(|_, resume| resume.expires > now);
            let Some(resume) = local.resume.get(&digest) else {
                return Err(StatusCode::GONE);
            };
            if (remote.is_none() && resume.ip != ip)
                || resume.access.remote != remote
                || resume.access.controller.is_some() && resume.access.controller != controller
                || resume.access.video_enabled != video_enabled
                || !resume.access.permitted_by(*self.approval_policy.borrow())
            {
                return Err(StatusCode::GONE);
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
            access.clipboard_media &= access.capabilities.includes(Capabilities::CLIPBOARD);
            if !access.capabilities.any_files() {
                access.files = None;
            } else if previous.without(access.capabilities).any_files() {
                access.files = Some(Arc::new(Mutex::new(TransferStore::default())));
            }
            local.resume.remove(&digest);
            return Ok((id, access));
        }
        let policy = *self.approval_policy.borrow();
        if policy == ApprovalPolicy::Password && !capabilities.includes(Capabilities::SHELL) {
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
        let can_enroll = trust_devices && video_enabled;
        let trusted_only = policy == ApprovalPolicy::TrustedOnly;
        let trust_epoch = self.revocation(remote.is_some());
        let scope = remote
            .as_ref()
            .map_or("lan", |identity| identity.origin.as_str());
        if self.persistent
            && (trust_devices || trusted_only)
            && let Some(identity) = controller.clone()
        {
            let mode = scope.to_owned();
            let open_store = open_store.clone();
            let stored = tokio::task::spawn_blocking(move || {
                open_store().and_then(|store| store.controller_grant_with_media(&mode, &identity))
            })
            .await;
            if let Ok(Ok(Some((control, permitted, clipboard_media)))) = stored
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
                accepted.clipboard_media &= clipboard_media;
                return Ok((id, accepted));
            }
        }
        if trusted_only {
            return Err(StatusCode::FORBIDDEN);
        }
        let (send, receive) = oneshot::channel();
        {
            let mut local = self
                .local
                .lock()
                .map_err(|_| StatusCode::SERVICE_UNAVAILABLE)?;
            if *self.approval_policy.borrow() == ApprovalPolicy::TrustedOnly {
                return Err(StatusCode::FORBIDDEN);
            }
            local.pending.insert(
                id,
                PendingApproval {
                    directory: remote.is_some(),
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
        if can_enroll && let Some(identity) = &controller {
            event["controller"] = json!(identity.encoded());
        }
        report(event);
        let Ok(Ok(approval)) = tokio::time::timeout(CONSENT_TIME, receive).await else {
            return Err(StatusCode::FORBIDDEN);
        };
        let input = match approval.decision {
            Decision::Deny => return Err(StatusCode::FORBIDDEN),
            Decision::Control => grant,
            Decision::View => Grant::View,
        };
        let mut accepted = approval.capabilities.intersection(capabilities);
        if input != Grant::Control {
            accepted = accepted.without(Capabilities::TEXT);
        }
        if can_enroll
            && approval.remember_controller
            && let Some(identity) = controller.clone()
        {
            let mode = scope.to_owned();
            let changes = self.trust_changes.clone();
            let saved = tokio::task::spawn_blocking(move || {
                let _guard = changes
                    .lock()
                    .map_err(|_| nexdesk_store::StoreError::Invalid)?;
                if trust_epoch.has_changed().unwrap_or(true) {
                    return Ok(());
                }
                let store = open_store()?;
                store.trust_controller_with_media(
                    &mode,
                    &identity,
                    input == Grant::Control,
                    accepted.without(Capabilities::SHELL),
                    nexdesk_platform::Clipboard::media_supported(),
                )
            })
            .await;
            if !matches!(saved, Ok(Ok(()))) {
                report(json!({"event":"issue", "code":"trust_store"}));
            }
        }
        Ok((
            id,
            access(
                input,
                accepted,
                remote,
                controller,
                ApprovalPolicy::Manual,
                video_enabled,
            ),
        ))
    }

    pub(crate) fn begin(
        &self,
        id: u64,
        ip: IpAddr,
        access: Access,
        epoch: u64,
    ) -> Result<Zeroizing<String>, StatusCode> {
        let mut local = self
            .local
            .lock()
            .map_err(|_| StatusCode::SERVICE_UNAVAILABLE)?;
        let (allow_control, allowed) = *self.permissions.borrow();
        if *self.revoked[usize::from(access.remote.is_some())].borrow() != epoch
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
        let session = Active {
            digest: Some(token_digest(&token)),
            ip,
            access,
            connected: false,
            abort_file: watch::channel(0).0,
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
                let _ = nexdesk_store::Store::open()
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
            self.approval_policy.send_replace(policy);
            if policy == ApprovalPolicy::TrustedOnly {
                local.pending.clear();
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
        let next = (permissions.allow_control, permissions.allowed_capabilities);
        let (control, caps) = self.permissions.send_replace(next);
        if (control && !next.0) || !next.1.includes(caps) {
            self.revoke();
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
                while read_command(&mut stdin, &mut line) {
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
        tokio::spawn(async move {
            let mut receivers = managed.then(ManagedReceivers::default);
            let mut shutdown_in = shutdown.subscribe();
            loop {
                let command = tokio::select! {
                    _ = shutdown_in.changed() => None,
                    command = async { events::ready().await; receive.recv().await } => command,
                };
                match command {
                    Some(LocalCommand::Decide {
                        request,
                        decision,
                        capabilities,
                        remember_controller,
                    }) => {
                        if let Ok(mut local) = self.local.lock()
                            && let Some(pending) = local.pending.remove(&request)
                        {
                            let _ = pending.send.send(Approval {
                                decision,
                                capabilities,
                                remember_controller,
                            });
                        }
                    }
                    Some(LocalCommand::Revoke) => self.revoke(),
                    Some(LocalCommand::AbortFileTransfer { session }) => {
                        self.abort_file_transfer(session);
                    }
                    Some(LocalCommand::ApplySettings { config }) => {
                        if let Some(receivers) = &mut receivers {
                            receivers.apply(&self, &host, *config).await;
                        }
                    }
                    Some(LocalCommand::SettingsStatus { request }) => {
                        if let Some(status) = receivers
                            .as_ref()
                            .and_then(|state| state.settings_status(request))
                        {
                            report(status);
                        }
                    }
                    Some(LocalCommand::RefreshSource { request, source }) => {
                        if let Some(receivers) = &mut receivers {
                            receivers.refresh_source(&self, request, source).await;
                        }
                    }
                    Some(LocalCommand::RevokeController {
                        request,
                        scope,
                        identity,
                    }) => {
                        let id_mode = scope != "lan";
                        let owner = self.clone();
                        let result = tokio::task::spawn_blocking(move || {
                            let _guard = owner
                                .trust_changes
                                .lock()
                                .map_err(|_| nexdesk_store::StoreError::Invalid)?;
                            let identity = ControllerIdentity::parse(&identity)?;
                            nexdesk_store::Store::open()?.revoke_controller(&scope, &identity)?;
                            owner.revoke_mode(id_mode);
                            Ok::<(), nexdesk_store::StoreError>(())
                        })
                        .await;
                        let ok = matches!(result, Ok(Ok(())));
                        report(json!({"event":"settings_result", "request":request, "ok":ok}));
                    }
                    Some(LocalCommand::Configure { source, path }) => {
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
                            self.configure_shared(Some(Some(target)), Some(root));
                            report(json!({"event":"configure_result", "ok":true}));
                        } else {
                            report(json!({"event":"configure_result", "ok":false}));
                        }
                    }
                    Some(LocalCommand::SetSource { source }) => {
                        let selection = source.clone();
                        if let Ok(Some(target)) =
                            tokio::task::spawn_blocking(move || capture_target(&selection)).await
                        {
                            self.configure_shared(Some(Some(target)), None);
                            report(json!({"event":"source_result", "source":source, "ok":true}));
                        } else {
                            report(json!({"event":"source_result", "source":source, "ok":false}));
                        }
                    }
                    #[cfg(debug_assertions)]
                    Some(LocalCommand::FixtureDropTransport) => {
                        if !self.persistent {
                            self.fixture_drop
                                .send_modify(|value| *value = value.wrapping_add(1));
                        }
                    }
                    Some(LocalCommand::Rotate {
                        directory,
                        request,
                        password,
                    }) => {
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
                        let owner = host.clone();
                        let persist = self.persistent;
                        match tokio::task::spawn_blocking(move || {
                            owner.rotate(persist, directory, chosen)
                        })
                        .await
                        {
                            Ok(Ok(code)) => {
                                self.revoke_mode(directory);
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
                    Some(LocalCommand::PasswordPolicy {
                        directory,
                        mode,
                        password,
                        request,
                    }) => {
                        let password = password
                            .map(|password| {
                                let password = zeroize::Zeroizing::new(password);
                                ConnectionSecret::parse(
                                    password.as_bytes(),
                                    CredentialKind::Security,
                                )
                            })
                            .transpose();
                        if !self.persistent {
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
                        let owner = host.clone();
                        match tokio::task::spawn_blocking(move || {
                            owner.configure_authentication(directory, mode, password)
                        })
                        .await
                        {
                            Ok(Ok((mode, configured))) => {
                                self.revoke_mode(directory);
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
                    Some(LocalCommand::ReloadDirectoryProxy) => {
                        host.proxy_revision.send_replace(());
                    }
                    Some(LocalCommand::Stop) | None => break,
                }
            }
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

fn read_command(stdin: &mut impl BufRead, line: &mut Vec<u8>) -> bool {
    loop {
        let Ok(bytes) = stdin.fill_buf() else {
            return false;
        };
        if bytes.is_empty() {
            return false;
        }
        let newline = bytes.iter().position(|byte| *byte == b'\n');
        let length = newline.map_or(bytes.len(), |i| i + 1);
        if line.len() + length > 12 * 1024 {
            return false;
        }
        line.extend_from_slice(&bytes[..length]);
        stdin.consume(length);
        if newline.is_some() {
            return true;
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
            request_input: false,
            can_input: false,
            capabilities,
            remote: None,
            controller: None,
            video_enabled,
        }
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
                    .authorize_with_store(request(), None, open_store.clone())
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
    async fn trusted_only_checks_the_stored_grant_with_a_live_desktop()
    -> Result<(), Box<dyn std::error::Error>> {
        let directory = tempfile::tempdir()?;
        let store = Store::open_in(directory.path())?;
        let controller = ControllerIdentity::parse(&BASE64.encode([4; 32]))?;
        let mut settings = nexdesk_store::DesktopPreferences {
            approval_policy: ApprovalPolicy::TrustedDevices,
            ..Default::default()
        };
        let read = Capabilities::FILE_READ;
        let files = read.with(Capabilities::FILE_WRITE);
        store.save_desktop_preferences(settings.clone())?;
        store.trust_controller("lan", &controller, false, files)?;
        settings.approval_policy = ApprovalPolicy::TrustedOnly;
        store.save_desktop_preferences(settings)?;

        let host = DesktopHost::new(CaptureTarget::Pattern, true, None);
        host.configure_approval(ApprovalPolicy::TrustedOnly);
        let _slot = host.reserve(true).unwrap();
        let request = || Incoming {
            controller: Some(controller.clone()),
            ..incoming(false, files)
        };
        host.local.lock().unwrap().active.insert(
            0,
            Active {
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
            },
        );
        let path = directory.path().to_owned();
        let open_store = move || Store::open_in(&path);
        let (_, grant) = host
            .authorize_with_store(request(), None, open_store.clone())
            .await
            .unwrap();
        assert_eq!(grant.capabilities, files);
        assert_eq!(grant.approval, ApprovalPolicy::TrustedOnly);
        assert!(host.local.lock().unwrap().pending.is_empty());
        store.revoke_controller("lan", &controller)?;
        assert_eq!(
            host.authorize_with_store(request(), None, open_store)
                .await
                .err(),
            Some(StatusCode::FORBIDDEN)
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
                        decision: Decision::View,
                        capabilities: requested,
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
                        decision,
                        capabilities,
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
            request_input: true,
            can_input,
            capabilities: Capabilities::ALL.without(Capabilities::SHELL),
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
    async fn password_policy_still_requires_shell_approval() {
        let host = DesktopHost::new(CaptureTarget::Pattern, true, None);
        host.configure_approval(ApprovalPolicy::Password);
        let request = Incoming {
            ip: IpAddr::from([127, 0, 0, 1]),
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
            decision: Decision::Deny,
            capabilities: Capabilities::default(),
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
            input,
            capabilities: caps,
            clipboard_media: false,
            files: None,
            lock_on_disconnect: None,
            video_enabled: true,
            remote: None,
            controller: None,
            approval: ApprovalPolicy::Manual,
        };
        let request = |ip, can_input| Incoming {
            ip,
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
