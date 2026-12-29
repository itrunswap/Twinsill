#![forbid(unsafe_code)]

mod api;
mod auth;
mod credentials;
mod host;
mod metrics;
mod ops_api;
mod server;
mod static_files;
mod store;
mod user_api;
mod ws_user;

use std::{
    collections::{HashMap, VecDeque},
    env, io,
    net::{IpAddr, SocketAddr},
    path::{Path, PathBuf},
    sync::{
        Arc, Mutex,
        atomic::{AtomicU64, Ordering::Relaxed},
    },
    time::{Duration, Instant, SystemTime, UNIX_EPOCH},
};

use axum::{
    Json, Router,
    extract::{ConnectInfo, DefaultBodyLimit, Path as PathParam, State},
    http::{HeaderMap, StatusCode, header},
    middleware::from_fn_with_state,
    response::{IntoResponse, Response},
    routing::{get, post},
};
use base64::{
    Engine,
    engine::general_purpose::{STANDARD, URL_SAFE_NO_PAD},
};
use host::upgrade_host;
#[cfg(test)]
use host::{Connection as Device, RegistrationSlot, registration_result};
use nexdesk_core::{DeviceId, PAIRING_HEADER, SCOPED_PAIRING_VERSION, rate_limit_key};
use nexdesk_directory::{
    BODY_LIMIT, DevicePresence, IceConfiguration, IceServer, OpenRequest, PROTOCOL_VERSION,
    PairStep, REGISTRY_NOT_READY, ROUTE_ISSUE_HEADER, RoutedRequest, ServerOrigin, SessionRoute,
    token_bytes, valid_ice_url,
};
use ring::{
    digest, hmac,
    rand::{SecureRandom, SystemRandom},
};
use serde_json::{Value, json};
use server::AuthMode;
use tokio::sync::{Semaphore, oneshot, watch};
#[cfg(test)]
use {
    axum::body::Body,
    static_files::open_asset,
    tokio::{fs, io::AsyncReadExt, sync::mpsc},
    tokio_util::io::ReaderStream,
};

use store::Registry;
#[cfg(test)]
use {nexdesk_directory::ToHost, store::Enrollment};

const MAX_SOURCE_ONLINE: usize = 16;
const MAX_ROUTES: usize = 512;
const MAX_DEVICE_ROUTES: usize = 8;
const MAX_SOURCE_ROUTES: usize = 4;
const MAX_SOURCE_DEVICE_ROUTES: usize = 2;
const MAX_SOURCE_REGISTRATIONS: usize = 4;
const MAX_LOOKUPS: usize = 512;
const MAX_SOURCE_LOOKUPS: usize = 24;
const MAX_SOURCE_DEVICE_LOOKUPS: usize = 6;
const ROUTE_START_LIFE: Duration = Duration::from_secs(12);
const ROUTE_LIFE: Duration = nexdesk_core::PAIRING_WINDOW;
const WINDOW: Duration = Duration::from_secs(30);
const HEARTBEAT: Duration = Duration::from_secs(10);

struct Service {
    origin: ServerOrigin,
    registry: Arc<Registry>,
    enrollment: Option<[u8; 32]>,
    proxies: Vec<TrustedProxy>,
    shutdown: watch::Sender<bool>,
    web: PathBuf,
    ice: IcePolicy,
    live: Mutex<Live>,
    serial: AtomicU64,
    pairing_slots: Arc<Semaphore>,
    metrics: metrics::Metrics,
}

#[derive(Default)]
struct Live {
    mode: AuthMode,
    max_online: Option<usize>,
    draining: bool,
    auth_attempts: VecDeque<(IpAddr, bool, Instant)>,
    user_watchers: HashMap<String, Vec<ws_user::Watcher>>,
    devices: host::Devices,
    routes: HashMap<String, Route>,
    open_attempts: VecDeque<(IpAddr, Instant)>,
    opens: VecDeque<(IpAddr, DeviceId, Instant)>,
    presence_queries: VecDeque<(IpAddr, DeviceId, Instant)>,
    registrations: HashMap<IpAddr, usize>,
}

struct Route {
    device: DeviceId,
    lease: u64,
    source: IpAddr,
    expires: Instant,
    state: RouteState,
    scoped: bool,
    host_ice: IceConfiguration,
    access_hash: Option<String>,
}

#[derive(Clone, Copy, Eq, PartialEq)]
enum RouteState {
    New,
    Starting,
    AwaitingProof,
    Authenticating,
    Ready,
}

struct RouteTransition<'a> {
    live: &'a Mutex<Live>,
    id: &'a str,
}

impl Drop for RouteTransition<'_> {
    fn drop(&mut self) {
        if let Ok(mut live) = self.live.lock()
            && live.routes.get(self.id).is_some_and(|route| {
                matches!(
                    route.state,
                    RouteState::Starting | RouteState::Authenticating
                )
            })
        {
            live.routes.remove(self.id);
        }
    }
}

type Reply = (StatusCode, Value);

struct Dispatch {
    call: RoutedRequest,
    result: oneshot::Sender<Reply>,
}

struct IcePolicy {
    stun: Vec<String>,
    turn: Vec<String>,
    secret: Option<hmac::Key>,
    relay_only: bool,
}

impl IcePolicy {
    fn read(mode: AuthMode) -> io::Result<(Self, Option<[u8; 32]>)> {
        fn urls(name: &str, kinds: &[&str]) -> Result<Vec<String>, io::Error> {
            let raw = env::var(name).unwrap_or_default();
            let values: Vec<String> = raw
                .split(|character: char| character.is_whitespace() || character == ',')
                .filter(|value| !value.is_empty())
                .map(str::to_owned)
                .collect();
            if values.len() > 4
                || values.iter().any(|value| {
                    !valid_ice_url(value)
                        || !value
                            .split_once(':')
                            .is_some_and(|(kind, _)| kinds.contains(&kind))
                })
            {
                return Err(io::Error::other(format!("invalid {name} URLs")));
            }
            Ok(values)
        }
        let stun = urls("NEXDESK_STUN_URLS", &["stun", "stuns"])?;
        let turn = urls("NEXDESK_TURN_URLS", &["turn", "turns"])?;
        let enrollment = if mode == AuthMode::Saas {
            None
        } else {
            enrollment_key(
                !turn.is_empty(),
                env::var("NEXDESK_ENROLLMENT_KEY").ok().as_deref(),
                env::var("NEXDESK_ALLOW_OPEN_ENROLLMENT").as_deref() == Ok("1"),
            )?
        };
        let secret = turn_secret(
            !turn.is_empty(),
            env::var("NEXDESK_TURN_SECRET").ok().as_deref(),
        )?;
        let relay_only = env::var("NEXDESK_ICE_RELAY_ONLY").as_deref() == Ok("1");
        if relay_only && turn.is_empty() {
            return Err(io::Error::other("relay-only mode requires TURN"));
        }
        Ok((
            Self {
                stun,
                turn,
                relay_only,
                secret,
            },
            enrollment,
        ))
    }

