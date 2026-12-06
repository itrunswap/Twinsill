#![cfg(any(target_os = "windows", target_os = "macos"))]

use std::{
    io::{BufRead, BufReader, Write},
    net::{Ipv4Addr, SocketAddr},
    process::{Child, ChildStdin, Command, Stdio},
    time::Duration,
};

use nexdesk_core::TransportPreference;
use nexdesk_media::{CaptureKind, ControlPipe, FrameSize, Preset, Quality, TransportEngine};
use nexdesk_session::{
    ConnectedDesktop, DesktopRequest, SessionError,
    collaboration::{Capabilities, Problem, Reply, Request, decode, encode},
    connect_desktop,
    control::{Action, ControlMessage},
    pairing::AccessCode,
};
use nexdesk_store::{Store, WorkspacePreferences};
use serde_json::{Value, json};

struct Fixture {
    child: Child,
    input: ChildStdin,
    events: tokio::sync::mpsc::UnboundedReceiver<Value>,
    root: tempfile::TempDir,
    ready: Option<Value>,
}

impl Fixture {
    fn start(codec: &str, capture: &[&str]) -> Self {
        let root = tempfile::tempdir().unwrap();
        let mut child = Command::new(env!("CARGO_BIN_EXE_twinsill-agent"))
            .args([
                "host",
                "--listen",
                "127.0.0.1:0",
                "--volatile",
                "--codec",
                codec,
            ])
            .args(capture)
            .env("NEXDESK_DATA_DIR", root.path())
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::inherit())
            .spawn()
            .unwrap();
        let input = child.stdin.take().unwrap();
        let output = child.stdout.take().unwrap();
        let (sender, events) = tokio::sync::mpsc::unbounded_channel();
        std::thread::spawn(move || {
            for line in BufReader::new(output).lines().map_while(Result::ok) {
                if let Ok(event) = serde_json::from_str(&line)
                    && sender.send(event).is_err()
                {
                    break;
                }
            }
        });
        Self {
            child,
            input,
            events,
            root,
            ready: None,
        }
    }

    async fn event(&mut self, name: &str) -> Value {
        tokio::time::timeout(Duration::from_secs(22), async {
            while let Some(event) = self.events.recv().await {
                if event["event"] == name {
                    return event;
                }
            }
            panic!("fixture ended before {name}");
        })
        .await
        .unwrap()
    }

    fn set_transport(&self, transport_engine: TransportPreference) {
        let preferences: WorkspacePreferences = serde_json::from_value(json!({
            "transport_engine": transport_engine,
        }))
        .unwrap();
        Store::open_in(self.root.path())
            .unwrap()
            .save_workspace_preferences(preferences)
            .unwrap();
    }

    async fn attempt(
        &mut self,
        engine: TransportPreference,
    ) -> Result<ConnectedDesktop, SessionError> {
        if self.ready.is_none() {
            self.ready = Some(self.event("ready").await);
        }
        let ready = self.ready.as_ref().unwrap();
        let address =
            SocketAddr::from((Ipv4Addr::LOCALHOST, ready["port"].as_u64().unwrap() as u16));
        let code = AccessCode::parse(ready["code"].as_str().unwrap().as_bytes()).unwrap();
        let pin = ready["identity"].as_str().unwrap().parse().unwrap();
        let consent = async {
            let offer = self.event("request").await;
            assert_eq!(offer["request_input"], false);
            self.send(
                json!({"command": "decide", "request": offer["request"], "decision": "view"}),
            );
        };
        let connection = connect_desktop(
            address,
            code,
            Some(pin),
            DesktopRequest {
                input: false,
                resume: None,
                capabilities: Some(Capabilities::CLIPBOARD),
                controller: None,
                force_relay: false,
                system_cursor: false,
                transport_engine: engine,
                start_chroma_444: false,
                native_diagnostics: None,
            },
            |_| async { true },
            || {},
        );
        tokio::pin!(connection);
        tokio::select! {
            result = &mut connection => result,
            () = consent => connection.await,
        }
    }

    fn send(&mut self, command: Value) {
        writeln!(self.input, "{command}").unwrap();
        self.input.flush().unwrap();
    }
}

