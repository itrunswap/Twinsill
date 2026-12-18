#![cfg(any(target_os = "windows", target_os = "macos"))]

use std::{
    io::{BufRead, BufReader, Write},
    net::{Ipv4Addr, SocketAddr},
    process::{Child, ChildStdin, Command, Stdio},
    time::Duration,
};

use nexdesk_core::TransportPreference;
use nexdesk_files::{BLOCK, Conflict, FileError, FileReply, FileRequest, RelativePath, Stamp};
use nexdesk_media::{CaptureKind, ControlPipe, FrameSize, Preset, Quality, TransportEngine};
use nexdesk_session::{
    ConnectedDesktop, DesktopRequest, FileTransferPeer, SessionError,
    collaboration::{Capabilities, Problem, Reply, Request, decode, encode},
    connect_desktop,
    control::{Action, ActionKind, ControlMessage},
    pairing::{AccessCode, HostIdentity},
    transport::FileSessionIssue,
};
use nexdesk_store::{Store, WorkspacePreferences};
use serde_json::{Value, json};

struct Fixture {
    child: Child,
    input: ChildStdin,
    events: tokio::sync::mpsc::UnboundedReceiver<Value>,
    root: tempfile::TempDir,
    ready: Option<Value>,
    file_transfer_peer: Option<FileTransferPeer>,
    system_cursor: bool,
}

