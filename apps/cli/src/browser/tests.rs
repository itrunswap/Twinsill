use super::*;
use crate::{args::parse, render::Backend};
use futures_util::{SinkExt, StreamExt};
use tokio_tungstenite::{
    connect_async,
    tungstenite::{Message as ClientMessage, client::IntoClientRequest},
};

#[test]
fn browser_is_an_explicit_view_mode_and_defaults_to_read_only() {
    let args = ["123456789", "--browser"].map(String::from);
    let view = parse("view", &args).unwrap();
    assert!(view.browser && !view.input && view.backend.is_none());
    for command in ["bridge", "shell", "pull", "push"] {
        assert!(parse(command, &args).is_err());
    }
    for flags in [
        "--browser --browser",
        "--browser --render ansi",
        "--render auto --browser",
        "--ssh root@host",
        "--browser --ssh -F",
        "--browser --browser-port 0",
        "--browser-port 8080",
        "--browser --browser-port 65536",
        "--browser --audio",
    ] {
        let args: Vec<_> = std::iter::once("123456789")
            .chain(flags.split_whitespace())
            .map(String::from)
            .collect();
        assert!(parse("view", &args).is_err(), "{flags}");
    }
    let args = [
        "--browser",
        "--ssh",
        "u@box",
        "https://desk.example",
        "123456789",
        "--control",
        "--browser-port",
        "55000",
    ]
    .map(String::from);
    let options = parse("view", &args).unwrap();
    assert!(options.input);
    assert_eq!(options.ssh, Some("u@box"));
    assert_eq!(options.browser_port, Some(55000));
    for (name, backend) in [
        ("auto", None),
        ("ansi", Some(Backend::Ansi)),
        ("sixel", Some(Backend::Sixel)),
        ("kitty", Some(Backend::Kitty)),
    ] {
        let args = ["123456789", "--render", name].map(String::from);
        let options = parse("view", &args).unwrap();
        assert!(!options.browser);
        assert_eq!(options.backend, backend);
    }
}

fn handshake(host: &str, origin: &str) -> axum::http::Request<()> {
    let mut request = format!("ws://{host}/session")
        .into_client_request()
        .unwrap();
    request
        .headers_mut()
        .insert(header::ORIGIN, origin.parse().unwrap());
    request
}

#[tokio::test]
async fn only_one_same_origin_viewer_can_claim_the_private_session() -> Result<()> {
    let viewer = Viewer::bind(Some(0)).await?;
    let addr = viewer.listener.local_addr()?;
    assert!(addr.ip().is_loopback());
    let host = viewer.host.clone();
    let origin = format!("http://{host}");
    let token = viewer.ticket.to_string();
    let server = tokio::spawn(viewer.accept());
    let http = reqwest::Client::builder().no_proxy().build()?;
    assert_eq!(
        http.get(&origin)
            .header("Host", "other.example")
            .send()
            .await?
            .status(),
        403
    );
    for path in ["/", "/viewer.js", "/hid.js", "/viewer.css"] {
        let response = http.get(format!("{origin}{path}")).send().await?;
        assert!(response.status().is_success());
        assert_eq!(response.headers()[header::CACHE_CONTROL], "no-store");
        assert!(
            response.headers()[header::CONTENT_SECURITY_POLICY]
                .to_str()?
                .contains("frame-ancestors 'none'")
        );
        assert!(!response.text().await?.contains(&token));
    }
    assert!(
        connect_async(handshake(&host, "https://other.example"))
            .await
            .is_err()
    );
    let (mut invalid, _) = connect_async(handshake(&host, &origin)).await?;
    invalid.send(ClientMessage::text("invalid")).await?;
    assert!(!matches!(
        timeout(Duration::from_secs(2), invalid.next()).await?,
        Some(Ok(ClientMessage::Text(_) | ClientMessage::Binary(_)))
    ));
    let (mut first, _) = connect_async(handshake(&host, &origin)).await?;
    let (mut second, _) = connect_async(handshake(&host, &origin)).await?;
    first.send(ClientMessage::text(token.clone())).await?;
    let mut socket = timeout(Duration::from_secs(2), server).await???;
    second.send(ClientMessage::text(token)).await?;
    socket.send(Message::Text("first".into())).await?;
    assert_eq!(first.next().await.unwrap()?.into_text()?, "first");
    assert!(!matches!(
        timeout(Duration::from_secs(2), second.next()).await?,
        Some(Ok(ClientMessage::Text(_) | ClientMessage::Binary(_)))
    ));
    Ok(())
}

#[cfg(feature = "webrtc")]
mod rtc {
    use super::*;
    use nexdesk_media::{
        CaptureTarget, Codec, ControllerOffer, DesktopMediaSettings, DesktopView, HostMedia,
        MediaConfig,
    };
    use nexdesk_session::{
        DesktopConnection,
        control::{ActionKind, ControlMessage, DesktopState, Grant},
        pairing::CredentialKind,
    };