    fn configuration(&self, authenticated: bool) -> Result<IceConfiguration, StatusCode> {
        self.with_lifetime(authenticated, 900)
    }

    fn with_lifetime(
        &self,
        authenticated: bool,
        seconds: u64,
    ) -> Result<IceConfiguration, StatusCode> {
        let mut servers = Vec::new();
        if !self.stun.is_empty() {
            servers.push(IceServer {
                urls: self.stun.clone(),
                username: String::new(),
                credential: String::new(),
            });
        }
        if let Some(secret) = self
            .secret
            .as_ref()
            .filter(|_| authenticated && !self.turn.is_empty())
        {
            let expiry = SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .map_err(|_| StatusCode::SERVICE_UNAVAILABLE)?
                .as_secs()
                + seconds;
            let username = format!("{expiry}:{}", random::<12>()?);
            let credential = STANDARD.encode(hmac::sign(secret, username.as_bytes()).as_ref());
            servers.push(IceServer {
                urls: self.turn.clone(),
                username,
                credential,
            });
        }
        Ok(IceConfiguration {
            servers,
            relay_only: authenticated && self.relay_only,
        })
    }
}

fn turn_secret(required: bool, value: Option<&str>) -> io::Result<Option<hmac::Key>> {
    let value = value.filter(|secret| !secret.is_empty());
    if (required || value.is_some()) && value.is_none_or(|secret| secret.trim().len() < 32) {
        return Err(io::Error::other(
            "NEXDESK_TURN_SECRET must contain at least 32 bytes",
        ));
    }
    Ok(value.map(|secret| hmac::Key::new(hmac::HMAC_SHA1_FOR_LEGACY_USE_ONLY, secret.as_bytes())))
}

fn enrollment_key(turn: bool, key: Option<&str>, allow_open: bool) -> io::Result<Option<[u8; 32]>> {
    let key = key.filter(|value| !value.is_empty());
    if turn
        && match key {
            Some(value) => value.trim().len() < 32,
            None => !allow_open,
        }
    {
        return Err(io::Error::other(
            "NEXDESK_TURN_URLS requires NEXDESK_ENROLLMENT_KEY of at least 32 bytes. For open testing only, unset the key and set NEXDESK_ALLOW_OPEN_ENROLLMENT=1.",
        ));
    }
    Ok(key.map(|value| sha256(value.as_bytes())))
}

#[tokio::main]
async fn main() -> Result<(), Box<dyn std::error::Error + Send + Sync>> {
    let args: Vec<_> = env::args().skip(1).collect();
    if args.as_slice() == ["--version"] {
        println!("Twinsill directory {}", env!("CARGO_PKG_VERSION"));
        return Ok(());
    }
    if let [command, db, device] = args.as_slice()
        && matches!(command.as_str(), "revoke" | "unban")
    {
        let registry = Registry::open(Path::new(db))?;
        let id = device.parse()?;
        let revoke = command == "revoke";
        let changed = if revoke {
            registry.revoke(&id)?
        } else {
            registry.unban(&id)?
        };
        if !changed {
            return Err(io::Error::other("device does not exist").into());
        }
        println!(
            "{}",
            if revoke {
                "Device revoked"
            } else {
                "Device unbanned"
            }
        );
        return Ok(());
    }
    if let [command, db, username] = args.as_slice()
        && command == "init-ops-admin"
    {
        server::init_admin(Path::new(db), username).await?;
        return Ok(());
    }
    if let [command, db, destination] = args.as_slice()
        && command == "backup"
    {
        if !Path::new(db).is_file() {
            return Err(io::Error::other("source registry does not exist").into());
        }
        Registry::open(Path::new(db))?.backup(Path::new(destination))?;
        println!("Registry backup completed");
        return Ok(());
    }
    if let [command, db, options @ ..] = args.as_slice()
        && command == "prune-revoked"
    {
        let days = match options {
            [] => 0,
            [flag, days] if flag == "--older-than-days" => days.parse::<u32>()?,
            _ => {
                return Err(io::Error::other(
                    "Usage: twinsill-signaling prune-revoked DATABASE [--older-than-days N]",
                )
                .into());
            }
        };
        if !Path::new(db).is_file() {
            return Err(io::Error::other("source registry does not exist").into());
        }
        let count = Registry::open(Path::new(db))?.prune_revoked(days)?;
        println!("Pruned {count} revoked devices");
        return Ok(());
    }
    if !args.is_empty() {
        return Err(io::Error::other(
            "Usage: twinsill-signaling [revoke DATABASE DEVICE_ID | unban DATABASE DEVICE_ID | init-ops-admin DATABASE USERNAME | backup DATABASE OUTPUT | prune-revoked DATABASE [--older-than-days N]]",
        )
        .into());
    }
    let mode = AuthMode::read()?;
    let (ice, enrollment) = IcePolicy::read(mode)?;
    let listen: SocketAddr = env::var("NEXDESK_SIGNAL_LISTEN")
        .unwrap_or_else(|_| "127.0.0.1:54000".into())
        .parse()?;
    let listener = tokio::net::TcpListener::bind(listen).await?;
    let address = listener.local_addr()?;
    let origin: ServerOrigin = env::var("NEXDESK_SIGNAL_ORIGIN")
        .unwrap_or_else(|_| format!("http://{address}"))
        .parse()?;
    let database = env::var_os("NEXDESK_SIGNAL_DB")
        .map_or_else(|| PathBuf::from("nexdesk-directory.sqlite3"), PathBuf::from);
    let web = env::var_os("NEXDESK_WEB_ROOT")
        .map(PathBuf::from)
        .unwrap_or_else(|| {
            env::current_exe()
                .ok()
                .and_then(|path| Some(path.parent()?.join("web")))
                .filter(|path| path.is_dir())
                .unwrap_or_else(|| PathBuf::from("apps/web/dist"))
        });
    let mut registry = Registry::open(&database)?;
    registry.max_devices = server::capacity("NEXDESK_MAX_DEVICES", 10_000)?;
    let max_online = Some(server::capacity("NEXDESK_MAX_ONLINE", 1024)? as usize);
    let service = Arc::new(Service {
        origin,
        registry: Arc::new(registry),
        enrollment,
        proxies: trusted_proxies(&env::var("NEXDESK_TRUSTED_PROXY").unwrap_or_default())?,
        shutdown: watch::channel(false).0,
        web,
        ice,
        live: Mutex::new(Live {
            mode,
            max_online,
            ..Live::default()
        }),
        serial: AtomicU64::new(1),
        pairing_slots: Arc::new(Semaphore::new(64)),
        metrics: metrics::Metrics::default(),
    });
    let metrics_address = metrics::start(service.clone()).await?;
    let ops_address = server::start_ops(service.clone()).await?;
    let accounts = Router::new()
        .nest("/api/v1/auth", auth::routes())
        .nest("/api/v1/user", user_api::routes())
        .route("/api/v1/ws/user", get(ws_user::upgrade))
        .layer(from_fn_with_state(service.clone(), api::user_boundary));
    let app = Router::new()
        .merge(accounts)
        .route("/healthz", get(health))
        .route("/readyz", get(readiness))
        .route("/api/v1/host", get(upgrade_host))
        .route("/api/v1/devices/{device}/presence", get(presence))
        .route(
            "/api/v1/devices/{device}/session",
            post(open_route).layer(from_fn_with_state(service.clone(), metrics::open)),
        )
        .route(
            "/api/v1/sessions/{route}/{step}",
            post(transfer).layer(from_fn_with_state(service.clone(), metrics::handshake)),
        )
        .fallback(static_files::user)
        .layer(DefaultBodyLimit::max(BODY_LIMIT))
        .with_state(service.clone());
    #[cfg(unix)]
    let mut terminate = tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate())?;
    println!("{}", json!({"event":"ready","listen":address}));
    if let Some(address) = ops_address {
        println!("{}", json!({"event":"ops_ready","listen":address}));
    }
    if let Some(address) = metrics_address {
        println!("{}", json!({"event":"metrics_ready","listen":address}));
    }
    let shutdown = service.shutdown.clone();
    let cache_task = tokio::spawn(refresh_registry(
        service.registry.clone(),
        shutdown.subscribe(),
    ));
    let result = axum::serve(
        listener,
        app.into_make_service_with_connect_info::<SocketAddr>(),
    )
    .with_graceful_shutdown(async move {
        #[cfg(unix)]
        tokio::select! {
            _ = tokio::signal::ctrl_c() => {},
            _ = terminate.recv() => {},
        }
        #[cfg(not(unix))]
        let _ = tokio::signal::ctrl_c().await;
        shutdown.send_replace(true);
    })
    .await;
    // Upgraded WebSockets are detached from axum's HTTP drain.
    service.shutdown.send_replace(true);
    service.shutdown.closed().await;
    cache_task.await?;
    let registry = service.registry.clone();
    tokio::task::spawn_blocking(move || registry.checkpoint()).await??;
    result?;
    Ok(())
}

