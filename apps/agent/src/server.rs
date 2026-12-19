use std::{
    collections::{HashMap, VecDeque},
    io,
    net::{IpAddr, SocketAddr},
    sync::{Arc, Mutex, atomic::AtomicBool},
    time::{Duration, Instant},
};

use axum::{
    Extension, Json, Router,
    extract::{ConnectInfo, DefaultBodyLimit, OriginalUri, State},
    http::{HeaderMap, StatusCode, header},
    response::{Html, IntoResponse, Response},
    routing::{get, post},
};
use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD};
use nexdesk_core::{PAIRING_HEADER, SCOPED_PAIRING_VERSION, TransportPreference, rate_limit_key};
use nexdesk_directory::ServerOrigin;
use nexdesk_media::{CaptureTarget, HostMedia, HostPeer, MediaConfig};
use nexdesk_session::pairing::{
    AccessCode, AuthenticatedLogin, ConnectionSecret, CredentialKind, HTTP_BODY_LIMIT, HostPairing,
    LoginChallenge, LoginConfirmation, LoginProof, LoginRequest, PairingScope, PendingLogin,
    ProtectedAnswer,
};
use nexdesk_store::StoreError;
use ring::{
    digest,
    rand::{SecureRandom, SystemRandom},
};
use serde::{Deserialize, Serialize};
use subtle::ConstantTimeEq;
use tokio::{
    net::TcpListener,
    sync::{OwnedSemaphorePermit, Semaphore, watch},
};

use crate::{desktop_host::DesktopHost, desktop_session};

const MAX_PEERS: usize = 4;
const MAX_STARTS: usize = 8;
const MAX_GLOBAL_STARTS: usize = 32;
const MAX_CHALLENGES: usize = 16;
const START_WINDOW: Duration = Duration::from_secs(30);
const WINDOW: Duration = nexdesk_core::PAIRING_WINDOW;
const SESSION_DEADLINE: Duration = Duration::from_secs(10 * 60);

pub struct Options {
    pub listen: SocketAddr,
    pub browser: bool,
    pub media: MediaConfig,
    pub desktop: bool,
    pub volatile: bool,
    pub managed: bool,
    pub share_root: Option<std::path::PathBuf>,
    pub directory: Option<ServerOrigin>,
    pub allow_shell: bool,
}

pub(crate) struct Host {
    pub(crate) fixed_display: bool,
    pub(crate) media: HostMedia,
    pairing: Mutex<ReceiverPairing>,
    directory_pairing: Option<Mutex<ReceiverPairing>>,
    config_lock: Mutex<()>,
    pub(crate) allow_shell: AtomicBool,
    admission: Mutex<Admission>,
    slots: Arc<Semaphore>,
    pub(crate) shutdown: watch::Receiver<bool>,
    pub(crate) proxy_revision: watch::Sender<()>,
    pub(crate) advertisement: Option<nexdesk_session::discovery::Advertisement>,
    browser: Option<BrowserGrant>,
    pub(crate) desktop: Option<Arc<DesktopHost>>,
}

struct ReceiverPairing {
    temporary: Arc<HostPairing>,
    authentication: Arc<nexdesk_store::HostAuthentication>,
}

struct BrowserGrant {
    origin: String,
    token: Mutex<Option<[u8; 32]>>,
    issued: Instant,
}

#[derive(Default)]
struct Admission {
    generation: [u64; 2],
    starts: VecDeque<(IpAddr, Instant)>,
    directory_starts: VecDeque<(IpAddr, Instant)>,
    pending: HashMap<String, Challenge>,
}

struct Challenge {
    ip: IpAddr,
    route: LoginRoute,
    started: Instant,
    login: LoginProgress,
}

enum LoginProgress {
    Pending(Box<PendingLogin>),
    Authenticated(Box<AuthenticatedLogin>),
}

#[derive(Eq, PartialEq)]
pub(crate) enum LoginRoute {
    Preview,
    Desktop,
    Collaboration,
    Directory(String),
}

impl LoginRoute {
    pub(crate) fn desktop(extended: bool) -> Self {
        if extended {
            Self::Collaboration
        } else {
            Self::Desktop
        }
    }

    fn scope(&self) -> PairingScope {
        match self {
            Self::Preview => PairingScope::Preview,
            Self::Desktop => PairingScope::Desktop,
            Self::Collaboration => PairingScope::Collaboration,
            Self::Directory(_) => PairingScope::Directory,
        }
    }
}

impl Admission {
    fn clear_challenges(&mut self, directory: bool) {
        self.generation[usize::from(directory)] += 1;
        self.pending.retain(|_, challenge| {
            matches!(challenge.route, LoginRoute::Directory(_)) != directory
        });
    }

    // OPAQUE runs outside the locks. A credential change must invalidate
    // work in flight, and concurrent starts must still respect the pool cap.
    fn check_generation(&self, directory: bool, generation: u64) -> Result<(), StatusCode> {
        if self.generation[usize::from(directory)] != generation {
            return Err(StatusCode::UNAUTHORIZED);
        }
        if self
            .pending
            .values()
            .filter(|c| matches!(c.route, LoginRoute::Directory(_)) == directory)
            .count()
            >= MAX_CHALLENGES
        {
            return Err(StatusCode::TOO_MANY_REQUESTS);
        }
        Ok(())
    }

