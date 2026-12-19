#![cfg(any(target_os = "windows", target_os = "macos"))]

use std::sync::{Arc, Mutex};

use axum::{Json, Router, http::StatusCode, routing::post};
use nexdesk_core::{SCOPED_PAIRING_VERSION, TransportPreference};
use nexdesk_session::{
    DesktopRequest, LanTrust, SessionError,
    collaboration::Capabilities,
    connect_desktop, connect_routed,
    pairing::{
        AccessCode, ConnectionSecret, CredentialKind, HostPairing, LoginRequest, PairingScope,
    },
};
use serde_json::json;

#[tokio::test]
async fn directory_admission_keeps_rate_limits_distinct_from_host_capacity()
-> Result<(), Box<dyn std::error::Error>> {
    use nexdesk_directory::{
        DirectoryClient, DirectoryError, PairStep, REGISTRY_NOT_READY, ROUTE_ISSUE_HEADER,
        SessionRoute,
    };
    let route: SessionRoute =
        serde_json::from_value(json!({"id": "A".repeat(43), "ice": {"servers": []}}))?;
    for (code, issue) in [
        (409, ""),
        (429, ""),
        (503, ""),
        (503, "other"),
        (503, REGISTRY_NOT_READY),
    ] {
        let handler = post(move || async move {
            let mut headers = axum::http::HeaderMap::new();
            if !issue.is_empty() {
                headers.insert(ROUTE_ISSUE_HEADER, issue.parse().unwrap());
            }
            (StatusCode::from_u16(code).unwrap(), headers)
        });
        let app = Router::new()
            .route("/api/v1/devices/{device}/session", handler.clone())
            .route("/api/v1/sessions/{id}/finish", handler);
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await?;
        let addr = listener.local_addr()?;
        let server = tokio::spawn(async move { axum::serve(listener, app).await });
        let client = DirectoryClient::new(format!("http://{addr}").parse()?)?;
        let admitted = client.open(&"123456789".parse()?).await;
        let forwarded = client
            .pair::<_, serde_json::Value>(&route, PairStep::Finish, &json!({}))
            .await;
        server.abort();
        use DirectoryError::*;
        assert!(matches!(
            (code, issue, admitted, forwarded),
            (409, _, Err(Busy), Err(Busy))
                | (429, _, Err(RateLimited), Err(Busy))
                | (503, REGISTRY_NOT_READY, Err(NotReady), Err(NotReady))
                | (503, "" | "other", Err(Unavailable), Err(ForwardUnavailable))
        ));
    }
    Ok(())
}

fn file_request() -> DesktopRequest<'static> {
    DesktopRequest {
        file_parent: None,
        input: false,
        resume: None,
        capabilities: Some(Capabilities::FILE_READ),
        controller: None,
        force_relay: false,
        system_cursor: false,
        transport_engine: TransportPreference::NativeUdp,
        prefer_hardware_decode: false,
        start_chroma_444: false,
        native_diagnostics: None,
        file_transfer_peer: None,
        delivery: &[],
        video_enabled: false,
    }
}

#[derive(Clone, Copy, Debug)]
enum Peer {
    Current,
    Old,
    Denied,
    Busy,
    Downgrade,
    Stripped,
}