async fn health() -> Json<Value> {
    Json(json!({"ok":true,"protocol":PROTOCOL_VERSION}))
}

async fn readiness(State(service): State<Arc<Service>>) -> Response {
    let status = service.registry.readiness();
    let code = if status.ok {
        StatusCode::OK
    } else {
        StatusCode::SERVICE_UNAVAILABLE
    };
    (code, [(header::CACHE_CONTROL, "no-store")], Json(status)).into_response()
}

async fn refresh_registry(registry: Arc<Registry>, mut shutdown: watch::Receiver<bool>) {
    let mut timer = tokio::time::interval(Duration::from_secs(1));
    timer.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
    loop {
        tokio::select! {
            _ = shutdown.wait_for(|stop| *stop) => break,
            _ = timer.tick() => {}
        }
        let registry = registry.clone();
        if !matches!(
            tokio::task::spawn_blocking(move || registry.refresh()).await,
            Ok(Ok(()))
        ) {
            eprintln!("Failed to refresh device revocations");
        }
    }
}

// A bare 503 can also come from a proxy, a full queue or a host. Only
// the registry guard can identify a readiness failure on the wire.
#[derive(Debug, PartialEq)]
enum RouteError {
    NotReady,
    Status(StatusCode),
}

impl From<StatusCode> for RouteError {
    fn from(status: StatusCode) -> Self {
        Self::Status(status)
    }
}

impl IntoResponse for RouteError {
    fn into_response(self) -> Response {
        match self {
            Self::NotReady => (
                StatusCode::SERVICE_UNAVAILABLE,
                [
                    (ROUTE_ISSUE_HEADER, REGISTRY_NOT_READY),
                    ("cache-control", "no-store"),
                ],
            )
                .into_response(),
            Self::Status(status) => status.into_response(),
        }
    }
}

async fn open_route(
    State(service): State<Arc<Service>>,
    PathParam(device): PathParam<String>,
    ConnectInfo(source): ConnectInfo<SocketAddr>,
    headers: HeaderMap,
    Json(request): Json<OpenRequest>,
) -> Result<Json<SessionRoute>, RouteError> {
    check_origin(&service, &headers)?;
    if !service.registry.ready() {
        return Err(RouteError::NotReady);
    }
    if request.version != PROTOCOL_VERSION {
        return Err(StatusCode::BAD_REQUEST.into());
    }
    let device: DeviceId = device.parse().map_err(|_| StatusCode::BAD_REQUEST)?;
    let source = client_address(&service, source, &headers)?;
    let now = Instant::now();
    let mut live = service
        .live
        .lock()
        .map_err(|_| StatusCode::SERVICE_UNAVAILABLE)?;
    if live.draining {
        return Err(StatusCode::SERVICE_UNAVAILABLE.into());
    }
    admit_open_attempt(&mut live.open_attempts, source, now)?;
    live.routes.retain(|_, route| route.expires > now);
    if live.routes.len() >= MAX_ROUTES {
        return Err(StatusCode::TOO_MANY_REQUESTS.into());
    }
    let host = live.devices.get(&device).ok_or(StatusCode::NOT_FOUND)?;
    let lease = host.lease;
    let scoped = host.scoped && supports_scoped_pairing(&headers);
    if !scoped && service.ice.relay_only {
        return Err(StatusCode::UPGRADE_REQUIRED.into());
    }
    let target_routes = live.routes.values().filter(|route| route.device == device);
    let key = rate_limit_key(source);
    let source_routes = live
        .routes
        .values()
        .filter(|route| rate_limit_key(route.source) == key);
    if target_routes.count() >= MAX_DEVICE_ROUTES
        || source_routes.clone().count() >= MAX_SOURCE_ROUTES
        || source_routes.filter(|route| route.device == device).count() >= MAX_SOURCE_DEVICE_ROUTES
    {
        return Err(StatusCode::TOO_MANY_REQUESTS.into());
    }
    admit_target_open(&mut live.opens, source, &device, now)?;
    let id = random::<32>()?;
    let ice = service.ice.configuration(false)?;
    live.routes.insert(
        id.clone(),
        Route {
            device,
            lease,
            source,
            expires: now + ROUTE_START_LIFE,
            state: RouteState::New,
            scoped,
            host_ice: ice.clone(),
            access_hash: api::access_hash(&headers),
        },
    );
    Ok(Json(SessionRoute {
        id,
        ice,
        pairing: scoped.then_some(SCOPED_PAIRING_VERSION),
    }))
}