    fn start(&mut self, ip: IpAddr, now: Instant, directory: bool) -> Result<(), StatusCode> {
        let ip = rate_limit_key(ip);
        let starts = if directory {
            &mut self.directory_starts
        } else {
            &mut self.starts
        };
        starts.retain(|(_, at)| now.saturating_duration_since(*at) < START_WINDOW);
        self.pending
            .retain(|_, challenge| now.saturating_duration_since(challenge.started) < WINDOW);
        let same_ip = starts.iter().filter(|(source, _)| *source == ip).count();
        let pending = self
            .pending
            .values()
            .filter(|c| matches!(c.route, LoginRoute::Directory(_)) == directory)
            .count();
        if pending >= MAX_CHALLENGES || starts.len() >= MAX_GLOBAL_STARTS || same_ip >= MAX_STARTS {
            return Err(StatusCode::TOO_MANY_REQUESTS);
        }
        starts.push_back((ip, now));
        Ok(())
    }

    fn take(
        &mut self,
        id: &str,
        ip: IpAddr,
        route: &LoginRoute,
        now: Instant,
    ) -> Option<Challenge> {
        let challenge = self.pending.get(id)?;
        if challenge.ip != ip || &challenge.route != route {
            return None;
        }
        let challenge = self.pending.remove(id)?;
        (now.saturating_duration_since(challenge.started) < WINDOW).then_some(challenge)
    }
}

pub async fn run(options: Options) -> Result<(), Box<dyn std::error::Error>> {
    let listener = if options.managed {
        None
    } else {
        Some(TcpListener::bind(options.listen).await?)
    };
    let address = listener.as_ref().map(TcpListener::local_addr).transpose()?;
    let media = HostMedia::new(options.media)?;
    let persistent = options.desktop && !options.volatile;
    let allow_shell = options.allow_shell && crate::shell::ordinary_user();
    let uses_directory = options.managed || options.directory.is_some();
    let ((code, pairing), directory_pairing, authentication, directory_authentication) =
        tokio::task::spawn_blocking(move || -> Result<_, nexdesk_store::StoreError> {
            fn temporary() -> Result<(AccessCode, HostPairing), nexdesk_store::StoreError> {
                let code = AccessCode::generate()?;
                let pairing = HostPairing::enroll(&code)?;
                Ok((code, pairing))
            }
            let lan = if persistent {
                nexdesk_store::local_host()?
            } else {
                temporary()?
            };
            let directory = if uses_directory {
                Some(if persistent {
                    nexdesk_store::directory_host()?
                } else {
                    temporary()?
                })
            } else {
                None
            };
            let (authentication, directory_authentication) = if persistent {
                let store = nexdesk_store::Store::shared()?;
                (
                    store.host_authentication(false, &lan.1)?,
                    directory
                        .as_ref()
                        .map(|(_, pairing)| store.host_authentication(true, pairing))
                        .transpose()?,
                )
            } else {
                (
                    Default::default(),
                    directory.as_ref().map(|_| Default::default()),
                )
            };
            Ok((lan, directory, authentication, directory_authentication))
        })
        .await??;
    let (shutdown_sender, shutdown) = watch::channel(false);
    let mut invitation = None;
    let browser = if options.browser {
        let address = address.ok_or_else(|| io::Error::other("missing preview listener"))?;
        let origin = format!("http://{address}");
        let mut token = [0; 32];
        SystemRandom::new()
            .fill(&mut token)
            .map_err(|_| io::Error::other("unable to create browser invitation"))?;
        invitation = Some(format!("{origin}/#{}", URL_SAFE_NO_PAD.encode(token)));
        Some(BrowserGrant {
            origin,
            token: Mutex::new(Some(sha256(&token))),
            issued: Instant::now(),
        })
    } else {
        None
    };
    let advertisement = if options.managed {
        nexdesk_session::discovery::Advertisement::new(
            option_env!("NEXDESK_VERSION").unwrap_or(env!("CARGO_PKG_VERSION")),
        )
        .ok()
    } else {
        None
    };
    // Startup details go only to the foreground operator. Session logs below omit credentials.
    let desktop = if options.desktop {
        let share = if let Some(path) = options.share_root {
            Some(Arc::new(
                tokio::task::spawn_blocking(move || nexdesk_files::Root::open(&path)).await??,
            ))
        } else {
            None
        };
        let desktop = DesktopHost::new(options.media.capture, persistent, share);
        desktop.ready(
            address,
            (&code, &pairing, &authentication),
            directory_pairing
                .as_ref()
                .zip(directory_authentication.as_ref())
                .map(|((code, pairing), auth)| (code, pairing, auth)),
            allow_shell,
            advertisement.map(|item| item.label()),
        );
        Some(desktop)
    } else {
        let address = address.ok_or_else(|| io::Error::other("missing preview listener"))?;
        println!("LAN {address}");
        println!("Identity {}", pairing.identity());
        println!("Pairing code {}", std::str::from_utf8(code.as_bytes())?);
        if let Some(url) = invitation {
            println!("Local browser invitation (single-use) {url}");
        }
        None
    };
    drop(code);
    let host = Arc::new(Host {
        fixed_display: !options.managed
            && matches!(options.media.capture, CaptureTarget::Source { .. }),
        media,
        pairing: Mutex::new(ReceiverPairing {
            temporary: Arc::new(pairing),
            authentication: Arc::new(authentication),
        }),
        directory_pairing: directory_pairing.zip(directory_authentication).map(
            |((_, temporary), authentication)| {
                Mutex::new(ReceiverPairing {
                    temporary: Arc::new(temporary),
                    authentication: Arc::new(authentication),
                })
            },
        ),
        config_lock: Mutex::new(()),
        allow_shell: AtomicBool::new(allow_shell),
        admission: Mutex::new(Admission::default()),
        slots: Arc::new(Semaphore::new(MAX_PEERS)),
        shutdown,
        proxy_revision: watch::channel(()).0,
        advertisement,
        browser,
        desktop,
    });
    if let Some(desktop) = host.desktop.clone() {
        desktop.listen_local(host.clone(), shutdown_sender.clone(), options.managed);
    }
    if !options.managed
        && let Some(origin) = options.directory
    {
        tokio::spawn(crate::directory_host::run(
            host.clone(),
            origin,
            host.shutdown.clone(),
            None,
        ));
    }
    let shutting_down = shutdown_sender.clone();
    let signal = tokio::spawn(async move {
        if tokio::signal::ctrl_c().await.is_ok() {
            let _ = shutting_down.send(true);
        }
    });
    let result = if let Some(listener) = listener {
        let closed = host.shutdown.clone();
        serve_http(listener, host, closed).await
    } else {
        let mut ended = host.shutdown.clone();
        let _ = ended.wait_for(|closed| *closed).await;
        Ok(())
    };
    signal.abort();
    let _ = shutdown_sender.send(true);
    result?;
    Ok(())
}

