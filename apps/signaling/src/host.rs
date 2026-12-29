//! Host authentication and the lifetime of a single registered connection.
use crate::{
    Dispatch, HEARTBEAT, Live, MAX_SOURCE_ONLINE, MAX_SOURCE_REGISTRATIONS, Reply, Service,
    client_address, random, sha256,
    store::{self, Enrollment},
    supports_scoped_pairing,
};
use axum::{
    extract::{
        ConnectInfo, State, WebSocketUpgrade,
        ws::{Message, WebSocket},
    },
    http::{HeaderMap, StatusCode, header},
    response::{IntoResponse, Response},
};
use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD};
use futures_util::{SinkExt, StreamExt};
use nexdesk_core::{DeviceId, rate_limit_key};
use nexdesk_directory::{
    ENROLLMENT_HEADER, ENROLLMENT_VERSION, FromHost, PROTOCOL_VERSION, SOCKET_LIMIT, ToHost,
    registration_message, token_bytes,
};
use ring::{hmac, signature};
use serde_json::Value;
use std::{
    collections::HashMap,
    net::{IpAddr, SocketAddr},
    sync::{Arc, atomic::Ordering::Relaxed},
    time::Duration,
};
use tokio::sync::{OwnedSemaphorePermit, mpsc, oneshot, watch};

impl Live {
    pub(super) fn can_connect(&self, device: &DeviceId, source: IpAddr) -> bool {
        let key = rate_limit_key(source);
        (self.devices.len() < self.max_online.unwrap_or(1024) || self.devices.contains_key(device))
            && self
                .devices
                .0
                .iter()
                .filter(|(id, entry)| *id != device && entry.connection.source == key)
                .count()
                < MAX_SOURCE_ONLINE
    }
}

pub(super) struct Connection {
    pub(super) source: IpAddr,
    pub(super) lease: u64,
    pub(super) send: mpsc::Sender<Dispatch>,
    pub(super) scoped: bool,
}

// Keep dispatch and cancellation on the same lease. Ordinary replacement
// drops the old sender without sending a false revocation to the old host.
struct Device {
    connection: Connection,
    kick: watch::Sender<bool>,
}

#[derive(Default)]
pub(super) struct Devices(HashMap<DeviceId, Device>);

impl Devices {
    pub(super) fn insert(&mut self, id: DeviceId, connection: Connection) -> watch::Receiver<bool> {
        let (kick, receiver) = watch::channel(false);
        self.0.insert(id, Device { connection, kick });
        receiver
    }
    pub(super) fn get(&self, id: &DeviceId) -> Option<&Connection> {
        self.0.get(id).map(|entry| &entry.connection)
    }
    pub(super) fn len(&self) -> usize {
        self.0.len()
    }
    pub(super) fn contains_key(&self, id: &DeviceId) -> bool {
        self.0.contains_key(id)
    }
    fn revoke(&mut self, id: &DeviceId) -> Option<u64> {
        let entry = self.0.remove(id)?;
        entry.kick.send_replace(true);
        Some(entry.connection.lease)
    }
}

impl Service {
    pub fn kick(&self, id: &str) {
        let Ok(device) = id.parse::<DeviceId>() else {
            return;
        };
        if let Ok(mut live) = self.live.lock()
            && let Some(lease) = live.devices.revoke(&device)
        {
            live.routes.retain(|_, route| route.lease != lease);
            drop(live);
            self.presence_changed(&device, false);
        }
    }
}

