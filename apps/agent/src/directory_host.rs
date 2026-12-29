use std::{
    io,
    sync::{Arc, Mutex},
    time::Duration,
};
use zeroize::{Zeroize, Zeroizing};

use axum::http::StatusCode;
use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD};
use futures_util::{SinkExt, StreamExt};
use nexdesk_core::{PAIRING_HEADER, SCOPED_PAIRING_VERSION};
use nexdesk_directory::{
    ENROLLMENT_HEADER, ENROLLMENT_VERSION, FromHost, PROTOCOL_VERSION, PairStep, Registration,
    RemoteIdentity, RoutedRequest, SOCKET_LIMIT, ServerOrigin, ToHost, registration_message,
    token_bytes,
};
use nexdesk_session::pairing::{LoginConfirmation, LoginRequest};
use nexdesk_store::Store;
use ring::signature::KeyPair;
use serde_json::{Value, json};
use tokio::{
    sync::{oneshot, watch},
    task::JoinSet,
    time::{Instant, sleep, timeout},
};
use tokio_tungstenite::{
    MaybeTlsStream, WebSocketStream, client_async_tls_with_config, connect_async_with_config,
    tungstenite::{Message, client::IntoClientRequest, protocol::WebSocketConfig},
};

use crate::{
    desktop_host::report,
    desktop_session::{DirectorySession, OfferRequest, finish_session},
    server::{Host, LoginRoute},
};

type Socket = WebSocketStream<MaybeTlsStream<tokio::net::TcpStream>>;
type Result<T> = std::result::Result<T, Box<dyn std::error::Error + Send + Sync>>;

// The directory sends a heartbeat every 10 seconds. A silent TCP connection
// must not keep the receiver registered locally after that traffic stops.
const LINK_IDLE_TIMEOUT: Duration = Duration::from_secs(45);
const SOCKET_WRITE_TIMEOUT: Duration = Duration::from_secs(5);

// Only a pending registration challenge can consume a key. Replacing the
// directory receiver also drops its challenge, including on an origin change.
#[derive(Default)]
pub(crate) struct Enrollment(Mutex<Option<oneshot::Sender<Zeroizing<String>>>>);

impl Enrollment {
    pub(crate) fn prompt(&self) -> oneshot::Receiver<Zeroizing<String>> {
        let (tx, rx) = oneshot::channel();
        *self.0.lock().unwrap_or_else(|e| e.into_inner()) = Some(tx);
        rx
    }

    pub(crate) fn submit(&self, key: Zeroizing<String>) -> bool {
        !key.is_empty()
            && key.len() <= 4096
            && self
                .0
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .take()
                .is_some_and(|tx| tx.send(key).is_ok())
    }
}

struct ReceiverRegistration {
    origin: ServerOrigin,
    managed: Option<(u64, Arc<Enrollment>)>,
    key: Option<Zeroizing<String>>,
    // A drop before the reply is ambiguous. Probe with the device identity
    // alone; never resend the key or prompt again until the registry asks.
    submitted: bool,
}

impl ReceiverRegistration {
    fn new(
        origin: ServerOrigin,
        managed: Option<(u64, Arc<Enrollment>)>,
        environment_key: impl FnOnce() -> Option<String>,
    ) -> Self {
        // Only the standalone host has a fixed --directory. Managed receivers
        // must obtain keys through a challenge scoped to their origin and generation.
        let key = if managed.is_some() {
            None
        } else {
            environment_key()
                .filter(|value| !value.is_empty())
                .map(Zeroizing::new)
        };
        Self {
            origin,
            managed,
            key,
            submitted: false,
        }
    }

    fn status(&self, value: &str, device: Option<&str>) {
        self.report(value, device, false);
    }

    fn report(&self, value: &str, device: Option<&str>, stopped: bool) {
        report(json!({
            "stopped":stopped,
            "event":"directory",
            "status":value,
            "origin":self.origin.as_str(),
            "generation":self.managed.as_ref().map(|(id, _)| *id),
            "device":device,
        }));
    }