pub(crate) async fn serve_http(
    listener: TcpListener,
    host: Arc<Host>,
    mut closed: watch::Receiver<bool>,
) -> io::Result<()> {
    let app = Router::new()
        .route("/", get(browser_page))
        .route("/viewer.js", get(browser_script))
        .route("/twinsill.svg", get(browser_icon))
        .route("/m1/pair/start", post(login_start_legacy))
        .route("/m1/pair/finish", post(login_finish))
        .route("/m1/browser/offer", post(browser_offer))
        .route("/m2/pair/start", post(login_start_desktop))
        .route("/m2/pair/finish", post(desktop_session::finish))
        .route("/m3/pair/start", post(login_start_desktop))
        .route("/m3/pair/finish", post(desktop_session::finish))
        .layer(DefaultBodyLimit::max(HTTP_BODY_LIMIT))
        .layer(Extension(closed.clone()))
        .with_state(host);
    axum::serve(
        listener,
        app.into_make_service_with_connect_info::<SocketAddr>(),
    )
    .with_graceful_shutdown(async move {
        let _ = closed.wait_for(|closed| *closed).await;
    })
    .await
}

async fn login_start_legacy(
    State(host): State<Arc<Host>>,
    ConnectInfo(source): ConnectInfo<SocketAddr>,
    headers: HeaderMap,
    Json(request): Json<LoginRequest>,
) -> Result<Json<LoginChallenge>, StatusCode> {
    if host.desktop.is_some() {
        return Err(StatusCode::NOT_FOUND);
    }
    login_start(host, source, headers, request, LoginRoute::Preview).await
}

async fn login_start_desktop(
    State(host): State<Arc<Host>>,
    ConnectInfo(source): ConnectInfo<SocketAddr>,
    Extension(closed): Extension<watch::Receiver<bool>>,
    OriginalUri(uri): OriginalUri,
    headers: HeaderMap,
    Json(request): Json<LoginRequest>,
) -> Result<Json<LoginChallenge>, StatusCode> {
    if *closed.borrow() || closed.has_changed().is_err() {
        return Err(StatusCode::SERVICE_UNAVAILABLE);
    }
    if host.desktop.is_none() {
        return Err(StatusCode::NOT_FOUND);
    }
    login_start(
        host,
        source,
        headers,
        request,
        LoginRoute::desktop(uri.path() == "/m3/pair/start"),
    )
    .await
}

async fn login_start(
    host: Arc<Host>,
    source: SocketAddr,
    headers: HeaderMap,
    request: LoginRequest,
    route: LoginRoute,
) -> Result<Json<LoginChallenge>, StatusCode> {
    if headers.contains_key(header::ORIGIN) {
        return Err(StatusCode::FORBIDDEN);
    }
    let scoped = headers
        .get(PAIRING_HEADER)
        .and_then(|value| value.to_str().ok())
        .and_then(|value| value.parse::<u8>().ok())
        == Some(SCOPED_PAIRING_VERSION);
    tokio::task::spawn_blocking(move || {
        host.start_challenge(source.ip().to_canonical(), route, request, scoped)
    })
    .await
    .map_err(|_| StatusCode::SERVICE_UNAVAILABLE)?
    .map(Json)
}

impl Host {
    pub(crate) fn clear_challenges(&self, directory: bool) {
        if let Ok(mut admission) = self.admission.lock() {
            admission.clear_challenges(directory);
        }
    }