pub(super) async fn upgrade_host(
    State(service): State<Arc<Service>>,
    ConnectInfo(source): ConnectInfo<SocketAddr>,
    headers: HeaderMap,
    ws: WebSocketUpgrade,
) -> Response {
    // This endpoint authenticates a native host, independently of browser requests.
    if headers.contains_key(header::ORIGIN) {
        return StatusCode::FORBIDDEN.into_response();
    }
    if !service.registry.ready() {
        return StatusCode::SERVICE_UNAVAILABLE.into_response();
    }
    let slot = client_address(&service, source, &headers)
        .and_then(|source| RegistrationSlot::acquire(&service, source));
    let slot = match slot {
        Ok(slot) => slot,
        Err(status) => return status.into_response(),
    };
    let meta = if let Some(encoded) = headers.get("x-nexdesk-host-meta") {
        if encoded.len() > 1368 {
            return StatusCode::BAD_REQUEST.into_response();
        }
        let Some(meta) = URL_SAFE_NO_PAD
            .decode(encoded.as_bytes())
            .or_else(|_| base64::engine::general_purpose::URL_SAFE.decode(encoded.as_bytes()))
            .ok()
            .and_then(|bytes| store::HostMeta::parse(&bytes))
        else {
            return StatusCode::BAD_REQUEST.into_response();
        };
        Some(meta)
    } else {
        None
    };
    let scoped = supports_scoped_pairing(&headers);
    let detailed = headers
        .get(ENROLLMENT_HEADER)
        .is_some_and(|value| value == ENROLLMENT_VERSION);
    let shutdown = service.shutdown.subscribe();
    let mut response = ws
        .max_message_size(SOCKET_LIMIT)
        .max_frame_size(SOCKET_LIMIT)
        .on_upgrade(move |socket| {
            host_socket(service, socket, slot, scoped, detailed, meta, shutdown)
        });
    if detailed {
        response.headers_mut().insert(
            ENROLLMENT_HEADER,
            header::HeaderValue::from_static(ENROLLMENT_VERSION),
        );
    }
    response
}

async fn send(socket: &mut WebSocket, message: ToHost) -> Option<()> {
    tokio::time::timeout(Duration::from_secs(5), socket.send(host_message(message)?))
        .await
        .ok()?
        .ok()
}

fn host_message(message: ToHost) -> Option<Message> {
    let json = serde_json::to_string(&message).ok()?;
    (json.len() <= SOCKET_LIMIT).then(|| Message::Text(json.into()))
}

async fn register(
    service: &Arc<Service>,
    socket: &mut WebSocket,
    source: IpAddr,
    detailed: bool,
    meta: Option<store::HostMeta>,
    shutdown: &mut watch::Receiver<bool>,
) -> Option<DeviceId> {
    let nonce = random::<32>().ok()?;
    send(
        socket,
        ToHost::Challenge {
            nonce: nonce.clone(),
        },
    )
    .await?;
    let first = tokio::select! {
        _ = shutdown.wait_for(|stop| *stop) => return None,
        message = tokio::time::timeout(Duration::from_secs(5), socket.recv()) => message.ok()??.ok()?,
    };
    let Message::Text(message) = first else {
        return None;
    };
    let FromHost::Register(proof) = serde_json::from_str(&message).ok()? else {
        return None;
    };
    if proof.version != PROTOCOL_VERSION || token_bytes::<32>(&proof.identity).is_none() {
        return None;
    }
    let key = token_bytes::<32>(&proof.key)?;
    let signed = token_bytes::<64>(&proof.signature)?;
    signature::UnparsedPublicKey::new(&signature::ED25519, key)
        .verify(
            &registration_message(&service.origin, &nonce, &proof.key, &proof.identity),
            &signed,
        )
        .ok()?;
    let supplied_key = proof
        .enrollment
        .as_ref()
        .is_some_and(|value| !value.is_empty());
    let can_enroll = service.enrollment.is_none_or(|expected| {
        proof.enrollment.as_ref().is_some_and(|actual| {
            let key = hmac::Key::new(hmac::HMAC_SHA256, &expected);
            let supplied = hmac::Key::new(hmac::HMAC_SHA256, &sha256(actual.as_bytes()));
            hmac::verify(
                &key,
                b"nexdesk enrollment",
                hmac::sign(&supplied, b"nexdesk enrollment").as_ref(),
            )
            .is_ok()
        })
    });
    let registry = service.registry.clone();
    let result = tokio::task::spawn_blocking(move || {
        registry.register_host(&proof.key, &proof.identity, can_enroll, source, meta)
    })
    .await;
    let outcome = result
        .ok()
        .and_then(Result::ok)
        .filter(|_| service.registry.ready());
    let rejection = match registration_result(outcome, supplied_key, detailed) {
        Ok(device) => return Some(device),
        Err(rejection) => rejection,
    };
    // Legacy hosts cannot decode the new variants. Disconnect for retry
    // instead of reporting ordinary enrollment failures as revocation.
    if let Some(message) = rejection {
        send(socket, message).await;
    }
    None
}