impl Fixture {
    fn start(codec: &str, capture: &[&str]) -> Self {
        let root = tempfile::tempdir().unwrap();
        let agent = std::env::var_os("NEXDESK_TRANSPORT_TEST_AGENT")
            .unwrap_or_else(|| env!("CARGO_BIN_EXE_twinsill-agent").into());
        let mut child = Command::new(agent)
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
            file_transfer_peer: None,
            system_cursor: false,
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

    async fn verify_startup(&mut self, engine: TransportPreference, video: bool) {
        let mut phases = Vec::new();
        let mut elapsed = 0;
        let mut request = None;
        tokio::time::timeout(Duration::from_secs(5), async {
            while let Some(event) = self.events.recv().await {
                let name = event["event"].as_str();
                if !matches!(name, Some("session_stage" | "starting" | "active")) {
                    continue;
                }
                assert_eq!(event["video_enabled"], video);
                let id = event["request"].as_u64().unwrap();
                assert_eq!(*request.get_or_insert(id), id);
                if name == Some("session_stage") {
                    assert_eq!(event["engine"], json!(engine));
                    // Only the six allowlisted fields. No peer, path, or raw error.
                    assert_eq!(event.as_object().unwrap().len(), 6);
                    let ms = event["elapsed_ms"].as_u64().unwrap();
                    assert!(ms >= elapsed);
                    elapsed = ms;
                    phases.push(event["stage"].as_str().unwrap().to_owned());
                    if event["stage"] == "control_ready" {
                        break;
                    }
                } else {
                    phases.push(name.unwrap().to_owned());
                }
            }
        })
        .await
        .unwrap();
        assert_eq!(phases.first().map(String::as_str), Some("approved"));
        assert!(
            phases.ends_with(&["active".into(), "control_ready".into()]),
            "{phases:?}"
        );
        let index = |name| phases.iter().position(|phase| phase == name);
        let starting = index("starting").unwrap();
        let active = index("active").unwrap();
        assert!(starting < active);
        let native_video = engine == TransportPreference::NativeUdp && video;
        assert_eq!(index("first_frame_confirmed").is_some(), native_video);
        assert_eq!(index("first_frame_wait").is_some(), native_video);
        assert_eq!(index("capture_start").is_some(), video);
        assert_eq!(index("control_wait").is_some(), !native_video);
        if engine == TransportPreference::NativeUdp {
            let route = index("route_direct").unwrap();
            assert!(starting < route && route < active);
            if video {
                let confirmed = index("first_frame_confirmed").unwrap();
                assert!(route < index("capture_start").unwrap());
                assert!(index("first_frame_wait").unwrap() < confirmed && confirmed < active);
            }
        }
        if self.system_cursor && video {
            assert!(index("cursor_init").unwrap() < index("capture_start").unwrap());
            assert_ne!(
                index("cursor_separate").is_some(),
                index("cursor_embedded").is_some()
            );
        } else {
            assert!(!phases.iter().any(|p| p.starts_with("cursor_")));
        }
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
        self.attempt_with_decode(engine, true).await
    }

    async fn attempt_with_decode(
        &mut self,
        engine: TransportPreference,
        prefer_hardware_decode: bool,
    ) -> Result<ConnectedDesktop, SessionError> {
        self.attempt_session(engine, prefer_hardware_decode, true)
            .await
    }

    async fn attempt_session(
        &mut self,
        engine: TransportPreference,
        prefer_hardware_decode: bool,
        video_enabled: bool,
    ) -> Result<ConnectedDesktop, SessionError> {
        self.attempt_with_delivery(engine, prefer_hardware_decode, video_enabled, &[])
            .await
    }

    async fn attempt_with_delivery(
        &mut self,
        engine: TransportPreference,
        prefer_hardware_decode: bool,
        video_enabled: bool,
        delivery: &[(String, Option<u64>)],
    ) -> Result<ConnectedDesktop, SessionError> {
        let (address, code, pin) = self.credentials().await;
        let file_transfer_peer = self.file_transfer_peer.clone();
        let system_cursor = video_enabled && self.system_cursor;
        let capabilities = if video_enabled {
            Capabilities::CLIPBOARD
        } else if !delivery.is_empty() {
            Capabilities::FILE_DROP
        } else {
            Capabilities::FILE_READ.with(Capabilities::FILE_WRITE)
        };
        let consent = async {
            let offer = self.event("request").await;
            assert_eq!(offer["request_input"], false);
            assert_eq!(offer["video_enabled"], video_enabled);
            if !delivery.is_empty() {
                assert_eq!(offer["capabilities"], Capabilities::FILE_DROP.bits());
                assert_eq!(offer["delivery"], json!(delivery));
                assert_eq!(offer["inbox"], json!(self.root.path().join("inbox")));
            }
            self.send(
                json!({"command": "decide", "request": offer["request"], "decision": "view", "capabilities": capabilities}),
            );
        };
        let connection = connect_desktop(
            address,
            code,
            Some(pin),
            DesktopRequest {
                file_parent: None,
                input: false,
                resume: None,
                capabilities: Some(capabilities),
                controller: None,
                force_relay: false,
                system_cursor,
                transport_engine: engine,
                prefer_hardware_decode,
                start_chroma_444: false,
                native_diagnostics: None,
                file_transfer_peer: file_transfer_peer.as_ref(),
                delivery,
                video_enabled,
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

    async fn credentials(&mut self) -> (SocketAddr, AccessCode, HostIdentity) {
        if self.ready.is_none() {
            self.ready = Some(self.event("ready").await);
        }
        let ready = self.ready.as_ref().unwrap();
        (
            SocketAddr::from((Ipv4Addr::LOCALHOST, ready["port"].as_u64().unwrap() as u16)),
            AccessCode::parse(ready["code"].as_str().unwrap().as_bytes()).unwrap(),
            ready["identity"].as_str().unwrap().parse().unwrap(),
        )
    }

    fn send(&mut self, command: Value) {
        writeln!(self.input, "{command}").unwrap();
        self.input.flush().unwrap();
    }
}

async fn file_only_session(engine: TransportPreference) {
    let share = tempfile::tempdir().unwrap();
    let from = share.path().join("sample.txt");
    let to = share.path().join("renamed.txt");
    std::fs::write(&from, b"files without capture").unwrap();
    let mut fixture = Fixture::start(
        "h264",
        &[
            "--screen",
            "4294967295",
            "--share-root",
            share.path().to_str().unwrap(),
        ],
    );
    fixture.set_transport(engine);
    let mut session = fixture.attempt_session(engine, true, false).await.unwrap();
    assert!(!session.connection.video_enabled);
    assert!(session.file_ops_v2);
    assert!(session.file_changes);
    let view = &mut session.connection.view;
    assert!(view.next_frame().await.unwrap().is_none());
    let mut pipes = view.take_pipes().unwrap();
    assert!(pipes.pointer.is_none() && pipes.collaboration.is_some());
    let files = pipes.files.as_mut().unwrap();
    let ready = async { tokio::join!(pipes.control.wait_open(), files.wait_open()) };
    assert_eq!(
        tokio::time::timeout(Duration::from_secs(6), ready)
            .await
            .unwrap(),
        (true, true)
    );
    assert!(
        pipes
            .control
            .send(&ControlMessage::Action(Action::heartbeat(false)).pack())
    );
    let exchanges = [
        FileRequest::List {
            path: RelativePath::default(),
            after: None,
        },
        FileRequest::Rename {
            from: RelativePath(vec!["sample.txt".into()]),
            to: RelativePath(vec!["renamed.txt".into()]),
        },
        FileRequest::Stat {
            path: RelativePath(vec!["renamed.txt".into()]),
        },
        FileRequest::Delete {
            path: RelativePath(vec!["renamed.txt".into()]),
        },
    ];
    fixture.verify_startup(engine, false).await;
    for (index, request) in exchanges.into_iter().enumerate() {
        let id = (index + 1) as u64;
        assert!(files.send(&encode(id, &request, Vec::new()).unwrap()));
        let packet = tokio::time::timeout(Duration::from_secs(5), files.recv())
            .await
            .unwrap()
            .unwrap();
        let (received, reply, body) = decode::<Result<FileReply, FileError>>(&packet).unwrap();
        assert_eq!(received, id);
        assert!(body.is_empty());
        match (index, reply.unwrap()) {
            (0, FileReply::Page { page }) => {
                assert!(page.management);
                assert_eq!(page.entries[0].name, "sample.txt");
            }
            (1, FileReply::Renamed) => {
                assert!(!from.exists());
                assert_eq!(std::fs::read(&to).unwrap(), b"files without capture");
            }
            (2, FileReply::Stat { entry }) => {
                assert_eq!(entry.name, "renamed.txt");
                assert_eq!(entry.size, b"files without capture".len() as u64);
            }
            (3, FileReply::Deleted) => assert!(!to.exists()),
            _ => panic!("unexpected file response"),
        }
    }
    // Exercise the actual negotiated channel, including NMP fragmentation
    // and reassembly. The WebRTC path must stay inside the old envelope.
    let native = engine == TransportPreference::NativeUdp;
    let block_size = if native {
        nexdesk_files::NATIVE_BLOCK
    } else {
        BLOCK
    };
    assert_eq!(session.file_block_size, block_size);
    let data: Vec<u8> = (0..block_size).map(|n| (n % 251) as u8).collect();
    std::fs::write(&from, &data).unwrap();
    let (reply, _) = exchange_file(
        files,
        5,
        FileRequest::ReadOpen {
            path: RelativePath(vec!["sample.txt".into()]),
            expected: None,
        },
        Vec::new(),
    )
    .await;
    let Ok(FileReply::Source { stamp }) = reply else {
        panic!("expected source stamp")
    };
    let packet = encode(6, &FileRequest::ReadBlock { offset: 0 }, Vec::new()).unwrap();
    assert!(files.send_wait(&packet).await);
    let packet = tokio::time::timeout(Duration::from_secs(5), files.recv())
        .await
        .unwrap()
        .unwrap();
    let unpack = if native {
        nexdesk_session::envelope::decode_native_file::<Result<FileReply, FileError>>
    } else {
        decode::<Result<FileReply, FileError>>
    };
    let (id, reply, body) = unpack(&packet).unwrap();
    assert_eq!(id, 6);
    assert!(matches!(reply, Ok(FileReply::Block { offset: 0 })));
    assert_eq!(body, data);
    let (reply, _) = exchange_file(
        files,
        7,
        FileRequest::WriteOpen {
            id: 7,
            path: RelativePath(vec!["renamed.txt".into()]),
            stamp,
            conflict: Conflict::Skip,
        },
        Vec::new(),
    )
    .await;
    assert!(matches!(reply, Ok(FileReply::Destination { .. })));
    let request = FileRequest::WriteBlock { id: 7, offset: 0 };
    let packet = if native {
        nexdesk_session::envelope::encode_native_file(8, &request, body)
    } else {
        encode(8, &request, body)
    }
    .unwrap();
    assert!(files.send_wait(&packet).await);
    let reply = tokio::time::timeout(Duration::from_secs(5), files.recv())
        .await
        .unwrap()
        .unwrap();
    assert!(
        matches!(unpack(&reply), Some((8, Ok(FileReply::Written { offset }), _)) if offset == block_size as u64)
    );
    let (reply, _) = exchange_file(files, 9, FileRequest::Commit { id: 7 }, Vec::new()).await;
    assert!(matches!(reply, Ok(FileReply::Complete { .. })));
    assert_eq!(std::fs::read(&to).unwrap(), data);
    assert!(view.stats().await.unwrap().video_codec.is_none());
    let _ = pipes.control.send(
        &ControlMessage::Action(Action::simple(nexdesk_session::control::ActionKind::Close)).pack(),
    );
    view.close_native().await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn file_only_native_session_does_not_require_a_display() {
    file_only_session(TransportPreference::NativeUdp).await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn offline_inbox_does_not_block_disabling_the_manager() {
    let mut fixture = Fixture::start("h264", &["--managed"]);
    assert_eq!(fixture.event("ready").await["managed"], true);
    let store = Store::open_in(fixture.root.path()).unwrap();
    let mut settings = nexdesk_store::DesktopPreferences {
        download_root: fixture
            .root
            .path()
            .join("offline")
            .to_string_lossy()
            .into_owned(),
        file_access_scope: nexdesk_files::FileAccessScope::FullSystem,
        id_receive_disabled: true,
        lan_allowed: false,
        ..Default::default()
    };
    store.save_desktop_preferences(settings.clone()).unwrap();
    settings.permissions.allowed_capabilities = Capabilities::FILE_DROP;
    fixture.send(json!({
        "command": "apply_settings",
        "config": {
            "request": 1, "save": true, "default_directory": "", "source": "",
            "settings": settings,
        }
    }));
    let result = fixture.event("settings_result").await;
    assert!(result["error"].is_null(), "{result}");
    let saved = store.desktop_preferences().unwrap();
    assert_eq!(
        saved.permissions.allowed_capabilities,
        Capabilities::FILE_DROP
    );
    assert_eq!(saved.download_root, settings.download_root);
    assert!(!fixture.root.path().join("offline").exists());
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn password_file_session_without_a_display_creates_but_cannot_mutate() {
    password_file_session(json!({"allow_file_changes": false}), false).await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn password_file_session_allows_renaming_by_default() {
    password_file_session(json!({}), true).await;
}

async fn password_file_session(permissions: serde_json::Value, changes: bool) {
    let share = tempfile::tempdir().unwrap();
    std::fs::write(share.path().join("kept.txt"), b"keep").unwrap();
    let engine = TransportPreference::NativeUdp;
    let mut fixture = Fixture::start("h264", &["--managed"]);
    let mut ready = fixture.event("ready").await;
    let address = std::net::TcpListener::bind((Ipv4Addr::LOCALHOST, 0))
        .unwrap()
        .local_addr()
        .unwrap();
    fixture.send(json!({
        "command": "apply_settings",
        "config": {
            "request": 1, "save": false, "default_directory": "", "source": "",
            "lan_address": address.ip().to_string(),
            "settings": {
                "port": address.port(), "transport_engine": engine,
                "lan_discovery_disabled": true, "id_receive_disabled": true,
                "approval_policy":"password_access", "file_access_scope":"share_root", "share_root":share.path(),
                "permissions": permissions
            }
        }
    }));
    let settings = fixture.event("settings_result").await;
    assert_eq!(settings["endpoint"], address.to_string(), "{settings}");
    ready["port"] = json!(address.port());
    fixture.ready = Some(ready);
    fixture.set_transport(engine);

    let (address, code, pin) = fixture.credentials().await;
    let files = Capabilities::FILE_READ.with(Capabilities::FILE_WRITE);
    let request = connect_desktop(
        address,
        code,
        Some(pin),
        DesktopRequest {
            file_parent: None,
            input: false,
            resume: None,
            capabilities: Some(files),
            controller: None,
            force_relay: false,
            system_cursor: false,
            transport_engine: engine,
            prefer_hardware_decode: true,
            start_chroma_444: false,
            native_diagnostics: None,
            file_transfer_peer: None,
            delivery: &[],
            video_enabled: false,
        },
        |_| async { true },
        || {},
    );
    // No request/decide exchange is performed here.
    let mut session = tokio::time::timeout(Duration::from_secs(12), request)
        .await
        .unwrap()
        .unwrap();
    assert!(!session.connection.video_enabled);
    assert_eq!(session.file_changes, changes);
    assert_eq!(session.capabilities, Some(files));
    let mut pipes = session.connection.view.take_pipes().unwrap();
    let pipe = pipes.files.as_mut().unwrap();
    assert_eq!(
        tokio::join!(pipe.wait_open(), pipes.control.wait_open()),
        (true, true)
    );
    assert!(
        pipes
            .control
            .send(&ControlMessage::Action(Action::heartbeat(false)).pack())
    );
    let path = RelativePath(vec!["kept.txt".into()]);
    if changes {
        let rename = FileRequest::Rename {
            from: path,
            to: RelativePath(vec!["moved.txt".into()]),
        };
        let (reply, _) = exchange_file(pipe, 1, rename, vec![]).await;
        assert!(reply.is_ok(), "{reply:?}");
        assert_eq!(
            std::fs::read(share.path().join("moved.txt")).unwrap(),
            b"keep"
        );
        session.connection.view.close_native().await;
        return;
    }
    for (i, operation) in [
        FileRequest::Rename {
            from: path.clone(),
            to: RelativePath(vec!["moved.txt".into()]),
        },
        FileRequest::Delete { path: path.clone() },
        FileRequest::Directory {
            id: 1,
            path: path.clone(),
            conflict: Conflict::Replace,
        },
        FileRequest::WriteOpen {
            id: 2,
            path: path.clone(),
            stamp: Stamp {
                size: 1,
                sha256: [0; 32],
            },
            conflict: Conflict::Replace,
        },
    ]
    .into_iter()
    .enumerate()
    {
        let (reply, _) = exchange_file(pipe, i as u64 + 1, operation, vec![]).await;
        assert!(matches!(reply, Err(FileError::Denied)), "{reply:?}");
    }
    let (created, _) = exchange_file(
        pipe,
        5,
        FileRequest::Directory {
            id: 3,
            path: RelativePath(vec!["output".into()]),
            conflict: Conflict::KeepBoth,
        },
        vec![],
    )
    .await;
    assert!(
        matches!(created, Ok(FileReply::Directory { .. })),
        "{created:?}"
    );
    assert!(share.path().join("output").is_dir());
    assert_eq!(
        std::fs::read(share.path().join("kept.txt")).unwrap(),
        b"keep"
    );
    session.connection.view.close_native().await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn managed_empty_share_requires_informed_approval_and_stops_independently() {
    let engine = TransportPreference::NativeUdp;
    let mut fixture = Fixture::start("h264", &["--managed"]);
    let mut ready = fixture.event("ready").await;
    let address = std::net::TcpListener::bind((Ipv4Addr::LOCALHOST, 0))
        .unwrap()
        .local_addr()
        .unwrap();
    fixture.send(json!({
        "command": "apply_settings",
        "config": {
            "request": 1, "save": false, "default_directory": "", "source": "",
            "lan_address": address.ip().to_string(),
            "settings": {
                "port": address.port(), "transport_engine": engine,
                "lan_discovery_disabled": true, "id_receive_disabled": true,
                "file_access_scope": "ask_each_time", "share_root": ""
            }
        }
    }));
    let settings = fixture.event("settings_result").await;
    assert_eq!(settings["endpoint"], address.to_string(), "{settings}");
    ready["port"] = json!(address.port());
    fixture.ready = Some(ready);
    fixture.set_transport(engine);

    // An old host UI doesn't acknowledge the new per-session scope.
    assert!(matches!(
        fixture.attempt_session(engine, true, false).await,
        Err(SessionError::Files(FileSessionIssue::Declined))
    ));
    let (address, code, pin) = fixture.credentials().await;
    let files = Capabilities::FILE_READ.with(Capabilities::FILE_WRITE);
    let request = connect_desktop(
        address,
        code,
        Some(pin),
        DesktopRequest {
            file_parent: None,
            input: false,
            resume: None,
            capabilities: Some(files),
            controller: None,
            force_relay: false,
            system_cursor: false,
            transport_engine: engine,
            prefer_hardware_decode: true,
            start_chroma_444: false,
            native_diagnostics: None,
            file_transfer_peer: None,
            delivery: &[],
            video_enabled: false,
        },
        |_| async { true },
        || {},
    );
    let grant = async {
        let offer = fixture.event("request").await;
        assert_eq!(offer["ask_file_access"], true);
        assert_eq!(offer["share"], "");
        assert_eq!(offer["can_remember_files"], false);
        assert_eq!(offer["capabilities"], files.bits());
        fixture.send(json!({
            "command": "decide", "request": offer["request"], "decision": "view",
            "confirm_file_access": true, "capabilities": Capabilities::FILE_READ,
        }));
        offer["request"].clone()
    };
    let (session, id) = tokio::join!(request, grant);
    let mut session = session.unwrap();
    assert_eq!(session.capabilities, Some(Capabilities::FILE_READ));
    let mut pipes = session.connection.view.take_pipes().unwrap();
    let pipe = pipes.files.as_mut().unwrap();
    assert_eq!(
        tokio::join!(pipe.wait_open(), pipes.control.wait_open()),
        (true, true)
    );
    assert!(
        pipes
            .control
            .send(&ControlMessage::Action(Action::heartbeat(false)).pack())
    );
    let active = fixture.event("active").await;
    assert_eq!(active["request"], id);
    assert_eq!(active["capabilities"], Capabilities::FILE_READ.bits());
    assert_eq!(active["share"], "");
    let (page, _) = exchange_file(
        pipe,
        1,
        FileRequest::List {
            path: RelativePath::default(),
            after: None,
        },
        vec![],
    )
    .await;
    let Ok(FileReply::Page { page }) = page else {
        panic!("missing virtual root")
    };
    assert_eq!(page.scope, Some(nexdesk_files::FileAccessScope::FullSystem));
    assert!(!page.mount_paths.is_empty());
    // Only synthetic paths. No real file or folder is modified by this test.
    let path = RelativePath(vec!["nonexistent-volume".into(), "test.txt".into()]);
    for (index, operation) in [
        FileRequest::Directory {
            id: 1,
            path: path.clone(),
            conflict: Conflict::KeepBoth,
        },
        FileRequest::Rename {
            from: path.clone(),
            to: path.clone(),
        },
        FileRequest::WriteOpen {
            id: 2,
            path: path.clone(),
            stamp: Stamp {
                size: 1,
                sha256: [0; 32],
            },
            conflict: Conflict::Replace,
        },
        FileRequest::WriteBlock { id: 2, offset: 0 },
        FileRequest::Commit { id: 2 },
        FileRequest::Delete { path },
    ]
    .into_iter()
    .enumerate()
    {
        let (reply, _) = exchange_file(pipe, 2 + index as u64, operation, vec![]).await;
        assert!(matches!(reply, Err(FileError::Denied)), "{reply:?}");
    }
    fixture.send(json!({"command":"stop_file_access", "session":id}));
    assert_eq!(fixture.event("ended").await["request"], id);
    session.connection.view.close_native().await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn file_drop_native_uses_approved_inbox_and_manifest_without_a_share() {
    let engine = TransportPreference::NativeUdp;
    let mut fixture = Fixture::start("h264", &["--managed"]);
    let inbox = fixture.root.path().join("inbox");
    std::fs::create_dir(&inbox).unwrap();
    std::fs::write(inbox.join("sample.txt"), b"keep me").unwrap();
    let mut ready = fixture.event("ready").await;
    assert_eq!(ready["managed"], true);
    let address = std::net::TcpListener::bind((Ipv4Addr::LOCALHOST, 0))
        .unwrap()
        .local_addr()
        .unwrap();
    fixture.send(json!({
        "command": "apply_settings",
        "config": {
            "request": 1, "save": false, "default_directory": "", "source": "",
            "lan_address": address.ip().to_string(),
            "settings": {
                "port": address.port(), "transport_engine": engine,
                "lan_discovery_disabled": true, "id_receive_disabled": true,
                "download_root": inbox, "share_root": ""
            }
        }
    }));
    let settings = fixture.event("settings_result").await;
    assert_eq!(settings["endpoint"], address.to_string(), "{settings}");
    assert_eq!(settings["settings"]["share_root"], "");
    ready["port"] = json!(address.port());
    fixture.ready = Some(ready);
    fixture.set_transport(engine);

    let data = b"new contents";
    let size = data.len() as u64;
    let delivery = [
        ("sample.txt".to_owned(), Some(size)),
        ("photos".to_owned(), None),
    ];
    let mut connected = fixture
        .attempt_with_delivery(engine, true, false, &delivery)
        .await
        .unwrap();
    assert_eq!(connected.capabilities, Some(Capabilities::FILE_DROP));
    let mut pipes = connected.connection.view.take_pipes().unwrap();
    let files = pipes.files.as_mut().unwrap();
    assert_eq!(
        tokio::join!(files.wait_open(), pipes.control.wait_open()),
        (true, true)
    );
    assert!(
        pipes
            .control
            .send(&ControlMessage::Action(Action::heartbeat(false)).pack())
    );
    let path = RelativePath(vec!["sample.txt".into()]);
    let open = |name: &str, size, conflict| FileRequest::WriteOpen {
        id: 10,
        path: RelativePath(vec![name.into()]),
        stamp: Stamp {
            size,
            sha256: ring::digest::digest(&ring::digest::SHA256, data)
                .as_ref()
                .try_into()
                .unwrap(),
        },
        conflict,
    };
    for (index, request) in [
        FileRequest::List {
            path: RelativePath(vec![]),
            after: None,
        },
        FileRequest::Stat { path: path.clone() },
        FileRequest::Delete { path },
        open("sample.txt", size, Conflict::Replace),
        open("other.txt", size, Conflict::KeepBoth),
        open("sample.txt", size + 1, Conflict::KeepBoth),
    ]
    .into_iter()
    .enumerate()
    {
        let (result, _) = exchange_file(files, index as u64 + 1, request, Vec::new()).await;
        assert!(matches!(result, Err(FileError::Denied)), "{result:?}");
    }
    let (opened, _) = exchange_file(
        files,
        7,
        open("sample.txt", size, Conflict::KeepBoth),
        Vec::new(),
    )
    .await;
    assert!(
        matches!(opened, Ok(FileReply::Destination { .. })),
        "{opened:?}"
    );
    let (written, _) = exchange_file(
        files,
        8,
        FileRequest::WriteBlock { id: 10, offset: 0 },
        data.to_vec(),
    )
    .await;
    assert!(matches!(written, Ok(FileReply::Written { offset }) if offset == size));
    let (complete, _) = exchange_file(files, 9, FileRequest::Commit { id: 10 }, Vec::new()).await;
    let Ok(FileReply::Complete { name: Some(name) }) = complete else {
        panic!("expected a published upload, got {complete:?}");
    };
    assert_ne!(name, "sample.txt");
    assert_eq!(std::fs::read(inbox.join(name)).unwrap(), data);
    assert_eq!(std::fs::read(inbox.join("sample.txt")).unwrap(), b"keep me");
    let create = FileRequest::Directory {
        id: 11,
        path: RelativePath(vec!["photos".into()]),
        conflict: Conflict::KeepBoth,
    };
    let (created, _) = exchange_file(files, 10, create, Vec::new()).await;
    assert!(
        matches!(created, Ok(FileReply::Directory { name: Some(ref name) }) if name == "photos")
    );
    assert!(inbox.join("photos").is_dir());
    assert_eq!(std::fs::read_dir(&inbox).unwrap().count(), 3);
    connected.connection.view.close_native().await;
}

async fn exchange_file(
    files: &mut ControlPipe,
    id: u64,
    request: FileRequest,
    body: Vec<u8>,
) -> (Result<FileReply, FileError>, Vec<u8>) {
    let packet = encode(id, &request, body).unwrap();
    assert!(files.send_wait(&packet).await);
    let packet = tokio::time::timeout(Duration::from_secs(5), files.recv())
        .await
        .unwrap()
        .unwrap();
    let (received, result, bytes) = decode::<Result<FileReply, FileError>>(&packet).unwrap();
    assert_eq!(received, id);
    (result, bytes)
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn host_file_notices_report_progress_and_abort_without_disconnecting() {
    host_file_notice_session(TransportPreference::NativeUdp).await;
}

#[cfg(feature = "webrtc")]
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn host_file_notices_work_over_webrtc() {
    host_file_notice_session(TransportPreference::WebRtc).await;
}

async fn host_file_notice_session(engine: TransportPreference) {
    let share = tempfile::tempdir().unwrap();
    let example = share.path().join("sample.txt");
    std::fs::write(&example, b"export this").unwrap();
    let mut fixture = Fixture::start(
        "h264",
        &[
            "--screen",
            "4294967295",
            "--share-root",
            share.path().to_str().unwrap(),
        ],
    );
    fixture.file_transfer_peer = Some(FileTransferPeer::new("Workstation", "817715272"));
    fixture.set_transport(engine);
    let mut connected = fixture.attempt_session(engine, true, false).await.unwrap();
    let session = fixture.event("active").await["request"].as_u64().unwrap();
    let view = &mut connected.connection.view;
    let mut pipes = view.take_pipes().unwrap();
    let files = pipes.files.as_mut().unwrap();
    assert!(
        tokio::time::timeout(Duration::from_secs(6), files.wait_open())
            .await
            .unwrap()
    );
    assert!(
        tokio::time::timeout(Duration::from_secs(6), pipes.control.wait_open())
            .await
            .unwrap()
    );
    assert!(
        pipes
            .control
            .send(&ControlMessage::Action(Action::heartbeat(false)).pack())
    );

    let path = RelativePath(vec!["report.zip".into()]);
    let data = vec![73; BLOCK + 11];
    let stamp = Stamp {
        size: data.len() as u64,
        sha256: ring::digest::digest(&ring::digest::SHA256, &data)
            .as_ref()
            .try_into()
            .unwrap(),
    };
    let open = |id| FileRequest::WriteOpen {
        id,
        path: path.clone(),
        stamp: stamp.clone(),
        conflict: Conflict::KeepBoth,
    };
    let (opened, _) = exchange_file(files, 1, open(10), Vec::new()).await;
    assert!(matches!(opened, Ok(FileReply::Destination { .. })));
    let notice = fixture.event("file_transfer_activity").await;
    assert_eq!(notice["session"], session);
    assert_eq!(notice["transfer"], 10);
    assert_eq!(notice["direction"], "incoming");
    assert_eq!(notice["phase"], "open");
    assert_eq!(notice["peer"], "Workstation");
    assert_eq!(notice["peer_code"], "817715272");
    assert_eq!(
        notice["host_path"],
        share.path().join("report.zip").to_str().unwrap()
    );
    assert_eq!(notice["size"], data.len());

    tokio::time::sleep(Duration::from_millis(220)).await;
    let (written, _) = exchange_file(
        files,
        2,
        FileRequest::WriteBlock { id: 10, offset: 0 },
        data[..BLOCK].to_vec(),
    )
    .await;
    assert!(matches!(written, Ok(FileReply::Written { offset }) if offset == BLOCK as u64));
    let progress = fixture.event("file_transfer_activity").await;
    assert_eq!(progress["phase"], "progress");
    assert_eq!(progress["bytes"], BLOCK);
    fixture.send(json!({"command": "abort_file_transfer", "session": session}));
    let canceled = fixture.event("file_transfer_activity").await;
    assert_eq!(canceled["phase"], "canceled");
    assert_eq!(canceled["transfer"], 10);
    assert_eq!(std::fs::read_dir(share.path()).unwrap().count(), 1);
    let (replayed, _) = exchange_file(files, 3, open(10), Vec::new()).await;
    assert!(matches!(replayed, Err(FileError::Canceled)));

    let upload = share.path().join("report.zip");
    std::fs::write(&upload, b"existing").unwrap();
    let (opened, _) = exchange_file(files, 4, open(11), Vec::new()).await;
    assert!(matches!(opened, Ok(FileReply::Destination { .. })));
    for (index, block) in data.chunks(BLOCK).enumerate() {
        let (written, _) = exchange_file(
            files,
            5 + index as u64,
            FileRequest::WriteBlock {
                id: 11,
                offset: (index * BLOCK) as u64,
            },
            block.to_vec(),
        )
        .await;
        assert!(matches!(written, Ok(FileReply::Written { .. })));
    }
    let (complete, _) = exchange_file(files, 7, FileRequest::Commit { id: 11 }, Vec::new()).await;
    let Ok(FileReply::Complete { name: Some(name) }) = complete else {
        panic!("expected a published upload");
    };
    assert_ne!(name, "report.zip");
    assert_eq!(std::fs::read(share.path().join(&name)).unwrap(), data);
    assert_eq!(
        fixture.event("file_transfer_activity").await["phase"],
        "open"
    );
    let completed = loop {
        let event = fixture.event("file_transfer_activity").await;
        if event["phase"] != "progress" {
            break event;
        }
    };
    assert_eq!(completed["phase"], "complete");
    assert_eq!(completed["file_name"], name);
    assert_eq!(completed["host_directory"], share.path().to_str().unwrap());
    assert_eq!(
        completed["host_path"],
        share.path().join(name).to_str().unwrap()
    );

    let (source, _) = exchange_file(
        files,
        8,
        FileRequest::ReadOpen {
            path: RelativePath(vec!["sample.txt".into()]),
            expected: None,
        },
        Vec::new(),
    )
    .await;
    assert!(matches!(source, Ok(FileReply::Source { .. })));
    let reading = fixture.event("file_transfer_activity").await;
    assert_eq!(reading["phase"], "open");
    assert_eq!(reading["direction"], "outgoing");
    let (reply, block) =
        exchange_file(files, 9, FileRequest::ReadBlock { offset: 0 }, Vec::new()).await;
    assert!(matches!(reply, Ok(FileReply::Block { .. })));
    assert_eq!(block, b"export this");
    let sent = fixture.event("file_transfer_activity").await;
    assert_eq!(sent["phase"], "complete");
    assert_eq!(sent["direction"], "outgoing");
    view.close_native().await;
}

#[cfg(feature = "webrtc")]
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn file_only_webrtc_session_does_not_require_a_display() {
    file_only_session(TransportPreference::WebRtc).await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn file_requests_report_an_unavailable_share_before_prompting() {
    for engine in [
        TransportPreference::NativeUdp,
        #[cfg(feature = "webrtc")]
        TransportPreference::WebRtc,
    ] {
        let mut fixture = Fixture::start("h264", &[]);
        fixture.set_transport(engine);
        let result = fixture.attempt_session(engine, true, false).await;
        assert!(matches!(
            result,
            Err(SessionError::Files(FileSessionIssue::ShareUnavailable))
        ));
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn native_desktop_and_companion_files_have_independent_lifetimes() {
    #[cfg(target_os = "macos")]
    if !mac_hardware_available().await {
        assert!(std::env::var_os("NEXDESK_REQUIRE_NATIVE_TEST").is_none());
        return;
    }
    let share = tempfile::tempdir().unwrap();
    std::fs::write(share.path().join("sample.txt"), b"sample").unwrap();
    let mut fixture = Fixture::start("h264", &["--share-root", share.path().to_str().unwrap()]);
    let engine = TransportPreference::NativeUdp;
    fixture.set_transport(engine);
    let (address, code, pin) = fixture.credentials().await;
    let capabilities = Capabilities::FILE_READ;
    let dial = |video_enabled| {
        connect_desktop(
            address,
            code.clone(),
            Some(pin),
            DesktopRequest {
                file_parent: None,
                input: false,
                resume: None,
                capabilities: Some(capabilities),
                controller: None,
                force_relay: false,
                system_cursor: false,
                transport_engine: engine,
                prefer_hardware_decode: true,
                start_chroma_444: false,
                native_diagnostics: None,
                file_transfer_peer: None,
                delivery: &[],
                video_enabled,
            },
            |_| async { true },
            || {},
        )
    };
    let approval = async {
        let offer = fixture.event("request").await;
        assert_eq!(offer["video_enabled"], true);
        fixture.send(json!({"command":"decide", "request":offer["request"], "decision":"view", "capabilities":capabilities}));
    };
    let (desktop, ()) = tokio::join!(dial(true), approval);
    let mut desktop = desktop.unwrap();
    let mut desktop_pipes = desktop.connection.view.take_pipes().unwrap();
    let diagnostics = desktop_pipes.collaboration.as_mut().unwrap();
    let (control, rpc) = tokio::join!(desktop_pipes.control.wait_open(), diagnostics.wait_open());
    assert!(control && rpc);
    assert!(
        desktop_pipes
            .control
            .send(&ControlMessage::Action(Action::heartbeat(true)).pack())
    );
    desktop_diagnostics(diagnostics, 1).await;

    // Only the desktop was approved. Both separate file sessions must connect
    // within the shorter timeout without another IPC decision.
    let (first, second) = tokio::time::timeout(Duration::from_secs(7), async {
        tokio::join!(dial(false), dial(false))
    })
    .await
    .unwrap();
    let mut first = first.unwrap();
    let mut second = second.unwrap();
    let mut first_pipes = first.connection.view.take_pipes().unwrap();
    let mut second_pipes = second.connection.view.take_pipes().unwrap();
    for pipes in [&mut first_pipes, &mut second_pipes] {
        let files = pipes.files.as_mut().unwrap();
        let (control, files_ready) = tokio::join!(pipes.control.wait_open(), files.wait_open());
        assert!(control && files_ready);
        assert!(
            pipes
                .control
                .send(&ControlMessage::Action(Action::heartbeat(false)).pack())
        );
        list_shared_sample(files, 1).await;
    }

    assert!(
        first_pipes
            .control
            .send(&ControlMessage::Action(Action::simple(ActionKind::Close)).pack())
    );
    fixture.event("ended").await;
    first.connection.view.close_native().await;
    desktop_diagnostics(diagnostics, 2).await;
    assert!(
        desktop_pipes
            .control
            .send(&ControlMessage::Action(Action::simple(ActionKind::Close)).pack())
    );
    fixture.event("ended").await;
    desktop.connection.view.close_native().await;

    list_shared_sample(second_pipes.files.as_mut().unwrap(), 2).await;
    second.connection.view.close_native().await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn declined_companion_does_not_interrupt_desktop_or_prevent_retry() {
    #[cfg(target_os = "macos")]
    if !mac_hardware_available().await {
        assert!(std::env::var_os("NEXDESK_REQUIRE_NATIVE_TEST").is_none());
        return;
    }
    let share = tempfile::tempdir().unwrap();
    std::fs::write(share.path().join("sample.txt"), b"sample").unwrap();
    let mut fixture = Fixture::start("h264", &["--share-root", share.path().to_str().unwrap()]);
    let engine = TransportPreference::NativeUdp;
    fixture.set_transport(engine);
    let mut desktop = fixture.attempt(engine).await.unwrap();
    assert_eq!(desktop.capabilities, Some(Capabilities::CLIPBOARD));
    let mut pipes = desktop.connection.view.take_pipes().unwrap();
    let rpc = pipes.collaboration.as_mut().unwrap();
    let ready = tokio::join!(pipes.control.wait_open(), rpc.wait_open());
    assert_eq!(ready, (true, true));
    assert!(
        pipes
            .control
            .send(&ControlMessage::Action(Action::heartbeat(true)).pack())
    );
    desktop_diagnostics(rpc, 1).await;

    let (address, code, pin) = fixture.credentials().await;
    let files = Capabilities::FILE_READ.with(Capabilities::FILE_WRITE);
    let request = connect_desktop(
        address,
        code,
        Some(pin),
        DesktopRequest {
            file_parent: None,
            input: false,
            resume: None,
            capabilities: Some(files),
            controller: None,
            force_relay: false,
            system_cursor: false,
            transport_engine: engine,
            prefer_hardware_decode: true,
            start_chroma_444: false,
            native_diagnostics: None,
            file_transfer_peer: None,
            delivery: &[],
            video_enabled: false,
        },
        |_| async { true },
        || {},
    );
    let decline = async {
        let offer = fixture.event("request").await;
        assert_eq!(offer["video_enabled"], false);
        assert_eq!(offer["request_input"], false);
        assert_eq!(offer["capabilities"], files.bits());
        fixture.send(json!({
            "command": "decide", "request": offer["request"], "decision": "deny", "capabilities": 0
        }));
    };
    let (denied, ()) = tokio::join!(request, decline);
    assert!(matches!(
        denied,
        Err(SessionError::Files(FileSessionIssue::Declined))
    ));
    desktop_diagnostics(rpc, 2).await;

    let mut retry = fixture.attempt_session(engine, true, false).await.unwrap();
    assert_eq!(retry.capabilities, Some(files));
    let mut transfer = retry.connection.view.take_pipes().unwrap();
    let file_pipe = transfer.files.as_mut().unwrap();
    assert!(file_pipe.wait_open().await);
    assert!(
        transfer
            .control
            .send(&ControlMessage::Action(Action::heartbeat(false)).pack())
    );
    list_shared_sample(file_pipe, 1).await;
    retry.connection.view.close_native().await;
    desktop_diagnostics(rpc, 3).await;
    desktop.connection.view.close_native().await;
}

async fn desktop_diagnostics(pipe: &mut ControlPipe, id: u64) {
    let request = Request::Diagnostics {
        include_devices: false,
    };
    assert!(pipe.send(&encode(id, &request, Vec::new()).unwrap()));
    let packet = tokio::time::timeout(Duration::from_secs(5), pipe.recv())
        .await
        .unwrap()
        .unwrap();
    let (received, reply, _) = decode::<Result<Reply, Problem>>(&packet).unwrap();
    assert_eq!(received, id);
    assert!(matches!(reply, Ok(Reply::Diagnostics { .. })));
}

// Exercise a full PNG window on both reliable transports. No probe has taken
// place, so the agent must reject the version before reading or writing data.
async fn verify_clipboard_window(pipe: &mut ControlPipe) {
    use nexdesk_session::collaboration::{
        CLIPBOARD_PNG_CHUNK, CLIPBOARD_PNG_WINDOW, encode_png_chunk,
    };

    tokio::time::timeout(Duration::from_secs(5), async {
        assert!(pipe.wait_open().await);
        let data = encode_png_chunk(&vec![0; CLIPBOARD_PNG_CHUNK]);
        for i in 0..CLIPBOARD_PNG_WINDOW {
            let request = Request::ClipboardPngPush {
                version: 1,
                transfer: 1,
                offset: i * CLIPBOARD_PNG_CHUNK,
                data: data.clone(),
                finish: false,
            };
            let packet = encode(100 + i as u64, &request, Vec::new()).unwrap();
            assert!(pipe.send_wait(&packet).await);
        }
        for i in 0..CLIPBOARD_PNG_WINDOW {
            let packet = pipe.recv().await.unwrap();
            let (id, result, body) = decode::<Result<Reply, Problem>>(&packet).unwrap();
            assert_eq!(id, 100 + i as u64);
            assert!(matches!(result, Err(Problem::Changed)));
            assert!(body.is_empty());
        }
    })
    .await
    .expect("clipboard data channel stalled");
}

async fn list_shared_sample(pipe: &mut ControlPipe, id: u64) {
    let request = FileRequest::List {
        path: RelativePath::default(),
        after: None,
    };
    assert!(pipe.send(&encode(id, &request, Vec::new()).unwrap()));
    let packet = tokio::time::timeout(Duration::from_secs(5), pipe.recv())
        .await
        .unwrap()
        .unwrap();
    let (received, reply, _) = decode::<Result<FileReply, FileError>>(&packet).unwrap();
    assert_eq!(received, id);
    assert!(
        matches!(reply, Ok(FileReply::Page { page }) if page.entries[0].name == "sample.txt" && page.entries[0].modified_secs.is_some())
    );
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
            let request = encode(
                id,
                &Request::Diagnostics {
                    include_devices: false,
                },
                Vec::new(),
            )
            .unwrap();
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
            let system = media.system.as_ref().expect("sender system information");
            assert_eq!(system.version, env!("CARGO_PKG_VERSION"));
            assert!(system.memory_bytes.is_some_and(|bytes| bytes > 0));
            assert_eq!(media.hdr, Some(false));
            assert!(media.capture_backend.is_none());
            assert!(media.display_scale_percent.is_none());
            assert!(media.devices.is_none());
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
        let Some(ControlMessage::State(state)) = ControlMessage::unpack(&packet) else {
            panic!("expected desktop state");
        };
        // The fixture publishes a pattern, not a controllable desktop. Both
        // transports must tell the viewer why requesting input is unavailable.
        assert!(!state.can_input);
        assert_eq!(state.notice, "input_requires_screen");
        let security = state.security.unwrap();
        assert_eq!(security.clipboard_sync, Some(true));
        assert_eq!(security.clipboard_media, Some(true));
        assert_eq!(security.clipboard_text_variant, Some(true));
        let frame = tokio::time::timeout(Duration::from_secs(12), view.next_frame())
            .await
            .unwrap()
            .unwrap()
            .unwrap();
        assert!(frame.width > 0 && frame.height > 0);
        fixture.verify_startup(engine, true).await;
        verify_clipboard_window(pipes.collaboration.as_mut().unwrap()).await;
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

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn software_decode_uses_the_selected_transport_and_publishes_frames() {
    #[cfg(target_os = "windows")]
    let can_encode_native = true;
    #[cfg(target_os = "macos")]
    let can_encode_native = mac_hardware_available().await;
    let engines = [
        (
            TransportPreference::NativeUdp,
            TransportEngine::NativeUdp,
            can_encode_native,
        ),
        (
            TransportPreference::WebRtc,
            TransportEngine::WebRtc,
            cfg!(feature = "webrtc"),
        ),
    ];
    for (preference, engine, available) in engines {
        if !available {
            continue;
        }
        let mut fixture = Fixture::start("h264", &[]);
        fixture.set_transport(preference);
        let mut session = fixture
            .attempt_with_decode(preference, false)
            .await
            .unwrap();
        assert!(!session.connection.webrtc_fallback);
        let view = &mut session.connection.view;
        assert_eq!(view.engine(), engine);
        let pipe = view.take_pipes().unwrap().control;
        assert!(
            tokio::time::timeout(Duration::from_secs(8), pipe.wait_open())
                .await
                .unwrap()
        );
        assert!(pipe.send(&ControlMessage::Action(Action::heartbeat(true)).pack()));
        let frame = tokio::time::timeout(Duration::from_secs(8), view.next_frame())
            .await
            .unwrap()
            .unwrap()
            .unwrap();
        assert!(frame.width > 0 && frame.height > 0);

        let stats = tokio::time::timeout(Duration::from_secs(4), async {
            loop {
                let stats = view.stats().await.unwrap();
                if stats.power_efficient.is_some() && stats.video_frames > 0 {
                    break stats;
                }
                tokio::time::sleep(Duration::from_millis(50)).await;
            }
        })
        .await
        .expect("decoder statistics");
        assert_eq!(stats.power_efficient, Some(false));
        if engine == TransportEngine::NativeUdp {
            assert_eq!(stats.video_codec.as_deref(), Some("video/H264"));
            assert!(!stats.chroma_444_available);
        } else if !cfg!(target_os = "windows") {
            assert_eq!(stats.video_codec.as_deref(), Some("video/VP8"));
        }
    }
}

#[cfg(feature = "webrtc")]
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn fresh_receiver_accepts_a_concrete_webrtc_offer() {
    let mut fixture = Fixture::start("h264", &[]);
    let auto = fixture.attempt(TransportPreference::WebRtc).await.unwrap();
    assert_eq!(auto.connection.view.engine(), TransportEngine::WebRtc);
}

#[cfg(feature = "webrtc")]
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn receiver_engine_is_exclusive_and_a_saved_change_applies_live() {
    let mut fixture = Fixture::start("h264", &[]);
    fixture.set_transport(TransportPreference::NativeUdp);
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
        video_enabled: true,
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
    // Reconnect to the same Agent to exercise both a cold table and a second
    // sampler lease. A failed initialization must not poison later sessions.
    for system_cursor in [true, true, false] {
        verify_macos_screen(&mut fixture, TransportPreference::NativeUdp, system_cursor).await;
    }
    #[cfg(feature = "webrtc")]
    {
        fixture.set_transport(TransportPreference::WebRtc);
        verify_macos_screen(&mut fixture, TransportPreference::WebRtc, true).await;
    }
}

#[cfg(target_os = "macos")]
async fn verify_macos_screen(
    fixture: &mut Fixture,
    engine: TransportPreference,
    system_cursor: bool,
) {
    fixture.system_cursor = system_cursor;
    let mut session = fixture.attempt(engine).await.unwrap();
    let view = &mut session.connection.view;
    assert!(session.connection.native_fallback_reason.is_none());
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
        .expect("initial desktop state")
        .expect("control channel stays open");
    let Some(ControlMessage::State(state)) = ControlMessage::unpack(&packet) else {
        panic!("expected the initial desktop state");
    };
    // Opted-in clients receive either a live shape or Hidden for embedded video.
    assert_eq!(state.cursor_kind.is_some(), system_cursor);
    fixture.verify_startup(engine, true).await;
    if engine == TransportPreference::WebRtc {
        assert_eq!(view.engine(), TransportEngine::WebRtc);
        let frame = tokio::time::timeout(Duration::from_secs(12), view.next_frame())
            .await
            .unwrap()
            .unwrap()
            .unwrap();
        assert!(frame.width > 0 && frame.height > 0);
    } else {
        assert_eq!(view.engine(), TransportEngine::NativeUdp);
        verify_macos_video(view, pipes.collaboration.as_mut().unwrap()).await;
    }
    assert!(
        pipes
            .control
            .send(&ControlMessage::Action(Action::simple(ActionKind::Close)).pack())
    );
    fixture.event("ended").await;
    view.close_native().await;
    assert!(
        matches!(fixture.child.try_wait(), Ok(None)),
        "Agent must remain alive after disconnect (system_cursor={system_cursor})"
    );
}

#[cfg(target_os = "macos")]
async fn verify_macos_video(view: &mut nexdesk_media::DesktopView, channel: &mut ControlPipe) {
    assert!(
        channel.send(
            &encode(
                1,
                &Request::Diagnostics {
                    include_devices: false
                },
                Vec::new()
            )
            .unwrap()
        )
    );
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
    assert_eq!(media.capture_backend.as_deref(), Some("ScreenCaptureKit"));
    assert_eq!(media.hdr, Some(false));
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
            file_parent: None,
            input: false,
            resume: None,
            capabilities: Some(Capabilities::CLIPBOARD),
            controller: None,
            force_relay: false,
            system_cursor: false,
            transport_engine: TransportPreference::NativeUdp,
            prefer_hardware_decode: true,
            start_chroma_444: false,
            native_diagnostics: None,
            file_transfer_peer: None,
            delivery: &[],
            video_enabled: true,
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

    assert!(
        channel.send(
            &encode(
                4,
                &Request::Diagnostics {
                    include_devices: true
                },
                Vec::new()
            )
            .unwrap()
        )
    );
    let reply = tokio::time::timeout(Duration::from_secs(5), channel.recv())
        .await
        .unwrap()
        .unwrap();
    let (id, reply, body) = decode::<Result<Reply, Problem>>(&reply).unwrap();
    assert_eq!(id, 4);
    assert!(body.is_empty());
    let Ok(Reply::Diagnostics { media, .. }) = reply else {
        panic!("expected sender diagnostics, got {reply:?}");
    };
    assert!(matches!(
        media.capture_backend.as_deref(),
        Some("DXGI Desktop Duplication" | "Windows Graphics Capture")
    ));
    assert_eq!(media.hdr, Some(false));
    assert_eq!(media.system.as_ref(), Some(nexdesk_platform::system_info()));
    let scale = nexdesk_platform::Monitor::locate(screen.id, screen.display_id)
        .and_then(|monitor| monitor.scale_percent());
    assert_eq!(media.display_scale_percent, scale);
    assert!(media.devices.is_some());

    assert!(
        channel.send(
            &encode(
                5,
                &Request::SetLockOnDisconnect {
                    enabled: false,
                    only_if_unset: false,
                },
                Vec::new(),
            )
            .unwrap()
        )
    );
    let reply = tokio::time::timeout(Duration::from_secs(5), channel.recv())
        .await
        .unwrap()
        .unwrap();
    let (id, reply, body) = decode::<Result<Reply, Problem>>(&reply).unwrap();
    assert_eq!(id, 5);
    assert!(body.is_empty());
    assert!(matches!(reply, Err(Problem::Denied)));
}