    pub(crate) fn start_challenge(
        &self,
        ip: IpAddr,
        route: LoginRoute,
        request: LoginRequest,
        scoped: bool,
    ) -> Result<LoginChallenge, StatusCode> {
        let now = Instant::now();
        let mut admission = self
            .admission
            .lock()
            .map_err(|_| StatusCode::SERVICE_UNAVAILABLE)?;
        let directory = matches!(route, LoginRoute::Directory(_));
        admission.start(ip, now, directory)?;
        let generation = admission.generation[usize::from(directory)];
        drop(admission);
        let pairing = if matches!(route, LoginRoute::Directory(_)) {
            self.directory_pairing
                .as_ref()
                .ok_or(StatusCode::NOT_FOUND)?
        } else {
            &self.pairing
        };
        let scope = if scoped {
            route.scope()
        } else {
            PairingScope::Legacy
        };
        let pairing = pairing
            .lock()
            .map_err(|_| StatusCode::SERVICE_UNAVAILABLE)?;
        let temporary = pairing.temporary.clone();
        let authentication = pairing.authentication.clone();
        drop(pairing);
        let mode = authentication.mode;
        let allow_temporary = mode.allows(CredentialKind::Temporary);
        let security = authentication
            .security
            .as_ref()
            .filter(|_| scoped && mode.allows(CredentialKind::Security));
        let (login, reply) = if request.automatic() {
            temporary.start_automatic(request, scope, allow_temporary, security)
        } else {
            // Old controllers request a specific record. Apply the same host policy.
            let credential = match request.credential {
                CredentialKind::Temporary if allow_temporary => temporary.as_ref(),
                CredentialKind::Security => security.ok_or(StatusCode::UNAUTHORIZED)?,
                _ => return Err(StatusCode::UNAUTHORIZED),
            };
            credential.start_in(request, scope)
        }
        .map_err(|_| StatusCode::UNAUTHORIZED)?;
        let mut admission = self
            .admission
            .lock()
            .map_err(|_| StatusCode::SERVICE_UNAVAILABLE)?;
        admission.check_generation(directory, generation)?;
        admission.pending.insert(
            reply.id.clone(),
            Challenge {
                ip,
                route,
                started: now,
                login: LoginProgress::Pending(Box::new(login)),
            },
        );
        Ok(reply)
    }
}

async fn login_finish(
    State(host): State<Arc<Host>>,
    ConnectInfo(source): ConnectInfo<SocketAddr>,
    headers: HeaderMap,
    Json(request): Json<LoginConfirmation>,
) -> Result<Json<ProtectedAnswer>, StatusCode> {
    if host.desktop.is_some() {
        return Err(StatusCode::NOT_FOUND);
    }
    let pending = host.pending(&headers, source, &request.id)?;
    let (offer, key) = tokio::task::spawn_blocking(move || pending.accept(request))
        .await
        .map_err(|_| StatusCode::SERVICE_UNAVAILABLE)?
        .map_err(|_| StatusCode::UNAUTHORIZED)?;
    let (peer, answer, slot) = create_peer(&host, &offer).await?;
    let answer = key
        .seal(&answer)
        .map_err(|_| StatusCode::INTERNAL_SERVER_ERROR)?;
    spawn_peer(peer, slot, host.shutdown.clone());
    Ok(Json(ProtectedAnswer { answer }))
}

impl Host {
    pub(crate) async fn forced_transport(&self) -> Result<Option<TransportPreference>, StatusCode> {
        tokio::task::spawn_blocking(|| {
            let prefs = nexdesk_store::Store::shared()?.workspace_preferences()?;
            Ok::<_, nexdesk_store::StoreError>(
                (!prefs.transport_auto).then_some(prefs.transport_engine),
            )
        })
        .await
        .map_err(|_| StatusCode::SERVICE_UNAVAILABLE)?
        .map_err(|_| StatusCode::SERVICE_UNAVAILABLE)
    }

    pub(crate) fn pending(
        &self,
        headers: &HeaderMap,
        source: SocketAddr,
        id: &str,
    ) -> Result<PendingLogin, StatusCode> {
        if headers.contains_key(header::ORIGIN) {
            return Err(StatusCode::FORBIDDEN);
        }
        self.take_challenge(source.ip().to_canonical(), &LoginRoute::Preview, id)
    }

    pub(crate) fn take_challenge(
        &self,
        ip: IpAddr,
        route: &LoginRoute,
        id: &str,
    ) -> Result<PendingLogin, StatusCode> {
        let challenge = self
            .admission
            .lock()
            .map_err(|_| StatusCode::SERVICE_UNAVAILABLE)?
            .take(id, ip, route, Instant::now())
            .ok_or(StatusCode::UNAUTHORIZED)?;
        match challenge.login {
            LoginProgress::Pending(login) => Ok(*login),
            LoginProgress::Authenticated(_) => Err(StatusCode::UNAUTHORIZED),
        }
    }

    pub(crate) fn authenticate_directory(
        &self,
        ip: IpAddr,
        route: &LoginRoute,
        proof: LoginProof,
    ) -> Result<(), StatusCode> {
        let mut admission = self
            .admission
            .lock()
            .map_err(|_| StatusCode::SERVICE_UNAVAILABLE)?;
        let id = proof.id.clone();
        let challenge = admission
            .take(&id, ip, route, Instant::now())
            .ok_or(StatusCode::UNAUTHORIZED)?;
        let LoginProgress::Pending(login) = challenge.login else {
            return Err(StatusCode::UNAUTHORIZED);
        };
        let generation = admission.generation[1];
        drop(admission);
        let login = login
            .authenticate(proof)
            .map_err(|_| StatusCode::UNAUTHORIZED)?;
        if !login.scoped() {
            return Err(StatusCode::UNAUTHORIZED);
        }
        let mut admission = self
            .admission
            .lock()
            .map_err(|_| StatusCode::SERVICE_UNAVAILABLE)?;
        admission.check_generation(true, generation)?;
        admission.pending.insert(
            id,
            Challenge {
                login: LoginProgress::Authenticated(Box::new(login)),
                started: Instant::now(),
                ..challenge
            },
        );
        Ok(())
    }