pub(super) fn registration_result(
    outcome: Option<Enrollment>,
    supplied_key: bool,
    detailed: bool,
) -> Result<DeviceId, Option<ToHost>> {
    let issue = match outcome {
        Some(Enrollment::Registered(device)) => return Ok(device),
        Some(Enrollment::Denied) => ToHost::Revoked,
        _ if !detailed => return Err(None),
        Some(Enrollment::Limited) => ToHost::EnrollmentLimited,
        Some(Enrollment::KeyRequired) if supplied_key => ToHost::EnrollmentInvalid,
        Some(Enrollment::KeyRequired) => ToHost::EnrollmentRequired,
        None => ToHost::EnrollmentUnavailable,
    };
    Err(Some(issue))
}

pub(super) struct RegistrationSlot {
    service: Arc<Service>,
    source: IpAddr,
    _global: OwnedSemaphorePermit,
}

impl RegistrationSlot {
    pub(super) fn acquire(service: &Arc<Service>, source: IpAddr) -> Result<Self, StatusCode> {
        let permit = service
            .pairing_slots
            .clone()
            .try_acquire_owned()
            .map_err(|_| StatusCode::TOO_MANY_REQUESTS)?;
        let mut live = service
            .live
            .lock()
            .map_err(|_| StatusCode::SERVICE_UNAVAILABLE)?;
        let source = rate_limit_key(source);
        let pending = live.registrations.entry(source).or_default();
        if *pending >= MAX_SOURCE_REGISTRATIONS {
            return Err(StatusCode::TOO_MANY_REQUESTS);
        }
        *pending += 1;
        Ok(Self {
            service: service.clone(),
            source,
            _global: permit,
        })
    }
}

impl Drop for RegistrationSlot {
    fn drop(&mut self) {
        if let Ok(mut live) = self.service.live.lock()
            && let Some(pending) = live.registrations.get_mut(&self.source)
        {
            *pending -= 1;
            if *pending == 0 {
                live.registrations.remove(&self.source);
            }
        }
    }
}