    fn message(&mut self, identity: String, public: String, signature: String) -> FromHost {
        self.submitted |= self.key.is_some();
        FromHost::Register(Registration {
            version: PROTOCOL_VERSION,
            identity,
            key: public,
            signature,
            enrollment: self.key.take().map(|mut key| std::mem::take(&mut *key)),
        })
    }
}

pub(crate) async fn run(
    host: Arc<Host>,
    origin: ServerOrigin,
    mut shutdown: watch::Receiver<bool>,
    managed: Option<(u64, Arc<Enrollment>)>,
) {
    let mut registration = ReceiverRegistration::new(origin, managed, || {
        std::env::var("NEXDESK_ENROLLMENT_KEY").ok()
    });
    if registration.managed.is_some() {
        registration.status("connecting", None);
    }
    let mut delay = Duration::from_secs(1);
    let mut proxy_revision = host.proxy_revision.subscribe();
    while !*shutdown.borrow() {
        let outcome = tokio::select! {
            biased;
            _ = shutdown.wait_for(|value| *value) => return,
            _ = proxy_revision.changed() => {
                host.clear_challenges(true);
                registration.status("connecting", None);
                delay = Duration::from_secs(1);
                continue;
            },
            result = async {
                crate::desktop_host::events::ready().await;
                let proxy=tokio::task::spawn_blocking(|| Store::shared()?.directory_proxy()).await??;
                connect(&host, &mut registration,proxy).await
            } => result,
        };
        let status = match outcome {
            Ok(LinkExit::Enroll(reason)) => {
                host.clear_challenges(true);
                let Some((_, prompt)) = &registration.managed else {
                    registration.report(reason, None, true);
                    return;
                };
                let response = prompt.prompt();
                registration.status(reason, None);
                registration.key = tokio::select! {
                    _ = shutdown.wait_for(|value| *value) => return,
                    result = response => result.ok(),
                };
                registration.status("connecting", None);
                delay = Duration::from_secs(1);
                continue;
            }
            Ok(reason @ (LinkExit::Revoked | LinkExit::Incompatible)) => {
                host.clear_challenges(true);
                if let Some(desktop) = &host.desktop {
                    desktop.revoke_mode(true);
                }
                let status = if matches!(reason, LinkExit::Revoked) {
                    "revoked"
                } else {
                    "incompatible"
                };
                registration.report(status, None, true);
                return;
            }
            Ok(LinkExit::Limited) => {
                delay = delay.max(Duration::from_secs(30));
                "enrollment_limited"
            }
            Ok(LinkExit::Unavailable) => "directory_unavailable",
            Ok(LinkExit::Disconnected) => {
                delay = Duration::from_secs(1);
                "offline"
            }
            Err(_) if registration.submitted => "enrollment_interrupted",
            Err(_) => "offline",
        };
        registration.status(status, None);
        tokio::select! {
            _ = shutdown.wait_for(|value| *value) => return,
            _ = proxy_revision.changed() => {
                registration.status("connecting", None);
                delay = Duration::from_secs(1);
                continue;
            },
            _ = sleep(delay) => {}
        }
        delay = (delay * 2).min(Duration::from_secs(30));
    }
}