    pub(crate) fn take_authenticated(
        &self,
        ip: IpAddr,
        route: &LoginRoute,
        id: &str,
    ) -> Result<AuthenticatedLogin, StatusCode> {
        let challenge = self
            .admission
            .lock()
            .map_err(|_| StatusCode::SERVICE_UNAVAILABLE)?
            .take(id, ip, route, Instant::now())
            .ok_or(StatusCode::UNAUTHORIZED)?;
        match challenge.login {
            LoginProgress::Authenticated(login) => Ok(*login),
            LoginProgress::Pending(_) => Err(StatusCode::UNAUTHORIZED),
        }
    }

    pub(crate) fn directory_key(
        &self,
        origin: &ServerOrigin,
    ) -> Option<(ring::signature::Ed25519KeyPair, String)> {
        let pairing = self.directory_pairing.as_ref()?.lock().ok()?;
        let setup = pairing.temporary.export_setup();
        let purpose = ring::hmac::Key::new(ring::hmac::HMAC_SHA256, &setup);
        let seed = ring::hmac::sign(
            &purpose,
            format!("nexdesk/directory/identity/v1\n{origin}").as_bytes(),
        );
        let key = ring::signature::Ed25519KeyPair::from_seed_unchecked(seed.as_ref()).ok()?;
        Some((key, pairing.temporary.identity().to_string()))
    }

    pub(crate) fn rotate(
        &self,
        persist: bool,
        directory: bool,
        chosen: Option<AccessCode>,
    ) -> Result<AccessCode, StoreError> {
        let code = match chosen {
            Some(code) => code,
            None => AccessCode::generate()?,
        };
        self.update_pairing(
            directory,
            |temporary| {
                let pairing = HostPairing::from_setup(&code, &temporary.export_setup())?;
                if persist {
                    if directory {
                        nexdesk_store::save_directory_host(&code, &pairing)?;
                    } else {
                        nexdesk_store::save_local_host(&code, &pairing)?;
                    }
                }
                Ok(Arc::new(pairing))
            },
            |current, temporary| current.temporary = temporary,
        )?;
        Ok(code)
    }

    pub(crate) fn configure_authentication(
        &self,
        directory: bool,
        mode: nexdesk_store::PasswordMode,
        password: Option<ConnectionSecret>,
    ) -> Result<(nexdesk_store::PasswordMode, bool), StoreError> {
        self.update_pairing(
            directory,
            |temporary| {
                nexdesk_store::Store::shared()?.save_host_authentication(
                    directory,
                    temporary,
                    mode,
                    password.as_ref(),
                )
            },
            |current, authentication| {
                let configured = authentication.security.is_some();
                current.authentication = Arc::new(authentication);
                (mode, configured)
            },
        )
    }