async fn host_socket(
    service: Arc<Service>,
    mut socket: WebSocket,
    slot: RegistrationSlot,
    scoped: bool,
    detailed: bool,
    meta: Option<store::HostMeta>,
    mut shutdown: watch::Receiver<bool>,
) {
    if *shutdown.borrow() {
        return;
    }
    let source = slot.source;
    let Some(device) = register(&service, &mut socket, source, detailed, meta, &mut shutdown).await
    else {
        return;
    };
    drop(slot);
    if *shutdown.borrow() {
        return;
    }
    let lease = service.serial.fetch_add(1, Relaxed);
    let (send_queue, mut queue) = mpsc::channel::<Dispatch>(16);
    let accepted = if let Ok(mut live) = service.live.lock() {
        if !live.can_connect(&device, source) {
            Err(ToHost::EnrollmentLimited)
        } else {
            match service.registry.allowed(&device) {
                Ok(true) => Ok(live.devices.insert(
                    device.clone(),
                    Connection {
                        source,
                        lease,
                        send: send_queue,
                        scoped,
                    },
                )),
                Ok(false) => Err(ToHost::Revoked),
                Err(_) => Err(ToHost::EnrollmentUnavailable),
            }
        }
    } else {
        return;
    };
    let mut kicked = match accepted {
        Ok(receiver) => receiver,
        Err(reason) => {
            if detailed || matches!(reason, ToHost::Revoked) {
                send(&mut socket, reason).await;
            }
            return;
        }
    };
    let _lease = HostLease {
        service: &service,
        device: &device,
        lease,
    };
    if send(
        &mut socket,
        ToHost::Registered {
            device: device.to_string(),
        },
    )
    .await
    .is_none()
    {
        return;
    }
    service.presence_changed(&device, true);
    let (mut sink, mut source) = socket.split();
    let revoked = {
        let (outgoing, mut messages) = mpsc::channel(16);
        let writer = async {
            let mut heartbeat = tokio::time::interval(HEARTBEAT);
            loop {
                let message = tokio::select! {
                    biased;
                    _ = heartbeat.tick() => {
                        // A stale cache closes the socket for a retry, never a false revocation.
                        let Ok(allowed) = service.registry.allowed(&device) else { break; };
                        if !allowed {
                            if let Some(message) = host_message(ToHost::Revoked) {
                                let _ = tokio::time::timeout(Duration::from_secs(5), sink.send(message)).await;
                            }
                            break;
                        }
                        Message::Ping(Default::default())
                    }
                    message = messages.recv() => {
                        let Some(message) = message else { break };
                        message
                    }
                };
                if !matches!(
                    tokio::time::timeout(Duration::from_secs(5), sink.send(message)).await,
                    Ok(Ok(()))
                ) {
                    break;
                }
            }
        };
        tokio::pin!(writer);
        let mut activity = tokio::time::Instant::now();
        let mut pending = HashMap::<u64, oneshot::Sender<Reply>>::new();
        let mut revoked = false;
        loop {
            tokio::select! {
                signal = kicked.changed() => { revoked = signal.is_ok() && *kicked.borrow(); break; }
                _ = shutdown.wait_for(|stop| *stop) => break,
                _ = &mut writer => break,
                _ = tokio::time::sleep_until(activity + HEARTBEAT * 4) => break,
                queued = queue.recv() => {
                    let Some(dispatch) = queued else { revoked = *kicked.borrow(); break };
                    pending.retain(|_, send| !send.is_closed());
                    if pending.len() >= 16 {
                        let _ = dispatch.result.send((StatusCode::SERVICE_UNAVAILABLE, Value::Null));
                        continue;
                    }
                    if dispatch.result.is_closed() { continue }
                    let call = dispatch.call.call;
                    if host_message(ToHost::Request(dispatch.call))
                        .is_some_and(|message| outgoing.try_send(message).is_ok())
                    {
                        pending.insert(call, dispatch.result);
                    } else {
                        let _ = dispatch.result.send((StatusCode::SERVICE_UNAVAILABLE, Value::Null));
                    }
                }
                message = source.next() => {
                    let Some(Ok(message)) = message else { break };
                    activity = tokio::time::Instant::now();
                    match message {
                        Message::Text(text) => {
                            let Ok(FromHost::Reply { call, status, body }) = serde_json::from_str(&text) else { break };
                            let Ok(status) = StatusCode::from_u16(status) else { break };
                            if let Some(result) = pending.remove(&call) {
                                let _ = result.send((status, body));
                            }
                        }
                        Message::Ping(_) | Message::Pong(_) => {}
                        _ => break,
                    }
                }
            }
        }
        revoked
    };
    if revoked && let Some(message) = host_message(ToHost::Revoked) {
        let _ = tokio::time::timeout(Duration::from_millis(800), async {
            sink.send(message).await?;
            sink.close().await
        })
        .await;
    }
}

struct HostLease<'a> {
    service: &'a Service,
    device: &'a DeviceId,
    lease: u64,
}

impl Drop for HostLease<'_> {
    fn drop(&mut self) {
        let mut removed = false;
        if let Ok(mut live) = self.service.live.lock() {
            if live
                .devices
                .get(self.device)
                .is_some_and(|entry| entry.lease == self.lease)
            {
                live.devices.0.remove(self.device);
                removed = true;
            }
            live.routes.retain(|_, route| route.lease != self.lease);
        }
        if removed {
            self.service.presence_changed(self.device, false);
        }
    }
}