#[derive(Debug, PartialEq)]
enum LinkExit {
    Limited,
    Unavailable,
    Incompatible,
    Enroll(&'static str),
    Disconnected,
    Revoked,
}

#[derive(Debug, PartialEq)]
enum RegistrationReply {
    Online(nexdesk_core::DeviceId),
    Exit(LinkExit),
}

fn registration_reply(
    response: ToHost,
    detailed: bool,
    submitted: bool,
) -> Result<RegistrationReply> {
    let reason = match response {
        ToHost::Registered { device } => return Ok(RegistrationReply::Online(device.parse()?)),
        ToHost::EnrollmentRequired if submitted => LinkExit::Enroll("enrollment_retry"),
        ToHost::EnrollmentRequired => LinkExit::Enroll("enrollment_required"),
        ToHost::EnrollmentInvalid => LinkExit::Enroll("enrollment_invalid"),
        ToHost::EnrollmentLimited => LinkExit::Limited,
        ToHost::EnrollmentUnavailable => LinkExit::Unavailable,
        // Legacy v1 servers also use Revoked for missing keys and full
        // registries. Refuse access in both cases, without claiming a cause.
        ToHost::Revoked if !detailed => LinkExit::Incompatible,
        ToHost::Revoked => LinkExit::Revoked,
        _ => return Err(io::Error::other("invalid directory registration").into()),
    };
    Ok(RegistrationReply::Exit(reason))
}

fn os_version() -> String {
    #[cfg(target_os = "linux")]
    {
        let release = std::fs::read_to_string("/etc/os-release").unwrap_or_default();
        release
            .lines()
            .find_map(|line| line.strip_prefix("PRETTY_NAME="))
            .unwrap_or_default()
            .trim_matches('"')
            .to_owned()
    }
    #[cfg(not(target_os = "linux"))]
    {
        use std::process::Command;
        #[cfg(windows)]
        let output = {
            use std::os::windows::process::CommandExt;
            let root = std::env::var_os("SystemRoot").unwrap_or_else(|| r"C:\Windows".into());
            Command::new(std::path::PathBuf::from(root).join(r"System32\cmd.exe"))
                .creation_flags(0x08000000)
                .args(["/d", "/c", "ver"])
                .output()
        };
        #[cfg(target_os = "macos")]
        let output = Command::new("/usr/bin/sw_vers")
            .arg("-productVersion")
            .output();
        output
            .ok()
            .filter(|r| r.status.success())
            .map(|r| String::from_utf8_lossy(&r.stdout).trim().to_owned())
            .unwrap_or_default()
    }
}

fn host_metadata(hostname: &str, version: &str) -> Option<String> {
    let clean = |s: &str| {
        s.chars()
            .filter(|c| !c.is_control())
            .take(96)
            .collect::<String>()
    };
    let bytes = serde_json::to_vec(&json!({
        "hostname": clean(hostname),
        "os_family": nexdesk_platform::system_name(),
        "os_version": clean(version),
        "app_version": env!("CARGO_PKG_VERSION"),
    }))
    .ok()?;
    (bytes.len() <= 1024).then(|| URL_SAFE_NO_PAD.encode(bytes))
}

async fn connect(
    host: &Arc<Host>,
    registration: &mut ReceiverRegistration,
    proxy: Option<nexdesk_directory::DirectoryProxy>,
) -> Result<LinkExit> {
    let origin = &registration.origin;
    let config = WebSocketConfig::default()
        .max_message_size(Some(SOCKET_LIMIT))
        .max_frame_size(Some(SOCKET_LIMIT));
    let mut request = origin.websocket().into_client_request()?;
    static META: std::sync::OnceLock<Option<String>> = std::sync::OnceLock::new();
    if let Some(meta) = META.get_or_init(|| {
        host_metadata(
            nexdesk_platform::host_name().unwrap_or_default(),
            &os_version(),
        )
    }) {
        request
            .headers_mut()
            .insert("x-nexdesk-host-meta", meta.parse()?);
    }
    request
        .headers_mut()
        .insert(PAIRING_HEADER, SCOPED_PAIRING_VERSION.to_string().parse()?);
    request
        .headers_mut()
        .insert(ENROLLMENT_HEADER, ENROLLMENT_VERSION.parse()?);
    let upgrade = timeout(Duration::from_secs(10), async {
        if let Some(proxy) = proxy {
            let stream = proxy.tunnel(origin).await?;
            stream.set_nodelay(true)?;
            Ok::<_, Box<dyn std::error::Error + Send + Sync>>(
                client_async_tls_with_config(request, stream, Some(config), None).await?,
            )
        } else {
            Ok(connect_async_with_config(request, Some(config), true).await?)
        }
    })
    .await?;
    let (mut socket, response) = match upgrade {
        Ok(connection) => connection,
        Err(error) => {
            if let Some(tokio_tungstenite::tungstenite::Error::Http(response)) =
                error.downcast_ref::<tokio_tungstenite::tungstenite::Error>()
            {
                match response.status() {
                    StatusCode::TOO_MANY_REQUESTS => return Ok(LinkExit::Limited),
                    StatusCode::SERVICE_UNAVAILABLE => return Ok(LinkExit::Unavailable),
                    StatusCode::UPGRADE_REQUIRED => return Ok(LinkExit::Incompatible),
                    _ => {}
                }
            }
            return Err(error);
        }
    };
    let detailed = response
        .headers()
        .get(ENROLLMENT_HEADER)
        .is_some_and(|value| value == ENROLLMENT_VERSION);
    let ToHost::Challenge { nonce } = read_registration(&mut socket).await? else {
        return Err(io::Error::other("invalid directory challenge").into());
    };
    if token_bytes::<32>(&nonce).is_none() {
        return Err(io::Error::other("invalid directory challenge").into());
    }
    let (key, identity) = host
        .directory_key(origin)
        .ok_or_else(|| io::Error::other("device identity unavailable"))?;
    let public = URL_SAFE_NO_PAD.encode(key.public_key().as_ref());
    let signature = key.sign(&registration_message(origin, &nonce, &public, &identity));
    write(
        &mut socket,
        registration.message(identity, public, URL_SAFE_NO_PAD.encode(signature.as_ref())),
    )
    .await?;
    let device = match registration_reply(
        read_registration(&mut socket).await?,
        detailed,
        registration.submitted,
    )? {
        RegistrationReply::Online(device) => device,
        RegistrationReply::Exit(reason) => return Ok(reason),
    };
    registration.submitted = false;
    let identity = RemoteIdentity::new(&registration.origin, &device);
    registration.status("online", Some(&identity.device));
    serve(socket, host, identity).await
}

async fn read_registration(socket: &mut Socket) -> Result<ToHost> {
    let next = timeout(Duration::from_secs(10), socket.next()).await?;
    let Some(Ok(Message::Text(text))) = next else {
        return Err(io::Error::other("directory closed the registration connection").into());
    };
    Ok(serde_json::from_str(&text)?)
}

async fn write(socket: &mut Socket, mut message: FromHost) -> Result<()> {
    let json = serde_json::to_string(&message);
    if let FromHost::Register(proof) = &mut message {
        proof.enrollment.zeroize();
    }
    let json = json?;
    if json.len() > SOCKET_LIMIT {
        return Err(io::Error::other("directory message exceeds limit").into());
    }
    timeout(
        SOCKET_WRITE_TIMEOUT,
        socket.send(Message::Text(json.into())),
    )
    .await??;
    Ok(())
}

async fn serve(mut socket: Socket, host: &Arc<Host>, identity: RemoteIdentity) -> Result<LinkExit> {
    let (close, protection) = watch::channel(false);
    let mut calls = JoinSet::new();
    let idle = sleep(LINK_IDLE_TIMEOUT);
    tokio::pin!(idle);
    let result = loop {
        tokio::select! {
            _ = &mut idle => break LinkExit::Disconnected,
            request = socket.next() => {
                let Some(Ok(message)) = request else { break LinkExit::Disconnected };
                idle.as_mut().reset(Instant::now() + LINK_IDLE_TIMEOUT);
                match message {
                    Message::Text(text) => match serde_json::from_str::<ToHost>(&text)? {
                        ToHost::Revoked => break LinkExit::Revoked,
                        ToHost::Request(request) if calls.len() < 8 => {
                            calls.spawn(handle(host.clone(), identity.clone(), protection.clone(), request));
                        }
                        ToHost::Request(request) => {
                            // The route is already open. This is the same host-side
                            // capacity limit as an exhausted pairing slot.
                            write(&mut socket, reply(request.call, StatusCode::TOO_MANY_REQUESTS, Value::Null)).await?;
                        }
                        _ => break LinkExit::Disconnected,
                    },
                    Message::Ping(_) => {
                        // Tungstenite has queued the matching pong while reading the ping.
                        timeout(SOCKET_WRITE_TIMEOUT, socket.flush()).await??;
                    }
                    Message::Pong(_) => {}
                    _ => break LinkExit::Disconnected,
                }
            }
            completed = calls.join_next(), if !calls.is_empty() => {
                if let Some(Ok(response)) = completed { write(&mut socket, response).await?; }
            }
        }
    };
    let _ = close.send(true);
    Ok(result)
}

async fn handle(
    host: Arc<Host>,
    identity: RemoteIdentity,
    closed: watch::Receiver<bool>,
    request: RoutedRequest,
) -> FromHost {
    let call = request.call;
    let result = if token_bytes::<32>(&request.flow).is_none()
        || !identity
            .origin
            .parse::<ServerOrigin>()
            .is_ok_and(|origin| request.ice.valid_for(&origin))
    {
        Err(StatusCode::BAD_REQUEST)
    } else {
        handle_pair(host, identity, closed, request).await
    };
    match result {
        Ok(value) => reply(call, StatusCode::OK, value),
        Err(status) => reply(call, status, Value::Null),
    }
}

async fn handle_pair(
    host: Arc<Host>,
    identity: RemoteIdentity,
    closed: watch::Receiver<bool>,
    request: RoutedRequest,
) -> std::result::Result<Value, StatusCode> {
    let value = match request.step {
        PairStep::Start | PairStep::StartScoped => {
            let message: LoginRequest =
                serde_json::from_value(request.body).map_err(|_| StatusCode::BAD_REQUEST)?;
            let challenge = tokio::task::spawn_blocking(move || {
                host.start_challenge(
                    request.source,
                    LoginRoute::Directory(request.flow),
                    message,
                    matches!(request.step, PairStep::StartScoped),
                )
            })
            .await
            .map_err(|_| StatusCode::SERVICE_UNAVAILABLE)??;
            serde_json::to_value(challenge)
        }
        PairStep::Authenticate => {
            let proof =
                serde_json::from_value(request.body).map_err(|_| StatusCode::BAD_REQUEST)?;
            tokio::task::spawn_blocking(move || {
                host.authenticate_directory(
                    request.source,
                    &LoginRoute::Directory(request.flow),
                    proof,
                )
            })
            .await
            .map_err(|_| StatusCode::SERVICE_UNAVAILABLE)??;
            Ok(Value::Null)
        }
        PairStep::Finish | PairStep::FinishScoped => {
            let message = if matches!(request.step, PairStep::FinishScoped) {
                OfferRequest::Authenticated(
                    serde_json::from_value(request.body).map_err(|_| StatusCode::BAD_REQUEST)?,
                )
            } else {
                OfferRequest::Pair(
                    serde_json::from_value::<LoginConfirmation>(request.body)
                        .map_err(|_| StatusCode::BAD_REQUEST)?,
                )
            };
            let directory = DirectorySession {
                remote: identity,
                flow: request.flow,
                ice: request.ice,
            };
            let answer =
                finish_session(host, request.source, message, true, Some(directory), closed)
                    .await?;
            serde_json::to_value(answer)
        }
    };
    value.map_err(|_| StatusCode::INTERNAL_SERVER_ERROR)
}

fn reply(call: u64, status: StatusCode, body: Value) -> FromHost {
    FromHost::Reply {
        call,
        status: status.as_u16(),
        body,
    }
}

#[test]
fn host_metadata_is_bounded_and_printable() {
    let encoded = host_metadata(&"a\n\r\0树".repeat(300), &"版\t本".repeat(200)).unwrap();
    let bytes = URL_SAFE_NO_PAD.decode(encoded).unwrap();
    assert!(bytes.len() <= 1024);
    let fields: Value = serde_json::from_slice(&bytes).unwrap();
    for field in fields.as_object().unwrap().values() {
        assert!(!field.as_str().unwrap().chars().any(char::is_control));
    }
}

#[cfg(test)]
pub(crate) async fn test_receiver(host: Arc<Host>, origin: ServerOrigin) {
    let mut registration = ReceiverRegistration::new(origin, None, || None);
    connect(&host, &mut registration, None).await.unwrap();
}

#[cfg(test)]
mod enrollment_tests {
    use super::*;