fn supports_scoped_pairing(headers: &HeaderMap) -> bool {
    headers
        .get(PAIRING_HEADER)
        .and_then(|value| value.to_str().ok())
        .and_then(|version| version.parse::<u8>().ok())
        == Some(SCOPED_PAIRING_VERSION)
}

async fn presence(
    State(service): State<Arc<Service>>,
    PathParam(device): PathParam<String>,
    ConnectInfo(source): ConnectInfo<SocketAddr>,
    headers: HeaderMap,
) -> Result<impl IntoResponse, StatusCode> {
    check_origin(&service, &headers)?;
    if !service.registry.ready() {
        return Err(StatusCode::SERVICE_UNAVAILABLE);
    }
    let device: DeviceId = device.parse().map_err(|_| StatusCode::BAD_REQUEST)?;
    let source = client_address(&service, source, &headers)?;
    let mut live = service
        .live
        .lock()
        .map_err(|_| StatusCode::SERVICE_UNAVAILABLE)?;
    admit_lookup(&mut live.presence_queries, source, &device, Instant::now())?;
    Ok((
        [(header::CACHE_CONTROL, "no-store")],
        Json(DevicePresence {
            online: live.devices.contains_key(&device),
        }),
    ))
}

fn admit_open_attempt(
    attempts: &mut VecDeque<(IpAddr, Instant)>,
    source: IpAddr,
    now: Instant,
) -> Result<(), StatusCode> {
    let source = rate_limit_key(source);
    attempts.retain(|(_, at)| now.saturating_duration_since(*at) < WINDOW);
    if attempts.len() >= MAX_LOOKUPS
        || attempts.iter().filter(|(ip, _)| *ip == source).count() >= MAX_SOURCE_LOOKUPS
    {
        return Err(StatusCode::TOO_MANY_REQUESTS);
    }
    attempts.push_back((source, now));
    Ok(())
}

fn admit_target_open(
    requests: &mut VecDeque<(IpAddr, DeviceId, Instant)>,
    source: IpAddr,
    device: &DeviceId,
    now: Instant,
) -> Result<(), StatusCode> {
    let source = rate_limit_key(source);
    requests.retain(|(_, _, at)| now.saturating_duration_since(*at) < WINDOW);
    if requests
        .iter()
        .filter(|(ip, target, _)| *ip == source && target == device)
        .count()
        >= MAX_SOURCE_DEVICE_LOOKUPS
    {
        return Err(StatusCode::TOO_MANY_REQUESTS);
    }
    requests.push_back((source, device.clone(), now));
    Ok(())
}

fn admit_lookup(
    requests: &mut VecDeque<(IpAddr, DeviceId, Instant)>,
    source: IpAddr,
    device: &DeviceId,
    now: Instant,
) -> Result<(), StatusCode> {
    let source = rate_limit_key(source);
    requests.retain(|(_, _, at)| now.saturating_duration_since(*at) < WINDOW);
    if requests.len() >= MAX_LOOKUPS
        || requests.iter().filter(|(ip, _, _)| *ip == source).count() >= MAX_SOURCE_LOOKUPS
        || requests
            .iter()
            .filter(|(_, target, _)| target == device)
            .count()
            >= 12
        || requests
            .iter()
            .filter(|(ip, target, _)| *ip == source && target == device)
            .count()
            >= MAX_SOURCE_DEVICE_LOOKUPS
    {
        return Err(StatusCode::TOO_MANY_REQUESTS);
    }
    requests.push_back((source, device.clone(), now));
    Ok(())
}

async fn transfer(
    State(service): State<Arc<Service>>,
    PathParam((id, step)): PathParam<(String, String)>,
    ConnectInfo(source): ConnectInfo<SocketAddr>,
    headers: HeaderMap,
    Json(body): Json<Value>,
) -> Response {
    let source = match client_address(&service, source, &headers) {
        Ok(source) => source,
        Err(status) => return status.into_response(),
    };
    let result = forward(&service, id, step, source, headers, body).await;
    match result {
        Ok((status, value)) => {
            (status, [(header::CACHE_CONTROL, "no-store")], Json(value)).into_response()
        }
        Err(status) => status.into_response(),
    }
}