    fn update_pairing<T, R>(
        &self,
        directory: bool,
        prepare: impl FnOnce(&HostPairing) -> Result<T, StoreError>,
        apply: impl FnOnce(&mut ReceiverPairing, T) -> R,
    ) -> Result<R, StoreError> {
        let _config = self.config_lock.lock().map_err(|_| StoreError::Invalid)?;
        let pairing = if directory {
            self.directory_pairing.as_ref().ok_or(StoreError::Invalid)?
        } else {
            &self.pairing
        };
        let temporary = {
            let current = pairing.lock().map_err(|_| StoreError::Invalid)?;
            Arc::clone(&current.temporary)
        };
        let prepared = prepare(&temporary)?;

        // Publish credentials and retire pending and in-flight challenges atomically.
        let mut admission = self.admission.lock().map_err(|_| StoreError::Invalid)?;
        let mut current = pairing.lock().map_err(|_| StoreError::Invalid)?;
        let result = apply(&mut current, prepared);
        admission.clear_challenges(directory);
        Ok(result)
    }
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct BrowserOffer {
    sdp: String,
}

#[derive(Serialize)]
struct BrowserAnswer {
    sdp: String,
}

async fn browser_offer(
    State(host): State<Arc<Host>>,
    ConnectInfo(source): ConnectInfo<SocketAddr>,
    headers: HeaderMap,
    Json(request): Json<BrowserOffer>,
) -> Result<Json<BrowserAnswer>, StatusCode> {
    let grant = host.browser.as_ref().ok_or(StatusCode::NOT_FOUND)?;
    let origin = headers
        .get(header::ORIGIN)
        .and_then(|value| value.to_str().ok());
    if !source.ip().is_loopback() || origin != Some(grant.origin.as_str()) {
        return Err(StatusCode::FORBIDDEN);
    }
    grant.accept(&headers)?;
    if host.desktop.is_some()
        && host.forced_transport().await? == Some(TransportPreference::NativeUdp)
    {
        return Err(StatusCode::NOT_ACCEPTABLE);
    }
    let (peer, sdp, slot) = create_peer(&host, &request.sdp).await?;
    spawn_peer(peer, slot, host.shutdown.clone());
    Ok(Json(BrowserAnswer { sdp }))
}

impl BrowserGrant {
    fn accept(&self, headers: &HeaderMap) -> Result<(), StatusCode> {
        let raw = headers
            .get(header::AUTHORIZATION)
            .and_then(|value| value.to_str().ok())
            .and_then(|value| value.strip_prefix("Bearer "))
            .filter(|value| value.len() == 43)
            .ok_or(StatusCode::UNAUTHORIZED)?;
        let supplied = URL_SAFE_NO_PAD
            .decode(raw)
            .map_err(|_| StatusCode::UNAUTHORIZED)?;
        let mut grant = self
            .token
            .lock()
            .map_err(|_| StatusCode::SERVICE_UNAVAILABLE)?;
        let expected = grant.as_ref().ok_or(StatusCode::UNAUTHORIZED)?;
        if self.issued.elapsed() > SESSION_DEADLINE
            || !bool::from(sha256(&supplied).ct_eq(expected))
        {
            return Err(StatusCode::UNAUTHORIZED);
        }
        *grant = None;
        Ok(())
    }
}

fn sha256(input: &[u8]) -> [u8; 32] {
    let mut hash = [0; 32];
    hash.copy_from_slice(digest::digest(&digest::SHA256, input).as_ref());
    hash
}

async fn create_peer(
    host: &Host,
    offer: &str,
) -> Result<(HostPeer, String, OwnedSemaphorePermit), StatusCode> {
    let slot = host
        .slots
        .clone()
        .try_acquire_owned()
        .map_err(|_| StatusCode::TOO_MANY_REQUESTS)?;
    let (peer, answer) = tokio::time::timeout(Duration::from_secs(8), host.media.answer(offer))
        .await
        .map_err(|_| StatusCode::GATEWAY_TIMEOUT)?
        .map_err(|_| StatusCode::BAD_REQUEST)?;
    Ok((peer, answer, slot))
}

fn spawn_peer(peer: HostPeer, slot: OwnedSemaphorePermit, mut shutdown: watch::Receiver<bool>) {
    tokio::spawn(async move {
        let _slot = slot;
        let started = Instant::now();
        let mut tick = tokio::time::interval(Duration::from_secs(2));
        tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
        loop {
            tokio::select! {
                _ = shutdown.changed() => break,
                _ = tick.tick() => {
                    let capture = peer.status();
                    if peer.has_ended() || capture.unavailable || started.elapsed() > SESSION_DEADLINE {
                        break;
                    }
                    if let Ok(Ok(media)) = tokio::time::timeout(Duration::from_secs(1), peer.stats()).await {
                        eprintln!("{}", serde_json::json!({ "capture": capture, "media": media }));
                    }
                }
            }
        }
    });
}

async fn browser_page(State(host): State<Arc<Host>>) -> Response {
    if host.browser.is_none() {
        return StatusCode::NOT_FOUND.into_response();
    }
    (
        [
            (header::CACHE_CONTROL, "no-store"),
            (header::REFERRER_POLICY, "no-referrer"),
            (header::CONTENT_SECURITY_POLICY, "default-src 'none'; script-src 'self'; style-src 'unsafe-inline'; connect-src 'self'; media-src 'self' blob:; img-src 'self'; frame-ancestors 'none'; base-uri 'none'"),
        ],
        Html(include_str!("../web/index.html")),
    ).into_response()
}

async fn browser_script(State(host): State<Arc<Host>>) -> Response {
    if host.browser.is_none() {
        return StatusCode::NOT_FOUND.into_response();
    }
    (
        [
            (header::CONTENT_TYPE, "text/javascript; charset=utf-8"),
            (header::CACHE_CONTROL, "no-store"),
        ],
        include_str!("../web/viewer.js"),
    )
        .into_response()
}

async fn browser_icon(State(host): State<Arc<Host>>) -> Response {
    if host.browser.is_none() {
        return StatusCode::NOT_FOUND.into_response();
    }
    (
        [(header::CONTENT_TYPE, "image/svg+xml")],
        include_str!("../../web/public/twinsill.svg"),
    )
        .into_response()
}

#[cfg(test)]
mod tests {
    use super::*;
    use nexdesk_session::pairing::ClientPairing;
    use std::{net::Ipv4Addr, sync::mpsc, thread};

    fn pairing_host(temporary: Arc<HostPairing>) -> Result<Host, Box<dyn std::error::Error>> {
        Ok(Host {
            fixed_display: false,
            media: HostMedia::new(MediaConfig {
                capture: CaptureTarget::Pattern,
                codec: nexdesk_media::Codec::Vp8,
                fps: 30,
                audio_probe: false,
                #[cfg(target_os = "windows")]
                prefer_mf_h264: false,
            })?,
            pairing: Mutex::new(ReceiverPairing {
                temporary: Arc::clone(&temporary),
                authentication: Default::default(),
            }),
            directory_pairing: Some(Mutex::new(ReceiverPairing {
                temporary,
                authentication: Default::default(),
            })),
            config_lock: Mutex::new(()),
            allow_shell: AtomicBool::new(false),
            admission: Mutex::new(Admission::default()),
            slots: Arc::new(Semaphore::new(MAX_PEERS)),
            shutdown: watch::channel(false).1,
            proxy_revision: watch::channel(()).0,
            advertisement: None,
            browser: None,
            desktop: None,
        })
    }