    // A real peer connection with a test pattern, never a screen or OS input device.
    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn web_rtc_video_and_browser_input_round_trip() -> Result<()> {
        timeout(Duration::from_secs(25), round_trip()).await?
    }

    async fn round_trip() -> Result<()> {
        let media = HostMedia::new(MediaConfig {
            capture: CaptureTarget::Pattern,
            codec: Codec::Vp8,
            fps: 15,
            audio_probe: false,
            #[cfg(target_os = "windows")]
            prefer_mf_h264: false,
        })?;
        let offer = ControllerOffer::desktop().await?;
        let (_host, answer, mut pipes) = media
            .answer_desktop(
                offer.sdp(),
                DesktopMediaSettings {
                    capture: CaptureTarget::Pattern,
                    extended: false,
                    audio: false,
                    video_enabled: true,
                    encoding: None,
                    start_paused: false,
                },
            )
            .await?;
        let view = offer.apply_answer(&answer).await?;
        let connected = ConnectedDesktop {
            pairing_version: 2,
            credential: CredentialKind::Temporary,
            connection: DesktopConnection {
                identity: URL_SAFE_NO_PAD.encode([0; 32]).parse()?,
                view: DesktopView::WebRtc(Box::new(view)),
                webrtc_fallback: false,
                native_fallback_reason: None,
                video_enabled: true,
            },
            grant: Grant::Control,
            resume: Zeroizing::default(),
            capabilities: None,
            file_ops_v2: false,
            file_block_size: 0,
            manager: None,
            cancel_reports_commit: false,
            file_changes: false,
        };
        let mut live = Live::new(connected)?;
        let viewer = Viewer::bind(Some(0)).await?;
        let request = handshake(&viewer.host, &format!("http://{}", viewer.host));
        let ticket = viewer.ticket.to_string();
        let (done, wait) = oneshot::channel();
        let serving = async {
            let socket = viewer.accept().await?;
            let result = stream::run(&mut live, socket, None).await;
            live.close();
            result
        };
        let browser = async {
            let (mut ws, _) = connect_async(request).await?;
            ws.send(ClientMessage::text(ticket)).await?;
            let (mut frame, mut control) = (false, false);
            while !frame || !control {
                match ws.next().await.expect("viewer socket closed")? {
                    ClientMessage::Binary(bytes) => {
                        assert!(bytes.starts_with(&[0xff, 0xd8]));
                        frame = true;
                    }
                    ClientMessage::Text(json) => {
                        let data: serde_json::Value = serde_json::from_str(&json)?;
                        control = data["control"] == true && data["generation"] == "27";
                    }
                    _ => {}
                }
            }
            for event in [
                r#"{"kind":"painted"}"#,
                r#"{"kind":"input","generation":"26","event":{"kind":"key","code":458757,"down":true}}"#,
                r#"{"kind":"input","generation":"27","event":{"kind":"key","code":458756,"down":true}}"#,
                r#"{"kind":"input","generation":"27","event":{"kind":"button","x":99,"y":65000,"code":1,"down":true}}"#,
                r#"{"kind":"input","generation":"27","event":{"kind":"release"}}"#,
            ] {
                ws.send(ClientMessage::text(event)).await?;
            }
            wait.await?;
            ws.send(ClientMessage::text(r#"{"kind":"close"}"#)).await?;
            Ok::<_, Box<dyn std::error::Error>>(())
        };
        let host = async {
            assert!(pipes.control.wait_open().await);
            let state = DesktopState {
                generation: 27,
                can_input: true,
                width: 1920,
                height: 1080,
                ..Default::default()
            };
            assert!(pipes.control.send(&ControlMessage::State(state).pack()));
            let mut actions = vec![];
            loop {
                let packet = pipes.control.recv().await.expect("control closed");
                let Some(ControlMessage::Action(action)) = ControlMessage::unpack(&packet) else {
                    panic!("unexpected packet")
                };
                if action.kind() == ActionKind::Heartbeat {
                    continue;
                }
                assert_eq!(action.generation, 27);
                actions.push((action.kind(), action.code, action.x, action.y));
                if action.kind() == ActionKind::Release {
                    break;
                }
            }
            assert_eq!(
                actions,
                [
                    (ActionKind::Key, 0x70004, 0, 0),
                    (ActionKind::Button, 1, 99, 65000),
                    (ActionKind::Release, 0, 0, 0)
                ]
            );
            done.send(()).unwrap();
            Ok::<_, Box<dyn std::error::Error>>(())
        };
        tokio::try_join!(serving, browser, host)?;
        Ok(())
    }
}