async fn forward(
    service: &Arc<Service>,
    id: String,
    step: String,
    source: IpAddr,
    headers: HeaderMap,
    body: Value,
) -> Result<Reply, RouteError> {
    check_origin(service, &headers)?;
    if !service.registry.ready() {
        return Err(RouteError::NotReady);
    }
    if token_bytes::<32>(&id).is_none() || !body.is_object() {
        return Err(StatusCode::BAD_REQUEST.into());
    }
    let expected = match step.as_str() {
        "start" => RouteState::New,
        "authenticate" => RouteState::AwaitingProof,
        "finish" => RouteState::Ready,
        _ => return Err(StatusCode::NOT_FOUND.into()),
    };
    let (send_queue, ice, step, _transition, turn) = {
        let mut live = service
            .live
            .lock()
            .map_err(|_| StatusCode::SERVICE_UNAVAILABLE)?;
        let entry = live.routes.get_mut(&id).ok_or(StatusCode::GONE)?;
        if entry.source != source || entry.expires <= Instant::now() {
            return Err(StatusCode::GONE.into());
        }
        if entry.state != expected {
            return Err(StatusCode::CONFLICT.into());
        }
        let step = match (expected, entry.scoped) {
            (RouteState::New, true) => PairStep::StartScoped,
            (RouteState::New, false) => PairStep::Start,
            (RouteState::AwaitingProof, true) => PairStep::Authenticate,
            (RouteState::Ready, true) => PairStep::FinishScoped,
            (RouteState::Ready, false) => PairStep::Finish,
            _ => return Err(StatusCode::CONFLICT.into()),
        };
        let (device, lease, ice) = (entry.device.clone(), entry.lease, entry.host_ice.clone());
        let access = entry.access_hash.clone();
        let turn = (expected == RouteState::AwaitingProof && live.mode == AuthMode::Saas)
            .then(|| (device.to_string(), api::access_hash(&headers).or(access)));
        let queue = live
            .devices
            .get(&device)
            .filter(|device| device.lease == lease)
            .ok_or(StatusCode::NOT_FOUND)?
            .send
            .clone();
        let transition = if expected != RouteState::Ready {
            let entry = live.routes.get_mut(&id).ok_or(StatusCode::GONE)?;
            entry.state = if expected == RouteState::New {
                RouteState::Starting
            } else {
                RouteState::Authenticating
            };
            entry.expires = Instant::now() + Duration::from_secs(10);
            Some(RouteTransition {
                live: &service.live,
                id: &id,
            })
        } else {
            live.routes.remove(&id);
            None
        };
        (queue, ice, step, transition, turn)
    };
    let (result, reply) = oneshot::channel();
    let call = RoutedRequest {
        call: service.serial.fetch_add(1, Relaxed),
        flow: id.clone(),
        source,
        step,
        ice,
        body,
    };
    let response = if send_queue.try_send(Dispatch { call, result }).is_err() {
        Err(StatusCode::SERVICE_UNAVAILABLE)
    } else {
        tokio::time::timeout(
            Duration::from_secs(if expected == RouteState::Ready { 42 } else { 8 }),
            reply,
        )
        .await
        .map_err(|_| StatusCode::GATEWAY_TIMEOUT)
        .and_then(|result| result.map_err(|_| StatusCode::NOT_FOUND))
    };
    if expected != RouteState::Ready && matches!(&response, Ok((status, _)) if status.is_success())
    {
        // Never mint TURN before the host verifies scoped pairing. Recheck
        // the session and ownership at issuance, even for an earlier Bearer.
        let lifetime = if let Some((device, access)) = turn {
            let policy = service
                .registry
                .run(store::Operation::Read, move |db| {
                    db.turn_policy(&device, access.as_deref())
                })
                .await
                .map_err(|_| StatusCode::SERVICE_UNAVAILABLE)?;
            match policy.as_str() {
                "allow" => 900,
                "limited" => 120,
                _ if service.ice.relay_only => return Err(StatusCode::FORBIDDEN.into()),
                _ => 0,
            }
        } else {
            900
        };
        let mut live = service
            .live
            .lock()
            .map_err(|_| StatusCode::SERVICE_UNAVAILABLE)?;
        let entry = live.routes.get_mut(&id).ok_or(StatusCode::GONE)?;
        let authenticated_ice = if expected == RouteState::AwaitingProof {
            let client = service.ice.with_lifetime(lifetime != 0, lifetime)?;
            entry.host_ice = service.ice.with_lifetime(lifetime != 0, lifetime)?;
            Some(serde_json::to_value(client).map_err(|_| StatusCode::INTERNAL_SERVER_ERROR)?)
        } else {
            None
        };
        entry.state = if matches!(step, PairStep::StartScoped) {
            RouteState::AwaitingProof
        } else {
            RouteState::Ready
        };
        entry.expires = Instant::now() + ROUTE_LIFE;
        if let Some(ice) = authenticated_ice {
            return Ok((StatusCode::OK, ice));
        }
    }
    response.map_err(RouteError::from)
}

fn check_origin(service: &Service, headers: &HeaderMap) -> Result<(), StatusCode> {
    if headers
        .get(header::ORIGIN)
        .is_some_and(|value| value.to_str().ok() != Some(service.origin.as_str()))
    {
        return Err(StatusCode::FORBIDDEN);
    }
    Ok(())
}

struct TrustedProxy {
    network: IpAddr,
    prefix: u32,
}

impl TrustedProxy {
    fn contains(&self, address: IpAddr) -> bool {
        match (self.network, address.to_canonical()) {
            (IpAddr::V4(a), IpAddr::V4(b)) => {
                (u32::from(a) ^ u32::from(b)).leading_zeros() >= self.prefix
            }
            (IpAddr::V6(a), IpAddr::V6(b)) => {
                (u128::from(a) ^ u128::from(b)).leading_zeros() >= self.prefix
            }
            _ => false,
        }
    }
}

fn trusted_proxies(raw: &str) -> io::Result<Vec<TrustedProxy>> {
    if raw.trim().is_empty() {
        return Ok(Vec::new());
    }
    let invalid = || io::Error::other("invalid IP or CIDR in NEXDESK_TRUSTED_PROXY");
    raw.split(',')
        .map(|entry| {
            let entry = entry.trim();
            let (address, bits) = entry
                .split_once('/')
                .map_or((entry, None), |(a, b)| (a, Some(b)));
            let address = address.parse::<IpAddr>().map_err(|_| invalid())?;
            let width = if address.is_ipv4() { 32 } else { 128 };
            let mut prefix = match bits {
                Some(bits) if bits.bytes().all(|b| b.is_ascii_digit()) => {
                    bits.parse::<u32>().map_err(|_| invalid())?
                }
                Some(_) => return Err(invalid()),
                None => width,
            };
            if prefix > width {
                return Err(invalid());
            }
            let network = address.to_canonical();
            if address.is_ipv6() && network.is_ipv4() {
                prefix = prefix.checked_sub(96).ok_or_else(invalid)?;
            }
            Ok(TrustedProxy { network, prefix })
        })
        .collect()
}

fn client_address(
    service: &Service,
    source: SocketAddr,
    headers: &HeaderMap,
) -> Result<IpAddr, StatusCode> {
    let ip = source.ip().to_canonical();
    if !service.proxies.iter().any(|proxy| proxy.contains(ip)) {
        return Ok(ip);
    }
    headers
        .get("x-nexdesk-source")
        .and_then(|address| address.to_str().ok())
        .and_then(|address| address.parse::<IpAddr>().ok())
        .map(|ip| ip.to_canonical())
        .ok_or(StatusCode::BAD_REQUEST)
}

fn random<const SIZE: usize>() -> Result<String, StatusCode> {
    let mut bytes = [0; SIZE];
    SystemRandom::new()
        .fill(&mut bytes)
        .map_err(|_| StatusCode::SERVICE_UNAVAILABLE)?;
    Ok(URL_SAFE_NO_PAD.encode(bytes))
}