    fn submitted(registration: &mut ReceiverRegistration) -> Option<String> {
        let message = registration.message("device".into(), "public".into(), "proof".into());
        let FromHost::Register(proof) = message else {
            panic!("expected a registration")
        };
        proof.enrollment
    }

    #[test]
    fn managed_rebuilds_and_reconnects_never_use_the_environment() {
        for (generation, origin) in [
            (1, "https://a.test"),
            (2, "https://a.test"),
            (3, "https://b.test"),
        ] {
            let prompt = Arc::new(Enrollment::default());
            let mut read = false;
            let mut registration = ReceiverRegistration::new(
                origin.parse().unwrap(),
                Some((generation, prompt.clone())),
                || {
                    read = true;
                    Some("environment-marker".into())
                },
            );
            assert!(submitted(&mut registration).is_none());
            assert!(!read);
            let mut response = prompt.prompt();
            assert!(prompt.submit(Zeroizing::new("prompt-marker".into())));
            registration.key = response.try_recv().ok();
            assert_eq!(
                submitted(&mut registration).as_deref(),
                Some("prompt-marker")
            );
            // A proxy change or a reconnect after registration reuses this receiver.
            assert!(submitted(&mut registration).is_none());
        }
    }

    #[test]
    fn mixed_directory_versions_refuse_ambiguous_denials_without_false_revocation() {
        for detailed in [false, true] {
            let reply = |message| registration_reply(message, detailed, false).unwrap();
            assert!(matches!(
                reply(ToHost::Registered {
                    device: "123456789".into()
                }),
                RegistrationReply::Online(_)
            ));
            assert_eq!(
                reply(ToHost::Revoked),
                RegistrationReply::Exit(if detailed {
                    LinkExit::Revoked
                } else {
                    LinkExit::Incompatible
                })
            );
            assert_eq!(
                reply(ToHost::EnrollmentRequired),
                RegistrationReply::Exit(LinkExit::Enroll("enrollment_required"))
            );
            assert_eq!(
                reply(ToHost::EnrollmentInvalid),
                RegistrationReply::Exit(LinkExit::Enroll("enrollment_invalid"))
            );
        }
    }