impl Drop for Fixture {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

async fn verify_idle_sender(pipe: &mut ControlPipe, size: FrameSize, codec: &str) {
    tokio::time::timeout(Duration::from_secs(3), async {
        let mut previous_frames = None;
        for id in 1.. {
            let request = encode(id, &Request::Diagnostics, Vec::new()).unwrap();
            assert!(pipe.send(&request));
            let packet = pipe.recv().await.unwrap();
            let (reply_id, reply, body) = decode::<Result<Reply, Problem>>(&packet).unwrap();
            assert_eq!(reply_id, id);
            assert!(body.is_empty());
            let Ok(Reply::Diagnostics { media, .. }) = reply else {
                panic!("expected sender diagnostics, got {reply:?}");
            };
            assert_eq!(media.transport_engine, TransportEngine::NativeUdp);
            assert_eq!(media.video_codec.as_deref(), Some(codec));
            assert_eq!(media.frame_size, Some(size));
            assert!(media.video_frames > 0);
            if previous_frames == Some(media.video_frames) {
                return;
            }
            previous_frames = Some(media.video_frames);
            tokio::time::sleep(Duration::from_millis(150)).await;
        }
    })
    .await
    .expect("sender diagnostics should stay available while no new frames are encoded");
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn desktop_connects_with_exactly_the_selected_engine() {
    #[cfg(target_os = "windows")]
    let mut cases = vec![
        (TransportPreference::NativeUdp, "h264"),
        (TransportPreference::NativeUdp, "hevc"),
        (TransportPreference::NativeUdp, "av1"),
    ];
    #[cfg(target_os = "macos")]
    let mut cases = if mac_hardware_available().await {
        vec![
            (TransportPreference::NativeUdp, "h264"),
            (TransportPreference::NativeUdp, "hevc"),
        ]
    } else {
        assert!(
            std::env::var_os("NEXDESK_REQUIRE_NATIVE_TEST").is_none(),
            "VideoToolbox H.264 encode and decode are required"
        );
        eprintln!("VideoToolbox hardware unavailable. Skipping Native UDP loopback.");
        Vec::new()
    };
    if cfg!(feature = "webrtc") {
        cases.extend([
            (TransportPreference::WebRtc, "h264"),
            (TransportPreference::WebRtc, "vp8"),
        ]);
    }
    for (engine, codec) in cases {
        let mut fixture = Fixture::start(codec, &[]);
        if engine == TransportPreference::WebRtc {
            fixture.set_transport(engine);
        }
        let mut session = fixture.attempt(engine).await.unwrap();
        assert!(!session.connection.webrtc_fallback);
        assert!(session.connection.native_fallback_reason.is_none());
        let view = &mut session.connection.view;
        assert_eq!(
            view.engine(),
            match engine {
                TransportPreference::NativeUdp => TransportEngine::NativeUdp,
                TransportPreference::WebRtc => TransportEngine::WebRtc,
            }
        );
        let mut pipes = view.take_pipes().unwrap();
        assert!(
            tokio::time::timeout(Duration::from_secs(8), pipes.control.wait_open())
                .await
                .unwrap()
        );
        assert!(
            pipes
                .control
                .send(&ControlMessage::Action(Action::heartbeat(true)).pack())
        );
        let packet = tokio::time::timeout(Duration::from_secs(5), pipes.control.recv())
            .await
            .unwrap()
            .unwrap();
        assert!(matches!(
            ControlMessage::unpack(&packet),
            Some(ControlMessage::State(_))
        ));
        let frame = tokio::time::timeout(Duration::from_secs(12), view.next_frame())
            .await
            .unwrap()
            .unwrap()
            .unwrap();
        assert!(frame.width > 0 && frame.height > 0);
        let stats = view.stats().await.unwrap();
        assert_eq!(stats.transport_engine, view.engine());
        if view.engine() == TransportEngine::NativeUdp {
            let mime = stats.video_codec.as_deref().unwrap();
            assert!(
                mime == "video/H264"
                    || (codec, mime) == ("hevc", "video/H265")
                    || (codec, mime) == ("av1", "video/AV1")
            );
            println!("Native session requested {codec}, received {mime}");
            assert!(stats.decode_ms.is_some());
            assert!(stats.ice.is_some_and(|path| !path.relayed));
            assert!(
                pipes
                    .control
                    .send(&ControlMessage::Action(Action::heartbeat(false)).pack())
            );
            verify_idle_sender(
                pipes.collaboration.as_mut().unwrap(),
                FrameSize {
                    width: frame.width,
                    height: frame.height,
                },
                mime,
            )
            .await;
        }
    }
}

#[cfg(feature = "webrtc")]
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn receiver_engine_is_exclusive_and_a_saved_change_applies_live() {
    let mut fixture = Fixture::start("h264", &[]);
    assert!(matches!(
        fixture.attempt(TransportPreference::WebRtc).await,
        Err(SessionError::TransportMismatch)
    ));

    fixture.set_transport(TransportPreference::WebRtc);
    #[cfg(target_os = "macos")]
    let can_start_native = mac_hardware_available().await;
    #[cfg(target_os = "windows")]
    let can_start_native = true;
    if can_start_native {
        assert!(matches!(
            fixture.attempt(TransportPreference::NativeUdp).await,
            Err(SessionError::TransportMismatch)
        ));
    }
    let connected = fixture.attempt(TransportPreference::WebRtc).await.unwrap();
    assert_eq!(connected.connection.view.engine(), TransportEngine::WebRtc);
    assert!(!connected.connection.webrtc_fallback);
}

#[cfg(not(feature = "webrtc"))]
#[tokio::test]
async fn controller_reports_webrtc_disabled_before_opening_the_connection() {
    let mut fixture = Fixture::start("h264", &[]);
    assert!(matches!(
        fixture.attempt(TransportPreference::WebRtc).await,
        Err(SessionError::WebRtcUnavailable)
    ));
}

#[cfg(target_os = "macos")]
async fn mac_hardware_available() -> bool {
    use nexdesk_media::{CaptureTarget, Codec, DesktopMediaSettings, HostMedia, MediaConfig};
    let capture = CaptureTarget::Pattern;
    let host = HostMedia::new(MediaConfig {
        capture,
        codec: Codec::H264,
        fps: 60,
        audio_probe: false,
    })
    .unwrap();
    let settings = DesktopMediaSettings {
        capture,
        extended: true,
        audio: false,
        encoding: None,
        start_paused: false,
    };
    let (receive, _) = nexdesk_media::native_decode_capabilities().await;
    receive.contains(&Codec::H264)
        && host
            .native_encode_codecs(&settings, &["h264".to_owned()])
            .await
            .contains(&Codec::H264)
}

#[cfg(target_os = "macos")]
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore = "requires an interactive macOS session with Screen Recording permission"]
async fn macos_real_screen_uses_videotoolbox_native_udp() {
    assert!(mac_hardware_available().await);
    let display = nexdesk_media::capture_sources(CaptureKind::Screen)
        .unwrap()
        .into_iter()
        .next()
        .expect("active ScreenCaptureKit display");
    let mut fixture = Fixture::start("h264", &["--screen", &display.id.to_string()]);
    let mut session = fixture
        .attempt(TransportPreference::NativeUdp)
        .await
        .unwrap();
    let view = &mut session.connection.view;
    assert!(session.connection.native_fallback_reason.is_none());
    assert_eq!(view.engine(), TransportEngine::NativeUdp);
    let mut pipes = view.take_pipes().unwrap();
    let channel = pipes.collaboration.as_mut().unwrap();
    assert!(channel.send(&encode(1, &Request::Diagnostics, Vec::new()).unwrap()));
    let reply = tokio::time::timeout(Duration::from_secs(5), channel.recv())
        .await
        .unwrap()
        .unwrap();
    let (_, reply, _) = decode::<Result<Reply, Problem>>(&reply).unwrap();
    let Ok(Reply::Diagnostics { media, .. }) = reply else {
        panic!("expected sender diagnostics, got {reply:?}");
    };
    assert_eq!(media.transport_engine, TransportEngine::NativeUdp);
    assert_eq!(media.codec_implementation.as_deref(), Some("VideoToolbox"));
    assert_eq!(media.encoded_format.as_deref(), Some("H.264 High"));
    assert_eq!(media.zero_copy, Some(true));
    assert_eq!(media.power_efficient, Some(true));
    assert!(media.frame_size.is_some());
    assert_eq!(
        view.stats().await.unwrap().codec_implementation.as_deref(),
        Some("VideoToolbox")
    );

    let quality = Quality {
        resolution: Some(nexdesk_media::ResolutionLimit::Hd),
        max_mbps: Some(4),
        ..Quality::new(Preset::Auto, 60)
    };
    assert!(channel.send(&encode(2, &Request::Quality { quality }, Vec::new()).unwrap()));
    let reply = tokio::time::timeout(Duration::from_secs(5), channel.recv())
        .await
        .unwrap()
        .unwrap();
    let (_, reply, _) = decode::<Result<Reply, Problem>>(&reply).unwrap();
    assert!(matches!(reply, Ok(Reply::Quality { .. })));
    tokio::time::timeout(Duration::from_secs(7), async {
        loop {
            let frame = view.next_frame().await.unwrap().unwrap();
            let (long, short) = (frame.width.max(frame.height), frame.width.min(frame.height));
            if long <= 1280 && short <= 720 {
                break;
            }
        }
    })
    .await
    .expect("ScreenCaptureKit should apply the live resolution cap");
}

#[cfg(target_os = "windows")]
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn true_color_can_switch_without_reconnecting() {
    let required = std::env::var_os("NEXDESK_REQUIRE_TRUE_COLOR_TEST").is_some();
    if !nexdesk_media::native_decode_capabilities().await.1 {
        assert!(!required, "NVDEC 4:4:4 is required for this run");
        return;
    }
    let Some(screen) = nexdesk_media::capture_sources(CaptureKind::Screen)
        .ok()
        .and_then(|screens| screens.into_iter().next())
    else {
        assert!(!required, "An interactive Windows display is required");
        return;
    };
    let mut fixture = Fixture::start("hevc", &["--screen", &screen.id.to_string()]);
    let ready = fixture.event("ready").await;
    let address = SocketAddr::from((Ipv4Addr::LOCALHOST, ready["port"].as_u64().unwrap() as u16));
    let code = AccessCode::parse(ready["code"].as_str().unwrap().as_bytes()).unwrap();
    let pin = ready["identity"].as_str().unwrap().parse().unwrap();
    let consent = async {
        let offer = fixture.event("request").await;
        fixture.send(json!({"command": "decide", "request": offer["request"], "decision": "view"}));
    };
    let connection = connect_desktop(
        address,
        code,
        Some(pin),
        DesktopRequest {
            input: false,
            resume: None,
            capabilities: Some(Capabilities::CLIPBOARD),
            controller: None,
            force_relay: false,
            system_cursor: false,
            transport_engine: TransportPreference::NativeUdp,
            start_chroma_444: false,
            native_diagnostics: None,
        },
        |_| async { true },
        || {},
    );
    let (connected, ()) = tokio::join!(connection, consent);
    let mut session = connected.unwrap();
    let view = &mut session.connection.view;
    let stats = view.stats().await.unwrap();
    if !stats.chroma_444_available {
        assert!(!required, "The host did not offer NVENC 4:4:4");
        return;
    }
    assert_eq!(view.engine(), TransportEngine::NativeUdp);
    assert!(!stats.chroma_444);
    assert!(
        view.next_frame()
            .await
            .unwrap()
            .unwrap()
            .windows_texture_444()
            .is_none()
    );
    let mut pipes = view.take_pipes().unwrap();
    let channel = pipes.collaboration.as_mut().unwrap();
    assert!(
        pipes
            .control
            .send(&ControlMessage::Action(Action::heartbeat(true)).pack())
    );
    for (id, active) in [(1, true), (2, false), (3, true)] {
        let quality = Quality {
            chroma_444: Some(active),
            ..Quality::new(Preset::Auto, 60)
        };
        assert!(channel.send(&encode(id, &Request::Quality { quality }, Vec::new()).unwrap()));
        let reply = tokio::time::timeout(Duration::from_secs(5), channel.recv())
            .await
            .unwrap()
            .unwrap();
        let (reply_id, reply, body) = decode::<Result<Reply, Problem>>(&reply).unwrap();
        assert_eq!(reply_id, id);
        assert!(body.is_empty());
        assert!(
            matches!(reply, Ok(Reply::Quality { quality }) if quality.chroma_444 == Some(active))
        );
        tokio::time::timeout(Duration::from_secs(6), async {
            loop {
                let frame = view.next_frame().await.unwrap().unwrap();
                let stats = view.stats().await.unwrap();
                if frame.windows_texture_444().is_some() == active && stats.chroma_444 == active {
                    if active {
                        assert_eq!(stats.encoded_format.as_deref(), Some("HEVC 4:4:4"));
                        assert_eq!(stats.codec_implementation.as_deref(), Some("NVIDIA NVDEC"));
                    }
                    break;
                }
            }
        })
        .await
        .unwrap_or_else(|_| panic!("did not reach true color {active}"));
    }
}