fn sha256(bytes: &[u8]) -> [u8; 32] {
    let mut hash = [0; 32];
    hash.copy_from_slice(digest::digest(&digest::SHA256, bytes).as_ref());
    hash
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn asset_reads_are_bounded_by_the_canonical_web_root() {
        let directory = tempfile::tempdir().unwrap();
        let web = directory.path().join("web");
        fs::create_dir(&web).await.unwrap();
        let data = vec![23; 200_000];
        fs::write(web.join("app.wasm"), &data).await.unwrap();
        fs::write(directory.path().join("outside.js"), "outside")
            .await
            .unwrap();
        let (file, length) = open_asset(&web, "app.wasm").await.unwrap();
        let stream = Body::from_stream(ReaderStream::new(file.take(length)));
        assert_eq!(
            axum::body::to_bytes(stream, data.len()).await.unwrap(),
            data
        );
        assert_eq!(
            open_asset(&web, "../outside.js").await.unwrap_err().kind(),
            io::ErrorKind::PermissionDenied,
        );
        #[cfg(unix)]
        {
            std::os::unix::fs::symlink(directory.path().join("outside.js"), web.join("alias.js"))
                .unwrap();
            assert_eq!(
                open_asset(&web, "alias.js").await.unwrap_err().kind(),
                io::ErrorKind::PermissionDenied,
            );
        }
    }

    #[test]
    fn trusted_proxy_lists_match_only_configured_sources() {
        let mut service = fixture();
        Arc::get_mut(&mut service).unwrap().proxies =
            trusted_proxies("172.30.88.2, 10.0.0.0/8,::1/128,2001:db8:1::/48,::ffff:192.0.2.0/120")
                .unwrap();
        let mut headers = HeaderMap::new();
        headers.insert("x-nexdesk-source", "::ffff:203.0.113.9".parse().unwrap());
        for source in [
            "172.30.88.2",
            "10.255.255.255",
            "::1",
            "2001:db8:1:ffff::1",
            "::ffff:192.0.2.255",
        ] {
            let source = SocketAddr::new(source.parse().unwrap(), 80);
            assert_eq!(
                client_address(&service, source, &headers),
                Ok("203.0.113.9".parse().unwrap())
            );
            assert_eq!(
                client_address(&service, source, &HeaderMap::new()),
                Err(StatusCode::BAD_REQUEST)
            );
        }
        for source in [
            "172.30.88.3",
            "11.0.0.0",
            "::2",
            "2001:db8:2::",
            "192.0.3.0",
        ] {
            let source = SocketAddr::new(source.parse().unwrap(), 80);
            assert_eq!(client_address(&service, source, &headers), Ok(source.ip()));
        }
        assert!(trusted_proxies("").unwrap().is_empty());
        for raw in [
            "127.0.0.1,",
            "10.0.0.0/33",
            "::/129",
            "::ffff:192.0.2.0/95",
            "10.0.0.0/-1",
            "localhost",
            "10.0.0.0/8/8",
        ] {
            assert!(trusted_proxies(raw).is_err(), "{raw}");
        }
    }

    #[test]
    fn turn_secret_and_credential_lifetime() {
        assert!(turn_secret(false, None).unwrap().is_none());
        assert!(turn_secret(true, None).is_err());
        assert!(turn_secret(true, Some(&"a".repeat(31))).is_err());
        let mut service = fixture();
        Arc::get_mut(&mut service).unwrap().ice.secret =
            turn_secret(true, Some(&"a".repeat(32))).unwrap();
        let now = || {
            SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .unwrap()
                .as_secs()
        };
        let start = now();
        let config = service.ice.configuration(true).unwrap();
        let expiry: u64 = config.servers[0]
            .username
            .split_once(':')
            .unwrap()
            .0
            .parse()
            .unwrap();
        assert!((start + 900..=now() + 900).contains(&expiry));
    }

    #[test]
    fn turn_requires_a_strong_key_or_explicit_open_testing() {
        for key in [
            None,
            Some(""),
            Some("short"),
            Some("                                "),
        ] {
            assert!(enrollment_key(true, key, false).is_err());
        }
        assert!(enrollment_key(true, Some(&"a".repeat(31)), true).is_err());
        assert!(
            enrollment_key(true, Some(&"a".repeat(32)), false)
                .unwrap()
                .is_some()
        );
        assert!(enrollment_key(true, None, true).unwrap().is_none());
        assert!(enrollment_key(false, None, false).unwrap().is_none());
    }

    #[test]
    fn online_limit_groups_ipv6_and_allows_replacing_a_lease() {
        let mut live = Live::default();
        let source = "2001:db8::1".parse().unwrap();
        for i in 0..MAX_SOURCE_ONLINE {
            let id = format!("{:09}", i + 1).parse().unwrap();
            assert!(live.can_connect(&id, source));
            live.devices.insert(
                id,
                Device {
                    source: rate_limit_key(source),
                    lease: 1,
                    send: mpsc::channel(1).0,
                    scoped: true,
                },
            );
        }
        let other = "123456789".parse().unwrap();
        assert!(!live.can_connect(&other, "2001:db8::2".parse().unwrap()));
        assert!(live.can_connect(&other, "2001:db8:0:1::2".parse().unwrap()));
        assert!(live.can_connect(&"000000001".parse().unwrap(), source));
    }

    fn fixture() -> Arc<Service> {
        Arc::new(Service {
            origin: "http://127.0.0.1:54000".parse().unwrap(),
            registry: Arc::new(Registry::open(Path::new(":memory:")).unwrap()),
            enrollment: None,
            proxies: vec![],
            shutdown: watch::channel(false).0,
            web: PathBuf::new(),
            ice: IcePolicy {
                stun: vec![],
                turn: vec!["turn:relay.example.test:3478".into()],
                secret: Some(hmac::Key::new(
                    hmac::HMAC_SHA1_FOR_LEGACY_USE_ONLY,
                    &[1; 32],
                )),
                relay_only: false,
            },
            live: Mutex::new(Live::default()),
            serial: AtomicU64::new(1),
            pairing_slots: Arc::new(Semaphore::new(4)),
            metrics: metrics::Metrics::default(),
        })
    }

    #[test]
    fn only_negotiated_hosts_receive_registration_details() {
        for detailed in [false, true] {
            assert!(
                registration_result(
                    Some(Enrollment::Registered("123456789".parse().unwrap())),
                    false,
                    detailed
                )
                .is_ok()
            );
            assert!(matches!(
                registration_result(Some(Enrollment::Denied), false, detailed),
                Err(Some(ToHost::Revoked))
            ));
        }
        for (outcome, supplied) in [
            (Some(Enrollment::Limited), true),
            (None, false),
            (Some(Enrollment::KeyRequired), false),
            (Some(Enrollment::KeyRequired), true),
        ] {
            assert!(matches!(
                registration_result(outcome, supplied, false),
                Err(None)
            ));
        }
        assert!(matches!(
            registration_result(Some(Enrollment::Limited), true, true),
            Err(Some(ToHost::EnrollmentLimited))
        ));
        assert!(matches!(
            registration_result(None, true, true),
            Err(Some(ToHost::EnrollmentUnavailable))
        ));
        assert!(matches!(
            registration_result(Some(Enrollment::KeyRequired), true, true),
            Err(Some(ToHost::EnrollmentInvalid))
        ));
        assert!(matches!(
            registration_result(Some(Enrollment::KeyRequired), false, true),
            Err(Some(ToHost::EnrollmentRequired))
        ));
    }

    #[tokio::test]
    async fn stale_registry_keeps_liveness_but_suspends_routes_and_presence_until_refresh() {
        let service = fixture();
        let _queue = install_fake_host(&service);
        let source: SocketAddr = "192.0.2.1:1000".parse().unwrap();
        service.registry.expire();
        assert_eq!(health().await.0["ok"], true);
        let stale = readiness(State(service.clone())).await;
        assert_eq!(stale.status(), StatusCode::SERVICE_UNAVAILABLE);
        assert_eq!(stale.headers()[header::CACHE_CONTROL], "no-store");
        let failed = forward(
            &service,
            "A".repeat(43),
            "start".into(),
            source.ip(),
            HeaderMap::new(),
            json!({}),
        )
        .await
        .unwrap_err()
        .into_response();
        assert_eq!(failed.status(), StatusCode::SERVICE_UNAVAILABLE);
        assert_eq!(failed.headers()[ROUTE_ISSUE_HEADER], REGISTRY_NOT_READY);
        let generic = RouteError::Status(StatusCode::SERVICE_UNAVAILABLE).into_response();
        assert!(!generic.headers().contains_key(ROUTE_ISSUE_HEADER));
        assert!(matches!(
            open_test_route(service.clone(), source, true).await,
            Err(StatusCode::SERVICE_UNAVAILABLE)
        ));
        assert!(matches!(
            presence(
                State(service.clone()),
                PathParam("123456789".into()),
                ConnectInfo(source),
                HeaderMap::new()
            )
            .await,
            Err(StatusCode::SERVICE_UNAVAILABLE)
        ));
        service.registry.refresh().unwrap();
        assert_eq!(
            readiness(State(service.clone())).await.status(),
            StatusCode::OK
        );
        assert!(open_test_route(service, source, true).await.is_ok());
    }

    async fn open_test_route(
        service: Arc<Service>,
        source: SocketAddr,
        scoped: bool,
    ) -> Result<SessionRoute, StatusCode> {
        let mut headers = HeaderMap::new();
        if scoped {
            headers.insert(
                PAIRING_HEADER,
                SCOPED_PAIRING_VERSION.to_string().parse().unwrap(),
            );
        }
        open_route(
            State(service),
            PathParam("123456789".into()),
            ConnectInfo(source),
            headers,
            Json(OpenRequest {
                version: PROTOCOL_VERSION,
            }),
        )
        .await
        .map(|response| response.0)
        .map_err(|error| error.into_response().status())
    }

    fn install_fake_host(service: &Service) -> mpsc::Receiver<Dispatch> {
        let (send, receive) = mpsc::channel(4);
        service.live.lock().unwrap().devices.insert(
            "123456789".parse().unwrap(),
            Device {
                source: "192.0.2.99".parse().unwrap(),
                lease: 1,
                send,
                scoped: true,
            },
        );
        receive
    }

    #[tokio::test]
    async fn ipv6_quotas_share_a_prefix_but_routes_require_the_original_address() {
        let service = fixture();
        let _host = install_fake_host(&service);
        let original: SocketAddr = "[2001:db8::1]:54000".parse().unwrap();
        let other: SocketAddr = "[2001:db8::2]:54001".parse().unwrap();
        let slots: Vec<_> = (0..MAX_SOURCE_REGISTRATIONS)
            .map(|_| RegistrationSlot::acquire(&service, original.ip()).unwrap())
            .collect();
        assert!(matches!(
            RegistrationSlot::acquire(&service, other.ip()),
            Err(StatusCode::TOO_MANY_REQUESTS)
        ));
        drop(slots);
        assert!(RegistrationSlot::acquire(&service, other.ip()).is_ok());

        let route = open_test_route(service.clone(), original, true)
            .await
            .unwrap();
        assert_eq!(
            forward(
                &service,
                route.id,
                "start".into(),
                other.ip(),
                HeaderMap::new(),
                json!({})
            )
            .await,
            Err(RouteError::Status(StatusCode::GONE))
        );
        open_test_route(service.clone(), other, true).await.unwrap();
        assert!(matches!(
            open_test_route(service.clone(), original, true).await,
            Err(StatusCode::TOO_MANY_REQUESTS)
        ));
        assert!(
            open_test_route(service, "[2001:db8:0:1::2]:54000".parse().unwrap(), true)
                .await
                .is_ok()
        );
    }

    #[tokio::test]
    async fn offline_lookups_are_charged_before_device_resolution() {
        let service = fixture();
        let source = "192.0.2.1:42000".parse().unwrap();
        for _ in 0..MAX_SOURCE_LOOKUPS {
            assert!(matches!(
                open_test_route(service.clone(), source, false).await,
                Err(StatusCode::NOT_FOUND)
            ));
        }
        assert!(matches!(
            open_test_route(service.clone(), source, false).await,
            Err(StatusCode::TOO_MANY_REQUESTS)
        ));
        assert!(service.live.lock().unwrap().opens.is_empty());
    }

    #[tokio::test]
    async fn a_cancelled_start_releases_the_route() {
        let service = fixture();
        let mut host = install_fake_host(&service);
        let source: SocketAddr = "192.0.2.1:42000".parse().unwrap();
        let route = open_test_route(service.clone(), source, true)
            .await
            .unwrap();
        let mut start = Box::pin(forward(
            &service,
            route.id.clone(),
            "start".into(),
            source.ip(),
            HeaderMap::new(),
            json!({}),
        ));
        let dispatch = tokio::select! {
            _ = &mut start => panic!("start should wait for the host"),
            dispatch = host.recv() => dispatch.unwrap(),
        };
        assert!(matches!(dispatch.call.step, PairStep::StartScoped));
        drop(start);
        assert!(!service.live.lock().unwrap().routes.contains_key(&route.id));
        assert!(dispatch.result.is_closed());
    }

    #[tokio::test]
    async fn turn_credentials_follow_host_authentication() {
        let service = fixture();
        let mut host = install_fake_host(&service);
        let source: SocketAddr = "192.0.2.1:42000".parse().unwrap();
        let route = open_test_route(service.clone(), source, true)
            .await
            .unwrap();
        assert!(route.ice.servers.is_empty());
        async fn step(
            service: &Arc<Service>,
            host: &mut mpsc::Receiver<Dispatch>,
            route: &SessionRoute,
            source: SocketAddr,
            name: &str,
            status: StatusCode,
        ) -> Reply {
            let client = forward(
                service,
                route.id.clone(),
                name.into(),
                source.ip(),
                HeaderMap::new(),
                json!({}),
            );
            let reply = async {
                let dispatch = host.recv().await.unwrap();
                assert!(dispatch.call.ice.servers.is_empty());
                assert!(dispatch.result.send((status, Value::Null)).is_ok());
            };
            let (result, ()) = tokio::join!(client, reply);
            result.unwrap()
        }
        step(&service, &mut host, &route, source, "start", StatusCode::OK).await;
        assert!(matches!(
            forward(
                &service,
                route.id.clone(),
                "finish".into(),
                source.ip(),
                HeaderMap::new(),
                json!({})
            )
            .await,
            Err(RouteError::Status(StatusCode::CONFLICT))
        ));
        let (status, body) = step(
            &service,
            &mut host,
            &route,
            source,
            "authenticate",
            StatusCode::UNAUTHORIZED,
        )
        .await;
        assert_eq!(status, StatusCode::UNAUTHORIZED);
        assert!(body.is_null());
        assert!(!service.live.lock().unwrap().routes.contains_key(&route.id));

        let route = open_test_route(service.clone(), source, true)
            .await
            .unwrap();
        step(&service, &mut host, &route, source, "start", StatusCode::OK).await;
        let (status, body) = step(
            &service,
            &mut host,
            &route,
            source,
            "authenticate",
            StatusCode::OK,
        )
        .await;
        let ice: IceConfiguration = serde_json::from_value(body).unwrap();
        assert_eq!(status, StatusCode::OK);
        assert!(!ice.servers[0].credential.is_empty());
        assert!(
            !service.live.lock().unwrap().routes[&route.id]
                .host_ice
                .servers[0]
                .credential
                .is_empty()
        );

        let legacy = open_test_route(service, source, false).await.unwrap();
        assert!(legacy.pairing.is_none());
        assert!(legacy.ice.servers.is_empty());
    }

    #[tokio::test]
    async fn presence_capacity_by_egress_target_and_trusted_proxy() {
        // One rotation per controller. Model the same 30 s window without
        // sleeping or opening external connections.
        for (controllers, proxy, shared, concentrated, expected) in [
            (3, false, true, false, 24),
            (3, true, true, false, 24),
            (3, true, false, false, 36),
            (3, false, true, true, 6),
            (3, true, false, true, 12),
            (64, true, false, false, 512),
        ] {
            let mut service = fixture();
            if proxy {
                Arc::get_mut(&mut service).unwrap().proxies = trusted_proxies("192.0.2.1").unwrap();
            }
            let mut admitted = 0;
            let start = Instant::now();
            for client in 1..=controllers {
                let mut headers = HeaderMap::new();
                let group = if shared { 1 } else { client };
                headers.insert(
                    "x-nexdesk-source",
                    format!("2001:db8:{group}::{client}").parse().unwrap(),
                );
                for index in 0..12 {
                    let id = if concentrated { 0 } else { client * 12 + index };
                    match presence(
                        State(service.clone()),
                        PathParam(format!("{}", 100_000_000 + id)),
                        ConnectInfo("192.0.2.1:54000".parse().unwrap()),
                        headers.clone(),
                    )
                    .await
                    {
                        Ok(_) => admitted += 1,
                        Err(error) => assert_eq!(error, StatusCode::TOO_MANY_REQUESTS),
                    }
                }
            }
            assert_eq!(admitted, expected);
            let mut live = service.live.lock().unwrap();
            assert_eq!(live.presence_queries.len(), expected);
            // An exhausted presence budget must never consume a route ticket.
            assert!(live.open_attempts.is_empty());
            let now = Instant::now();
            println!(
                "controllers={controllers} proxy={proxy} shared={shared} concentrated={concentrated} admitted={admitted} limited={} elapsed={:?}",
                controllers * 12 - admitted,
                now - start
            );
            let (ip, id, _) = live.presence_queries.back().unwrap().clone();
            assert!(admit_lookup(&mut live.presence_queries, ip, &id, now + WINDOW).is_ok());
            assert_eq!(live.presence_queries.len(), 1);
        }
    }

    #[tokio::test]
    async fn route_capacity_is_independent_of_presence_and_bounded_per_target() {
        let service = fixture();
        let _host = install_fake_host(&service);
        let source = "192.0.2.1:54000".parse().unwrap();
        for _ in 0..MAX_SOURCE_DEVICE_ROUTES {
            assert!(open_test_route(service.clone(), source, true).await.is_ok());
        }
        assert!(matches!(
            open_test_route(service.clone(), source, true).await,
            Err(StatusCode::TOO_MANY_REQUESTS)
        ));
        for index in 2..=9 {
            let other = format!("192.0.2.{index}:54000").parse().unwrap();
            let result = open_test_route(service.clone(), other, true).await;
            if index <= 7 {
                assert!(result.is_ok());
            } else {
                assert!(matches!(result, Err(StatusCode::TOO_MANY_REQUESTS)));
            }
        }
        let live = service.live.lock().unwrap();
        assert_eq!(live.routes.len(), MAX_DEVICE_ROUTES);
        assert!(live.presence_queries.is_empty());
    }

    #[test]
    fn a_directory_lookup_budget_reserves_capacity_for_other_sources() {
        let mut requests = VecDeque::new();
        let device = "123456789".parse().unwrap();
        let first = IpAddr::from([192, 0, 2, 1]);
        let second = IpAddr::from([192, 0, 2, 2]);
        let now = Instant::now();
        for _ in 0..MAX_SOURCE_DEVICE_LOOKUPS {
            assert_eq!(admit_lookup(&mut requests, first, &device, now), Ok(()));
        }
        assert_eq!(
            admit_lookup(&mut requests, first, &device, now),
            Err(StatusCode::TOO_MANY_REQUESTS)
        );
        assert_eq!(admit_lookup(&mut requests, second, &device, now), Ok(()));
        assert_eq!(
            admit_lookup(&mut requests, first, &device, now + WINDOW),
            Ok(())
        );
    }

    #[test]
    fn target_open_budget_is_scoped_to_the_originating_address() {
        let mut requests = VecDeque::new();
        let device = "123456789".parse().unwrap();
        let now = Instant::now();
        for index in 1..=3 {
            let source = IpAddr::from([192, 0, 2, index]);
            for _ in 0..MAX_SOURCE_DEVICE_LOOKUPS {
                assert_eq!(
                    admit_target_open(&mut requests, source, &device, now),
                    Ok(())
                );
            }
            assert_eq!(
                admit_target_open(&mut requests, source, &device, now),
                Err(StatusCode::TOO_MANY_REQUESTS)
            );
        }
    }
}