    #[test]
    fn interrupted_enrollment_never_replays_the_key_and_reprobes_only_the_identity() {
        let mut registration =
            ReceiverRegistration::new("https://a.test".parse().unwrap(), None, || {
                Some("one-shot".into())
            });
        // Disconnect before challenge keeps the unsubmitted value.
        assert!(!registration.submitted && registration.key.is_some());
        // Dropping the constructed packet before the socket write is as
        // ambiguous as losing the acknowledgment after committing to SQLite.
        drop(registration.message("device".into(), "public".into(), "proof".into()));
        assert!(registration.submitted);
        for (reply, reason) in [
            (ToHost::EnrollmentLimited, LinkExit::Limited),
            (ToHost::EnrollmentUnavailable, LinkExit::Unavailable),
            (
                ToHost::EnrollmentRequired,
                LinkExit::Enroll("enrollment_retry"),
            ),
        ] {
            assert!(submitted(&mut registration).is_none());
            assert_eq!(
                registration_reply(reply, true, registration.submitted).unwrap(),
                RegistrationReply::Exit(reason)
            );
        }
        assert!(matches!(
            registration_reply(
                ToHost::Registered {
                    device: "123456789".into()
                },
                true,
                registration.submitted
            )
            .unwrap(),
            RegistrationReply::Online(_)
        ));
    }

    #[test]
    fn command_line_enrollment_is_optional_and_consumed_once() {
        for value in [None, Some(""), Some("command-line-marker")] {
            let mut registration =
                ReceiverRegistration::new("https://a.test".parse().unwrap(), None, || {
                    value.map(str::to_owned)
                });
            assert_eq!(
                submitted(&mut registration).as_deref(),
                value.filter(|s| !s.is_empty())
            );
            assert!(submitted(&mut registration).is_none());
        }
    }
}