    #[test]
    fn auto_login_respects_host_policy_per_origin_and_charges_one_start()
    -> Result<(), Box<dyn std::error::Error>> {
        use nexdesk_store::PasswordMode::{SecurityOnly, TempAndSecurity, TempOnly};
        let ip = IpAddr::V4(Ipv4Addr::LOCALHOST);
        let temporary = Arc::new(HostPairing::enroll(&AccessCode::parse(b"Z5Ta9p")?)?);
        let identity = temporary.identity();
        let mut host = pairing_host(temporary.clone())?;
        let security = ConnectionSecret::parse(b"B9c2sA", CredentialKind::Security)?;
        Arc::get_mut(&mut host.pairing.get_mut().unwrap().authentication)
            .unwrap()
            .security = Some(temporary.enroll_security(&security)?);
        for (mode, password, expected) in [
            (TempOnly, b"Z5Ta9p", Some(CredentialKind::Temporary)),
            (TempOnly, b"B9c2sA", None),
            (SecurityOnly, b"Z5Ta9p", None),
            (SecurityOnly, b"B9c2sA", Some(CredentialKind::Security)),
            (TempAndSecurity, b"B9c2sA", Some(CredentialKind::Security)),
            (TempAndSecurity, b"Z5Ta9p", Some(CredentialKind::Temporary)),
            (TempAndSecurity, b"BAD001", None),
        ] {
            Arc::get_mut(&mut host.pairing.get_mut().unwrap().authentication)
                .unwrap()
                .mode = mode;
            // Isolate the accounting assertion from time spent in debug-mode PAKEs.
            host.admission.get_mut().unwrap().starts.clear();
            let code = ConnectionSecret::entered(password)?;
            let (client, request) =
                ClientPairing::start_automatic(code.clone(), PairingScope::Collaboration)?;
            let challenge = host
                .start_challenge(ip, LoginRoute::Collaboration, request, true)
                .unwrap();
            let admission = host.admission.get_mut().unwrap();
            assert_eq!(admission.starts.len(), 1);
            assert_eq!(admission.pending.len(), 1);
            let id = challenge.id.clone();
            let pending = host
                .take_challenge(ip, &LoginRoute::Collaboration, &id)
                .unwrap();
            assert!(
                host.take_challenge(ip, &LoginRoute::Collaboration, &id)
                    .is_err()
            );
            let result = client.authenticate(challenge, Some(identity));
            if let Some(kind) = expected {
                let confirmed = result?;
                assert_eq!(confirmed.credential, kind);
                let saved = code.matched(kind)?.keyring_bytes();
                assert_eq!(saved.first() == Some(&0), kind == CredentialKind::Security);
                let (proof, _) = confirmed.seal("offer")?;
                assert_eq!(pending.accept(proof)?.0, "offer");
            } else {
                assert!(matches!(
                    result,
                    Err(nexdesk_session::pairing::PairingError::Rejected)
                ));
            }
        }
        // The directory has its own policy. A valid LAN security password must fail.
        let (client, request) = ClientPairing::start_automatic(security, PairingScope::Directory)?;
        let reply = host
            .start_challenge(ip, LoginRoute::Directory("flow".into()), request, true)
            .unwrap();
        assert!(client.authenticate(reply, Some(identity)).is_err());
        let (_, request) = ClientPairing::start_automatic(
            ConnectionSecret::entered(b"Z5Ta9p")?,
            PairingScope::Desktop,
        )?;
        host.admission.get_mut().unwrap().starts =
            std::iter::repeat_n((ip, Instant::now()), MAX_STARTS).collect();
        assert!(matches!(
            host.start_challenge(ip, LoginRoute::Desktop, request, true),
            Err(StatusCode::TOO_MANY_REQUESTS)
        ));
        Ok(())
    }

    #[test]
    fn preparing_credentials_keeps_login_available_until_commit()
    -> Result<(), Box<dyn std::error::Error>> {
        const OLD_CODE: &[u8] = b"Z5Ta9p";
        const NEW_CODE: &[u8] = b"B9c2sA";
        let temporary = Arc::new(HostPairing::enroll(&AccessCode::parse(OLD_CODE)?)?);
        let identity = temporary.identity();
        let host = pairing_host(temporary)?;
        let ip = IpAddr::V4(Ipv4Addr::LOCALHOST);
        let timeout = Duration::from_secs(10);
        thread::scope(|scope| {
            let (preparing, ready) = mpsc::channel();
            let (commit, resume) = mpsc::channel();
            let owner = &host;
            let writer = scope.spawn(move || {
                owner.update_pairing(
                    false,
                    |temporary| {
                        preparing.send(()).map_err(|_| StoreError::Invalid)?;
                        resume
                            .recv_timeout(timeout)
                            .map_err(|_| StoreError::Invalid)?;
                        let code = AccessCode::parse(NEW_CODE)?;
                        Ok(Arc::new(HostPairing::from_setup(
                            &code,
                            &temporary.export_setup(),
                        )?))
                    },
                    |current, temporary| current.temporary = temporary,
                )
            });

            ready.recv_timeout(timeout)?;
            assert!(host.config_lock.try_lock().is_err());
            assert!(host.admission.try_lock().is_ok());
            assert!(host.pairing.try_lock().is_ok());
            let (client, request) = ClientPairing::start(AccessCode::parse(OLD_CODE)?)?;
            let challenge = host
                .start_challenge(ip, LoginRoute::Preview, request, false)
                .expect("login can start while preparing credentials");
            let stale_id = challenge.id.clone();
            client.confirm(challenge, Some(identity), "offer")?;
            let (_, request) =
                ClientPairing::start_in(AccessCode::parse(OLD_CODE)?, PairingScope::Directory)?;
            let directory_login = host
                .start_challenge(ip, LoginRoute::Directory("route".into()), request, true)
                .expect("directory login is still available");

            commit.send(())?;
            writer.join().expect("credential update thread")?;
            assert!(matches!(
                host.take_challenge(ip, &LoginRoute::Preview, &stale_id),
                Err(StatusCode::UNAUTHORIZED)
            ));
            assert!(
                host.take_challenge(
                    ip,
                    &LoginRoute::Directory("route".into()),
                    &directory_login.id
                )
                .is_ok()
            );

            let (client, request) = ClientPairing::start(AccessCode::parse(NEW_CODE)?)?;
            let challenge = host
                .start_challenge(ip, LoginRoute::Preview, request, false)
                .expect("login can use the new credential");
            let pending = host
                .take_challenge(ip, &LoginRoute::Preview, &challenge.id)
                .expect("new challenge belongs to the current credentials");
            let (proof, _, _) = client.confirm(challenge, Some(identity), "offer")?;
            assert_eq!(pending.accept(proof)?.0, "offer");
            Ok(())
        })
    }

