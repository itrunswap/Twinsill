//! Local JSON operations run on the desktop worker isolates. Sessions and
//! decrypted passwords never cross the FFI boundary.
use std::sync::{
    Arc, Mutex,
    atomic::{AtomicU64, Ordering},
};
use std::time::{Duration, Instant};

use nexdesk_core::DeviceId;
use nexdesk_directory::{
    AccountClient, ServerOrigin,
    account::{AccountError, AccountEvent, AccountEvents, AuthReply, Binding, Login, Lookup},
    vault_crypto::{
        Avk, VaultError, create_vault, decrypt_device_password, encrypt_device_password, seal_avk,
        unwrap_avk,
    },
};
use nexdesk_session::pairing::{ConnectionSecret, HostIdentity};
use nexdesk_store::{AccountSession, Store, StoreError};
use serde::{Deserialize, Deserializer};
use serde_json::{Value, json};
use tokio::sync::{Mutex as AsyncMutex, watch};
use zeroize::Zeroizing;

use crate::desktop::Target;

struct Failure(&'static str);
impl From<AccountError> for Failure {
    fn from(e: AccountError) -> Self {
        Self(e.0)
    }
}
impl From<StoreError> for Failure {
    fn from(_: StoreError) -> Self {
        Self("storage_unavailable")
    }
}
impl From<VaultError> for Failure {
    fn from(_: VaultError) -> Self {
        Self("vault_invalid")
    }
}
type Result<T> = std::result::Result<T, Failure>;
const INVALID: Failure = Failure("invalid_request");
const UNAUTHORIZED: Failure = Failure("unauthorized");
const MISMATCH: Failure = Failure("identity_changed");

fn secret<'de, D: Deserializer<'de>>(input: D) -> std::result::Result<Zeroizing<String>, D::Error> {
    String::deserialize(input).map(Zeroizing::new)
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Request {
    operation: Operation,
    origin: String,
    user_id: Option<String>,
    email: Option<String>,
    display_name: Option<String>,
    #[serde(default, deserialize_with = "secret")]
    password: Zeroizing<String>,
    invite_code: Option<String>,
    device_id: Option<String>,
    alias: Option<String>,
    group_name: Option<String>,
    unattended: Option<bool>,
    #[serde(default)]
    force_transfer: bool,
    #[serde(default)]
    sync_unattended_password: bool,
    fingerprint: Option<String>,
    expected_revision: Option<u64>,
    user_code: Option<String>,
    code_id: Option<String>,
    subscription: Option<u64>,
}

#[derive(Deserialize, Clone, Copy, PartialEq)]
enum Operation {
    #[serde(rename = "account_config")]
    Config,
    #[serde(rename = "account_status")]
    Status,
    #[serde(rename = "account_login")]
    Login,
    #[serde(rename = "account_register")]
    Register,
    #[serde(rename = "account_logout")]
    Logout,
    #[serde(rename = "account_refresh_snapshot")]
    RefreshSnapshot,
    #[serde(rename = "account_bind_current_host")]
    BindCurrentHost,
    #[serde(rename = "account_unbind_device")]
    UnbindDevice,
    #[serde(rename = "account_patch_device")]
    PatchDevice,
    #[serde(rename = "account_resolve_device_secret")]
    ResolveDeviceSecret,
    #[serde(rename = "account_update_device_secret")]
    UpdateDeviceSecret,
    #[serde(rename = "account_sync_current_host")]
    SyncCurrentHost,
    #[serde(rename = "account_flow_lookup")]
    FlowLookup,
    #[serde(rename = "account_flow_approve")]
    FlowApprove,
    #[serde(rename = "account_watch_start")]
    WatchStart,
    #[serde(rename = "account_watch_next")]
    WatchNext,
    #[serde(rename = "account_watch_stop")]
    WatchStop,
}

impl Request {
    fn device(&self) -> Result<DeviceId> {
        self.device_id
            .as_deref()
            .ok_or(INVALID)?
            .parse()
            .map_err(|_| INVALID)
    }

    fn binding(&self) -> Binding<'_> {
        Binding {
            alias: self.alias.as_deref(),
            group_name: self.group_name.as_deref(),
            unattended: self.unattended,
        }
    }

    fn check_user(&self, session: &AccountSession) -> Result<()> {
        if self
            .user_id
            .as_ref()
            .is_some_and(|id| id != &session.user_id)
        {
            return Err(Failure("session_changed"));
        }
        Ok(())
    }
}

static NEXT: AtomicU64 = AtomicU64::new(1);
// Serialized only for account mutations and refresh rotation, never held by
// an idle WebSocket or by local/LAN operations.
static SERIAL: AsyncMutex<()> = AsyncMutex::const_new(());

struct Ticket {
    id: u64,
    origin: ServerOrigin,
    device: DeviceId,
    expires: Instant,
    pin: HostIdentity,
    secret: ConnectionSecret,
}
static TICKETS: Mutex<Vec<Ticket>> = Mutex::new(Vec::new());

pub(crate) fn consume(id: u64, target: &Target) -> Option<(HostIdentity, ConnectionSecret)> {
    let Target::Directory(origin, device) = target else {
        return None;
    };
    let mut tickets = TICKETS.lock().ok()?;
    let index = tickets
        .iter()
        .position(|t| t.id == id && origin == &t.origin && device == &t.device)?;
    let item = tickets.swap_remove(index);
    (item.expires > Instant::now()).then_some((item.pin, item.secret))
}

fn issue(
    origin: &ServerOrigin,
    device: DeviceId,
    pin: HostIdentity,
    secret: ConnectionSecret,
) -> Result<Value> {
    let id = NEXT.fetch_add(1, Ordering::Relaxed);
    let ttl = Duration::from_secs(20);
    let mut tickets = TICKETS.lock().map_err(|_| INVALID)?;
    if tickets.len() >= 16 {
        return Err(Failure("rate_limited"));
    }
    tickets.push(Ticket {
        id,
        origin: origin.clone(),
        device,
        expires: Instant::now() + ttl,
        pin,
        secret,
    });
    tokio::spawn(async move {
        tokio::time::sleep(ttl).await;
        if let Ok(mut tickets) = TICKETS.lock() {
            tickets.retain(|t| t.id != id);
        }
    });
    Ok(json!({"ticket":id}))
}

struct Watch {
    id: u64,
    origin: ServerOrigin,
    user_id: String,
    access: Zeroizing<String>,
    events: Arc<AsyncMutex<AccountEvents>>,
    cancel: watch::Sender<()>,
}
static WATCH: Mutex<Option<Watch>> = Mutex::new(None);

fn stop(origin: &ServerOrigin, id: Option<u64>) {
    if let Ok(mut watch) = WATCH.lock()
        && watch
            .as_ref()
            .is_some_and(|w| &w.origin == origin && id.is_none_or(|i| i == w.id))
    {
        *watch = None;
    } else if id.is_some() {
        return;
    }
    if let Ok(mut tickets) = TICKETS.lock() {
        tickets.retain(|t| &t.origin != origin);
    }
}

fn start(client: &AccountClient, session: &AccountSession) -> Result<Value> {
    let id = NEXT.fetch_add(1, Ordering::Relaxed);
    *WATCH.lock().map_err(|_| INVALID)? = Some(Watch {
        id,
        origin: client.origin().clone(),
        user_id: session.user_id.clone(),
        access: session.access_token.clone(),
        events: Arc::new(AsyncMutex::new(client.subscribe(&session.access_token))),
        cancel: watch::channel(()).0,
    });
    Ok(json!({"subscription":id}))
}

fn client(origin: &ServerOrigin) -> Result<AccountClient> {
    Ok(AccountClient::with_proxy(
        origin.clone(),
        Store::shared()?.directory_proxy()?,
    )?)
}

fn current(origin: &ServerOrigin) -> Result<AccountSession> {
    Store::shared()?
        .read_account_session(origin)?
        .ok_or(UNAUTHORIZED)
}

fn clear(origin: &ServerOrigin) -> Result<()> {
    stop(origin, None);
    Ok(Store::shared()?.clear_account_session(origin)?)
}

fn save(origin: &ServerOrigin, reply: AuthReply, avk: Avk) -> Result<AccountSession> {
    let session = AccountSession {
        user_id: reply.user.id,
        email: reply.user.email,
        access_token: reply.access_token,
        refresh_token: reply.refresh_token,
        avk,
    };
    Store::shared()?.write_account_session(origin, &session)?;
    Ok(session)
}

async fn rotate(client: &AccountClient, mut session: AccountSession) -> Result<AccountSession> {
    let origin = client.origin();
    match client.refresh(&session.refresh_token).await {
        Ok(reply) if reply.user.id == session.user_id => {
            let previous = std::mem::replace(&mut session.refresh_token, reply.refresh_token);
            session.access_token = reply.access_token;
            session.email = reply.user.email;
            if Store::shared()?.update_account_session_if_current(
                origin,
                &previous,
                Some(&session),
            )? {
                return Ok(session);
            }
        }
        Ok(_) | Err(AccountError("unauthorized" | "banned")) => {
            if Store::shared()?.update_account_session_if_current(
                origin,
                &session.refresh_token,
                None,
            )? {
                stop(origin, None);
                return Err(UNAUTHORIZED);
            }
        }
        Err(e) => return Err(e.into()),
    }
    // Another process may already have refreshed the shared profile.
    let latest = current(origin)?;
    if latest.user_id != session.user_id {
        return Err(UNAUTHORIZED);
    }
    Ok(latest)
}

async fn next(origin: &ServerOrigin, id: u64) -> Result<Value> {
    let stopped = Failure("subscription_stopped");
    let (events, mut cancel) = {
        let watch = WATCH.lock().map_err(|_| INVALID)?;
        let w = watch
            .as_ref()
            .filter(|w| w.id == id && &w.origin == origin)
            .ok_or(stopped)?;
        (w.events.clone(), w.cancel.subscribe())
    };
    let event = tokio::select! {
        _=cancel.changed()=>return Err(Failure("subscription_stopped")),
        result=async{events.lock().await.next_event().await}=>result
    };
    if matches!(&event,Ok(AccountEvent::AccountUpdated{status,..}) if status=="banned")
        || event.is_err()
    {
        let _guard = SERIAL.lock().await;
        let session = current(origin)?;
        let same_access = {
            let watch = WATCH.lock().map_err(|_| INVALID)?;
            let w = watch
                .as_ref()
                .filter(|w| w.id == id && w.user_id == session.user_id)
                .ok_or(Failure("subscription_stopped"))?;
            w.access == session.access_token
        };
        if let Err(AccountError("unauthorized")) = event {
            let client = client(origin)?;
            let session = if same_access {
                rotate(&client, session).await?
            } else {
                session
            };
            *events.lock().await = client.subscribe(&session.access_token);
            if let Some(w) = WATCH
                .lock()
                .map_err(|_| INVALID)?
                .as_mut()
                .filter(|w| w.id == id)
            {
                w.access = session.access_token
            }
            return Ok(json!(AccountEvent::Disconnected));
        }
        if event.is_ok() {
            clear(origin)?;
        }
    }
    Ok(json!(event?))
}

async fn authenticate(client: &AccountClient, r: &Request) -> Result<Value> {
    let login = Login {
        email: r.email.as_deref().ok_or(INVALID)?,
        password: &r.password,
        client_kind: "desktop",
        client_label: "Twinsill Desktop",
    };
    if !(8..=1024).contains(&login.password.len()) {
        return Err(INVALID);
    }
    let (reply, key) = if r.operation == Operation::Register {
        let (key, vault) = create_vault(login.password)?;
        let reply = client
            .register(
                login,
                r.display_name.as_deref().ok_or(INVALID)?,
                r.invite_code.as_deref(),
                &vault,
            )
            .await?;
        (reply, key)
    } else {
        let reply = client.login(login).await?;
        let key = unwrap_avk(reply.vault.as_ref().ok_or(INVALID)?, &r.password)?;
        (reply, key)
    };
    let user = json!(reply.user);
    stop(client.origin(), None);
    save(client.origin(), reply, key)?;
    Ok(user)
}

async fn authorized(client: &AccountClient, r: &Request, s: &AccountSession) -> Result<Value> {
    use Operation::*;
    let access = s.access_token.as_str();
    let origin = client.origin();
    match r.operation {
        WatchStart => return start(client, s),
        RefreshSnapshot => {
            let (user, devices) = tokio::try_join!(client.me(access), client.devices(access))?;
            if user.id != s.user_id {
                return Err(UNAUTHORIZED);
            }
            return Ok(json!({"user":user,"devices":devices}));
        }
        FlowLookup | FlowApprove => {
            let code = r.user_code.as_deref().ok_or(INVALID)?;
            let flow = client
                .device_flow_lookup(access, Lookup::UserCode(code))
                .await?;
            let public = flow
                .ephemeral_pubkey
                .as_deref()
                .ok_or(Failure("missing_public_key"))?;
            if r.operation == FlowLookup {
                return Ok(json!(flow));
            }
            if r.code_id.as_ref() != Some(&flow.code_id) || flow.user_code != code {
                return Err(INVALID);
            }
            let sealed = seal_avk(&s.avk, public)?;
            client
                .device_flow_approve(access, &flow.code_id, code, &sealed)
                .await?;
            return Ok(json!(true));
        }
        _ => {}
    }
    let device = r.device()?;
    let id = device.to_string();
    match r.operation {
        BindCurrentHost | SyncCurrentHost => {
            let bind = r.operation == BindCurrentHost;
            if bind {
                let nonce = client.bind_challenge(access, &device).await?;
                let signature =
                    Store::shared()?.sign_device_bind_proof(origin, &s.user_id, &device, &nonce)?;
                client
                    .bind(
                        access,
                        &device,
                        &nonce,
                        &signature,
                        r.binding(),
                        r.force_transfer,
                    )
                    .await?;
            }
            if r.sync_unattended_password {
                // Verify ownership before opening the ID password. Re-sync
                // does not have a fresh challenge so check the binding too.
                if !bind
                    && !client.devices(access).await?.iter().any(|d| {
                        d.device_id == id
                            && !d.revoked
                            && Some(&d.fingerprint) == r.fingerprint.as_ref()
                    })
                {
                    return Err(MISMATCH);
                }
                let stored = Store::shared()
                    .and_then(|store| store.encrypt_current_host_password(&device, &s.avk));
                let (fingerprint, item) = match stored {
                    Ok(Some(item)) => item,
                    Ok(None) if bind => return Err(Failure("bound_password_required")),
                    Ok(None) => return Err(Failure("security_password_required")),
                    Err(_) if bind => return Err(Failure("bound_sync_failed")),
                    Err(e) => return Err(e.into()),
                };
                if !bind && r.fingerprint.as_ref() != Some(&fingerprint) {
                    return Err(MISMATCH);
                }
                let rev = if bind {
                    0
                } else {
                    r.expected_revision.ok_or(INVALID)?
                };
                if let Err(e) = client
                    .put_vault(access, &device, &fingerprint, &item, rev)
                    .await
                {
                    // Binding committed. Never replay it or silently overwrite a concurrent edit.
                    if bind {
                        return Err(Failure("bound_sync_failed"));
                    }
                    return Err(e.into());
                }
            }
        }
        UnbindDevice => {
            client.unbind_device(access, &device).await?;
            if let Ok(mut tickets) = TICKETS.lock() {
                tickets.retain(|t| &t.origin != origin || t.device != device);
            }
        }
        PatchDevice => client.patch_device(access, &device, r.binding()).await?,
        ResolveDeviceSecret | UpdateDeviceSecret => {
            let fingerprint = r.fingerprint.as_deref().ok_or(INVALID)?;
            let pin = fingerprint.parse::<HostIdentity>().map_err(|_| MISMATCH)?;
            if Store::shared()?
                .directory_pin(origin, &device)?
                .is_some_and(|old| old != pin)
            {
                return Err(MISMATCH);
            }
            if r.operation == ResolveDeviceSecret {
                let vault = client.get_vault(access, &device).await?;
                if vault.fingerprint != fingerprint {
                    return Err(MISMATCH);
                }
                let clear = decrypt_device_password(&s.avk, &id, &vault.item)?;
                let secret = ConnectionSecret::entered(clear.as_bytes()).map_err(|_| INVALID)?;
                return issue(origin, device, pin, secret);
            }
            ConnectionSecret::entered(r.password.as_bytes()).map_err(|_| INVALID)?;
            let item = encrypt_device_password(&s.avk, &id, &r.password)?;
            client
                .put_vault(
                    access,
                    &device,
                    fingerprint,
                    &item,
                    r.expected_revision.ok_or(INVALID)?,
                )
                .await?;
        }
        _ => return Err(INVALID),
    }
    Ok(json!(true))
}

async fn dispatch(r: Request) -> Result<Value> {
    use Operation::*;
    let origin: ServerOrigin = r.origin.parse().map_err(|_| INVALID)?;
    match r.operation {
        WatchNext => return next(&origin, r.subscription.ok_or(INVALID)?).await,
        WatchStop => {
            stop(&origin, Some(r.subscription.ok_or(INVALID)?));
            return Ok(json!(true));
        }
        Config => return Ok(json!(client(&origin)?.auth_config().await?)),
        _ => {}
    }
    let _guard = SERIAL.lock().await;
    if r.operation == Status {
        return Ok(match Store::shared()?.read_account_session(&origin)? {
            Some(s) => json!({"user_id":s.user_id,"email":s.email}),
            None => Value::Null,
        });
    }
    if matches!(r.operation, Login | Register) {
        return authenticate(&client(&origin)?, &r).await;
    }
    let session = current(&origin)?;
    r.check_user(&session)?;
    if r.operation == Logout {
        clear(&origin)?;
        if let Ok(client) = client(&origin) {
            let _ = tokio::time::timeout(Duration::from_secs(4), async {
                if let Err(AccountError("unauthorized")) =
                    client.logout(&session.access_token).await
                    && let Ok(reply) = client.refresh(&session.refresh_token).await
                {
                    let _ = client.logout(&reply.access_token).await;
                }
            })
            .await;
        }
        return Ok(json!(true));
    }
    let client = client(&origin)?;
    let result = authorized(&client, &r, &session).await;
    if matches!(result, Err(Failure("unauthorized"))) {
        let fresh = rotate(&client, session).await?;
        return authorized(&client, &r, &fresh).await;
    }
    result
}

pub(crate) fn execute(request: Request) -> Value {
    let Ok(runtime) = crate::runtime() else {
        return json!({"error":"unavailable"});
    };
    match runtime.block_on(dispatch(request)) {
        Ok(value) => json!({"ok":value}),
        Err(e) => json!({"error":e.0}),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn cloud_ticket_is_bound_to_one_target_and_never_exposes_the_password() {
        let origin = "https://one.test".parse().unwrap();
        let device: DeviceId = "123456789".parse().unwrap();
        let pin: HostIdentity = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"
            .parse()
            .unwrap();
        let create = || {
            let secret = ConnectionSecret::entered(b"only-in-rust").unwrap();
            let reply = issue(&origin, device.clone(), pin, secret).ok().unwrap();
            assert_eq!(reply.as_object().unwrap().len(), 1);
            reply["ticket"].as_u64().unwrap()
        };
        let first = create();
        let other = create();
        let target = Target::Directory(origin.clone(), device.clone());
        assert!(
            consume(
                first,
                &Target::Directory("https://two.test".parse().unwrap(), device)
            )
            .is_none()
        );
        assert!(
            consume(
                first,
                &Target::Directory(origin.clone(), "987654321".parse().unwrap())
            )
            .is_none()
        );
        assert_eq!(consume(first, &target).unwrap().0, pin);
        assert!(consume(first, &target).is_none());
        stop(&origin, None);
        assert!(consume(other, &target).is_none());
    }
}
