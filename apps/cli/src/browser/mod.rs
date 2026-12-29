//! A single-use loopback viewer. Credentials, host trust and consent stay in the CLI.
mod launch;
mod stream;

use std::{
    io::{self, Write},
    net::Ipv4Addr,
    sync::{Arc, Mutex},
    time::Duration,
};

use axum::{
    Router,
    extract::{
        State, WebSocketUpgrade,
        ws::{Message, WebSocket},
    },
    http::{HeaderMap, HeaderValue, StatusCode, header},
    middleware::{self, Next},
    response::{Html, IntoResponse, Response},
    routing::get,
};
use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD};
use nexdesk_session::ConnectedDesktop;
use ring::rand::{SecureRandom, SystemRandom};
use subtle::ConstantTimeEq;
use tokio::{net::TcpListener, sync::oneshot, time::timeout};
use zeroize::Zeroizing;

use crate::{Result, desktop::Live};
pub(super) use launch::via_ssh;

const PORT: u16 = 54110;
const ATTACH_TIMEOUT: Duration = Duration::from_secs(120);
const SCRIPT: &str = "text/javascript; charset=utf-8";

pub(super) struct Viewer {
    listener: TcpListener,
    host: String,
    ticket: Zeroizing<String>,
}

struct Gate {
    host: String,
    ticket: Zeroizing<String>,
    claim: Mutex<Option<oneshot::Sender<WebSocket>>>,
}

impl Viewer {
    pub(super) async fn bind(port: Option<u16>) -> io::Result<Self> {
        let port = port.unwrap_or(PORT);
        let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, port))
            .await
            .map_err(|err| {
                io::Error::new(
                    err.kind(),
                    format!("cannot bind 127.0.0.1:{port} ({err}), choose another --browser-port"),
                )
            })?;
        let mut bytes = Zeroizing::new([0u8; 32]);
        SystemRandom::new()
            .fill(&mut *bytes)
            .map_err(|_| io::Error::other("viewer ticket unavailable"))?;
        Ok(Self {
            host: listener.local_addr()?.to_string(),
            listener,
            ticket: Zeroizing::new(URL_SAFE_NO_PAD.encode(*bytes)),
        })
    }

    fn url(&self) -> Zeroizing<String> {
        Zeroizing::new(format!("http://{}/#{}", self.host, self.ticket.as_str()))
    }

    async fn accept(self) -> io::Result<WebSocket> {
        let (send, receive) = oneshot::channel();
        let gate = Arc::new(Gate {
            host: self.host,
            ticket: self.ticket,
            claim: Mutex::new(Some(send)),
        });
        let app = Router::new()
            .route("/", get(|| async { Html(include_str!("index.html")) }))
            .route(
                "/viewer.css",
                get(|| async {
                    (
                        [(header::CONTENT_TYPE, "text/css; charset=utf-8")],
                        include_str!("viewer.css"),
                    )
                }),
            )
            .route(
                "/viewer.js",
                get(|| async { ([(header::CONTENT_TYPE, SCRIPT)], include_str!("viewer.js")) }),
            )
            .route(
                "/hid.js",
                get(|| async {
                    (
                        [(header::CONTENT_TYPE, SCRIPT)],
                        include_str!("../../../web/src/hid.js"),
                    )
                }),
            )
            .route("/session", get(upgrade))
            .layer(middleware::from_fn_with_state(gate.clone(), restrict))
            .with_state(gate);
        // Drop the listener as soon as the authenticated socket has been handed off.
        tokio::select! {
            result = axum::serve(self.listener, app) => {
                result?;
                Err(io::Error::other("viewer listener stopped"))
            }
            socket = receive => socket.map_err(|_| io::Error::other("viewer disconnected")),
        }
    }

    pub(super) async fn run(
        self,
        connected: ConnectedDesktop,
        requested_input: bool,
        output: &mut dyn Write,
    ) -> Result<()> {
        let mut live = Live::new(connected)?;
        live.can_control &= requested_input;
        let session = async {
            let url = self.url();
            launch::announce(&url, &self.host, output)?;
            drop(url);
            let mut first = None;
            let attach = timeout(ATTACH_TIMEOUT, self.accept());
            tokio::pin!(attach);
            let mut tick = tokio::time::interval(Duration::from_millis(750));
            let socket = loop {
                tokio::select! {
                    socket = &mut attach => break socket.map_err(|_| io::Error::new(
                        io::ErrorKind::TimedOut, "browser did not connect within 120 seconds"
                    ))??,
                    _ = tick.tick() => {
                        if !stream::heartbeat(&live) { return Ok(()); }
                    }
                    packet = live.control.recv() => {
                        if !live.update(packet) { return Ok(()); }
                    }
                    frame = live.view.next_frame() => {
                        first = frame?;
                        if first.is_none() { return Ok(()); }
                    }
                }
            };
            writeln!(output, "Browser connected. Press Ctrl+C to disconnect.")?;
            stream::run(&mut live, socket, first).await
        };
        let result = tokio::select! {
            result = session => result,
            stop = tokio::signal::ctrl_c() => stop.map_err(Into::into),
        };
        live.close();
        result
    }
}

async fn restrict(
    State(gate): State<Arc<Gate>>,
    req: axum::extract::Request,
    next: Next,
) -> Response {
    if req
        .headers()
        .get(header::HOST)
        .and_then(|h| h.to_str().ok())
        != Some(&gate.host)
    {
        return StatusCode::FORBIDDEN.into_response();
    }
    let mut response = next.run(req).await;
    let headers = response.headers_mut();
    headers.insert(header::CACHE_CONTROL, HeaderValue::from_static("no-store"));
    headers.insert(
        header::REFERRER_POLICY,
        HeaderValue::from_static("no-referrer"),
    );
    headers.insert(
        header::X_CONTENT_TYPE_OPTIONS,
        HeaderValue::from_static("nosniff"),
    );
    headers.insert(header::CONTENT_SECURITY_POLICY, HeaderValue::from_str(&format!(
        "default-src 'none'; script-src 'self'; style-src 'self'; connect-src ws://{}; frame-ancestors 'none'; base-uri 'none'; form-action 'none'",
        gate.host
    )).expect("loopback address"));
    response
}

async fn upgrade(
    headers: HeaderMap,
    State(gate): State<Arc<Gate>>,
    ws: WebSocketUpgrade,
) -> Response {
    if headers.get(header::ORIGIN).and_then(|h| h.to_str().ok())
        != Some(&format!("http://{}", gate.host))
    {
        return StatusCode::FORBIDDEN.into_response();
    }
    ws.max_frame_size(1024)
        .max_message_size(1024)
        .on_upgrade(move |mut socket| async move {
            // The URL fragment never enters the HTTP request, referrer or a cookie.
            // Bad or idle sockets cannot consume the one valid ticket.
            if let Ok(Some(Ok(Message::Text(token)))) =
                timeout(Duration::from_secs(5), socket.recv()).await
                && bool::from(gate.ticket.as_bytes().ct_eq(token.as_bytes()))
                && let Some(tx) = gate.claim.lock().expect("viewer claim").take()
            {
                let _ = tx.send(socket);
            }
        })
}

#[cfg(test)]
mod tests;