// Stop at identity confirmation, before opening a data channel. Exercise the
// actual HTTP client, wire formats, host proof and saved credential hint.
#[tokio::test]
async fn desktop_only_negotiates_legacy_format_after_parse_rejection()
-> Result<(), Box<dyn std::error::Error>> {
    use Peer::*;
    let temporary = HostPairing::enroll(&AccessCode::parse(b"Ab1de2")?)?;
    let password = ConnectionSecret::parse(b"123456", CredentialKind::Security)?;
    let security = Arc::new(temporary.enroll_security(&password)?);
    let pin = temporary.identity();
    let temporary = Arc::new(temporary);
    for routed in [false, true] {
        for peer in [Current, Old, Denied, Busy, Downgrade, Stripped] {
            if routed && matches!(peer, Stripped) {
                continue;
            }
            let starts = Arc::new(Mutex::new(Vec::new()));
            let calls = starts.clone();
            let temp = temporary.clone();
            let long = security.clone();
            let mut opens = 0;
            let opened = Arc::new(Mutex::new(0));
            let routes = opened.clone();
            let open = post(move || async move {
                let mut count = routes.lock().unwrap();
                *count += 1;
                let scoped = *count == 1 || !matches!(peer, Downgrade);
                Json(json!({
                    "id": if *count == 1 { "A".repeat(43) } else { "B".repeat(42) + "A" },
                    "pairing": scoped.then_some(SCOPED_PAIRING_VERSION),
                    "ice": {"servers": []}
                }))
            });
            let start = post(move |Json(request): Json<LoginRequest>| async move {
                let scope = if routed {
                    PairingScope::Directory
                } else {
                    PairingScope::Collaboration
                };
                calls.lock().unwrap().push(request.automatic());
                let result = match peer {
                    Current | Stripped => temp.start_automatic(request, scope, true, Some(&long)),
                    Old | Downgrade if request.automatic() => {
                        return Err(if routed {
                            StatusCode::BAD_REQUEST
                        } else {
                            StatusCode::UNPROCESSABLE_ENTITY
                        });
                    }
                    Old | Downgrade => long.start_in(request, scope),
                    Denied => return Err(StatusCode::UNAUTHORIZED),
                    Busy => return Err(StatusCode::TOO_MANY_REQUESTS),
                };
                result
                    .map(|(_, mut reply)| {
                        if matches!(peer, Stripped) {
                            reply.proof_version = None;
                        }
                        Json(reply)
                    })
                    .map_err(|_| StatusCode::UNAUTHORIZED)
            });
            let app = Router::new()
                .route("/api/v1/devices/{device}/session", open)
                .route(
                    if routed {
                        "/api/v1/sessions/{id}/start"
                    } else {
                        "/m3/pair/start"
                    },
                    start,
                );
            let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await?;
            let addr = listener.local_addr()?;
            let server = tokio::spawn(async move { axum::serve(listener, app).await });
            let secret = if matches!(peer, Old) {
                ConnectionSecret::from_keyring(&password.keyring_bytes())?
            } else {
                ConnectionSecret::entered(b"123456")?
            };
            let cancel = |_| async { false };
            let unexpected = || panic!("must stop before consent");
            let result = if routed {
                connect_routed(
                    format!("http://{addr}").parse()?,
                    "012345678".parse()?,
                    secret,
                    Some(pin),
                    file_request(),
                    cancel,
                    unexpected,
                )
                .await
            } else {
                let trust = LanTrust {
                    identity: Some(pin),
                    min_pairing_version: if matches!(peer, Downgrade | Stripped) {
                        2
                    } else {
                        1
                    },
                };
                connect_desktop(addr, secret, trust, file_request(), cancel, unexpected).await
            };
            server.abort();
            let error = result.err().expect("no session expected");
            assert!(
                matches!(
                    (peer, &error),
                    (Current | Old, SessionError::Unconfirmed)
                        | (Denied, SessionError::Rejected)
                        | (Busy, SessionError::Busy)
                        | (Downgrade, SessionError::ProtocolUpgrade)
                        | (Downgrade | Stripped, SessionError::PairingDowngrade)
                ),
                "{peer:?} routed={routed}: {error:?}"
            );
            if !routed && matches!(peer, Downgrade | Stripped) {
                assert!(matches!(error, SessionError::PairingDowngrade));
            }
            let expected = if matches!(peer, Old) {
                vec![true, false]
            } else {
                vec![true]
            };
            assert_eq!(*starts.lock().unwrap(), expected);
            if routed {
                opens = if matches!(peer, Old | Downgrade) {
                    2
                } else {
                    1
                };
            }
            assert_eq!(*opened.lock().unwrap(), opens);
        }
    }
    Ok(())
}