    #[test]
    fn rotation_invalidates_only_in_flight_logins_for_that_route() {
        let mut admission = Admission::default();
        admission.clear_challenges(true);
        assert_eq!(
            admission.check_generation(true, 0),
            Err(StatusCode::UNAUTHORIZED)
        );
        assert!(admission.check_generation(false, 0).is_ok());
        assert!(admission.check_generation(true, 1).is_ok());
    }

    #[test]
    fn source_budget_refills_after_its_window() {
        let mut gate = Admission::default();
        let address = IpAddr::V4(Ipv4Addr::LOCALHOST);
        let start = Instant::now();
        for _ in 0..MAX_STARTS {
            assert_eq!(gate.start(address, start, false), Ok(()));
        }
        assert_eq!(
            gate.start(address, start, false),
            Err(StatusCode::TOO_MANY_REQUESTS)
        );
        assert_eq!(gate.start(address, start + START_WINDOW, false), Ok(()));
    }

    #[test]
    fn directory_challenges_cannot_exhaust_lan_and_ipv6_rotations_share_a_budget()
    -> Result<(), Box<dyn std::error::Error>> {
        let host = HostPairing::enroll(&AccessCode::parse(b"Z5Ta9p")?)?;
        let mut gate = Admission::default();
        let now = Instant::now();
        let ip = "2001:db8::1".parse()?;
        for i in 0..MAX_CHALLENGES {
            let (_, request) = ClientPairing::start(AccessCode::parse(b"Z5Ta9p")?)?;
            let (login, _) = host.start(request)?;
            gate.pending.insert(
                i.to_string(),
                Challenge {
                    ip,
                    route: LoginRoute::Directory(i.to_string()),
                    started: now,
                    login: LoginProgress::Pending(Box::new(login)),
                },
            );
        }
        assert_eq!(
            gate.start(ip, now, true),
            Err(StatusCode::TOO_MANY_REQUESTS)
        );
        for _ in 0..MAX_STARTS {
            assert_eq!(gate.start(ip, now, false), Ok(()));
        }
        assert_eq!(
            gate.start("2001:db8::ff".parse()?, now, false),
            Err(StatusCode::TOO_MANY_REQUESTS)
        );
        gate.clear_challenges(true);
        assert_eq!(gate.start(ip, now, true), Ok(()));
        Ok(())
    }

    #[test]
    fn challenge_is_source_bound_single_use_and_expires() -> Result<(), Box<dyn std::error::Error>>
    {
        let host = HostPairing::enroll(&AccessCode::parse(b"Z5Ta9p")?)?;
        let mut gate = Admission::default();
        let start = Instant::now();
        let address = IpAddr::V4(Ipv4Addr::LOCALHOST);
        let (_, request) = ClientPairing::start(AccessCode::parse(b"Z5Ta9p")?)?;
        let (login, challenge) = host.start(request)?;
        gate.pending.insert(
            challenge.id.clone(),
            Challenge {
                ip: address,
                route: LoginRoute::Collaboration,
                started: start,
                login: LoginProgress::Pending(Box::new(login)),
            },
        );
        let another_source = IpAddr::V4(Ipv4Addr::new(127, 0, 0, 2));
        assert!(
            gate.take(
                &challenge.id,
                another_source,
                &LoginRoute::Collaboration,
                start
            )
            .is_none()
        );
        assert!(
            gate.take(&challenge.id, address, &LoginRoute::Desktop, start)
                .is_none()
        );
        assert!(
            gate.take(
                &challenge.id,
                address,
                &LoginRoute::Collaboration,
                start + Duration::from_secs(89)
            )
            .is_some()
        );
        assert!(
            gate.take(&challenge.id, address, &LoginRoute::Collaboration, start)
                .is_none()
        );

        let (_, request) = ClientPairing::start(AccessCode::parse(b"Z5Ta9p")?)?;
        let (login, challenge) = host.start(request)?;
        gate.pending.insert(
            challenge.id.clone(),
            Challenge {
                ip: address,
                route: LoginRoute::Collaboration,
                started: start,
                login: LoginProgress::Pending(Box::new(login)),
            },
        );
        assert!(
            gate.take(
                &challenge.id,
                address,
                &LoginRoute::Collaboration,
                start + WINDOW
            )
            .is_none()
        );
        Ok(())
    }
}
