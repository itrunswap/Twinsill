use super::*;
use crate::{IcePathStats, NativeLink};
use nexdesk_transport::{Endpoint, EndpointConfig, NativeDiagnostics, Role};
use std::{thread, time::Duration};

struct Session {
    peer: Arc<HostPeer>,
    _pipes: DesktopPipes,
    _network: tokio::sync::mpsc::Sender<Vec<u8>>,
    _remote: tokio::sync::mpsc::Receiver<Vec<u8>>,
}

async fn session() -> Session {
    let (_network, incoming) = tokio::sync::mpsc::channel(16);
    let (outgoing, _remote) = tokio::sync::mpsc::channel(16);
    let diagnostics = NativeDiagnostics::default();
    let endpoint = Endpoint::connect_datagrams_with_diagnostics(
        incoming,
        outgoing,
        [7; 32].into(),
        8,
        Role::Host,
        EndpointConfig::default(),
        diagnostics.clone(),
    )
    .unwrap();
    let link = NativeLink {
        endpoint: Arc::new(endpoint),
        path: IcePathStats {
            protocol: "udp".into(),
            relay_protocol: None,
            local_relay: None,
            local_scope: "local".into(),
            remote_scope: "local".into(),
            relayed: false,
            rtt_ms: 0.0,
        },
        codec: Codec::H264,
        bt709_full: false,
        chroma_444: false,
        start_chroma_444: false,
        diagnostics,
        ice_closed: tokio::sync::watch::channel(()).1,
    };
    let media = HostMedia::new(MediaConfig {
        capture: CaptureTarget::Pattern,
        codec: Codec::H264,
        fps: 30,
        audio_probe: false,
        prefer_mf_h264: false,
    })
    .unwrap();
    let options = DesktopMediaSettings {
        capture: CaptureTarget::Pattern,
        extended: false,
        audio: false,
        video_enabled: true,
        encoding: Some(EncodingPreference {
            codec: Some(Codec::H264),
            software: true,
        }),
        start_paused: false,
    };
    let (peer, _pipes) = media
        .native_desktop(link, options, "", false)
        .await
        .unwrap();
    Session {
        peer: Arc::new(peer),
        _pipes,
        _network,
        _remote,
    }
}

fn hold_switch(
    peer: &Arc<HostPeer>,
) -> (
    thread::JoinHandle<Result<(), MediaError>>,
    std::sync::mpsc::Sender<()>,
) {
    let (exited, resume) = peer
        .feed
        .as_ref()
        .unwrap()
        .capture
        .lock()
        .unwrap()
        .hold_worker_exit();
    let switching = peer.clone();
    let change = thread::spawn(move || switching.switch_source(CaptureTarget::Pattern));
    exited.recv_timeout(Duration::from_secs(3)).unwrap();
    (change, resume)
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn native_source_switch_keeps_the_link_live_while_releasing_capture() {
    let session = session().await;
    let peer = &session.peer;
    let link = peer.native_link().unwrap();
    let (change, resume) = hold_switch(peer);
    for _ in 0..2 {
        tokio::time::sleep(Duration::from_millis(101)).await;
        assert_eq!(link.connection_state(), PeerConnectionState::Connected);
        assert_eq!(peer.connection_state(), PeerConnectionState::Connected);
        assert!(!peer.status().unavailable);
    }
    peer.set_video_visible(false);
    resume.send(()).unwrap();
    change.join().unwrap().unwrap();
    assert_eq!(peer.connection_state(), PeerConnectionState::Connected);
    assert!(peer.status().paused);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn disconnect_and_stop_win_over_pending_source_switches() {
    let session = session().await;
    let peer = &session.peer;
    let (change, resume) = hold_switch(peer);
    let other = peer.clone();
    let queued = thread::spawn(move || other.switch_source(CaptureTarget::Pattern));
    peer.native_link().unwrap().endpoint.disconnect();
    tokio::time::timeout(Duration::from_secs(2), async {
        while peer.connection_state() != PeerConnectionState::Closed {
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
    })
    .await
    .unwrap();
    peer.finish_capture().await;
    resume.send(()).unwrap();
    for switch in [change, queued] {
        assert!(matches!(
            switch.join().unwrap(),
            Err(MediaError::CaptureUnavailable)
        ));
    }
    assert!(peer.status().unavailable);
}

#[tokio::test]
async fn display_rate_reapplies_the_requested_quality_to_the_encoder() {
    let session = session().await;
    let peer = &session.peer;
    let feed = peer.feed.as_ref().unwrap();
    for fps in [120, 0, 30] {
        let requested = Quality {
            fixed_fps: fps != 0,
            max_mbps: Some(8),
            ..Quality::new(Preset::Clear, fps)
        };
        for hz in [60, 120, 60] {
            peer.switch_source(CaptureTarget::Pattern).unwrap();
            let expected = if fps == 0 { hz } else { fps.min(hz) };
            let applied = peer.set_quality_for_display(requested, Some(hz)).unwrap();
            assert_eq!(
                applied,
                Quality {
                    fps: expected,
                    ..requested
                }
            );
            assert_eq!(peer.fps(), expected);
            assert_eq!(feed.settings.encoder_bps.load(Relaxed), 8_000_000);
            assert_eq!(feed.settings.fixed_fps.load(Relaxed), requested.fixed_fps);
            assert_eq!(
                peer.applied_quality
                    .lock()
                    .unwrap()
                    .as_ref()
                    .unwrap()
                    .quality,
                applied
            );
            let revision = feed.settings.revision.load(Relaxed);
            peer.set_quality_for_display(requested, Some(hz)).unwrap();
            assert_eq!(feed.settings.revision.load(Relaxed), revision);
        }
    }
}

#[tokio::test]
async fn final_stop_waits_for_active_capture_before_display_teardown() {
    let session = session().await;
    let peer = &session.peer;
    let (exited, resume) = peer
        .feed
        .as_ref()
        .unwrap()
        .capture
        .lock()
        .unwrap()
        .hold_worker_exit();
    let mut finish = std::pin::pin!(peer.finish_capture());
    assert!(
        tokio::time::timeout(Duration::from_millis(20), &mut finish)
            .await
            .is_err()
    );
    exited.recv_timeout(Duration::from_secs(2)).unwrap();
    assert!(peer.switch_source(CaptureTarget::Pattern).is_err());
    resume.send(()).unwrap();
    tokio::time::timeout(Duration::from_secs(2), finish)
        .await
        .unwrap();
    assert!(peer.switch_source(CaptureTarget::Pattern).is_err());
}

#[tokio::test]
async fn timed_out_worker_cannot_be_replaced_or_restarted() {
    let session = session().await;
    let peer = &session.peer;
    let feed = peer.feed.as_ref().unwrap();
    let (_exited, resume) = feed.capture.lock().unwrap().hold_worker_exit();
    let result = CaptureTask::switch(
        &feed.capture,
        CaptureTarget::Pattern,
        Duration::ZERO,
        |_, _, _| panic!("a blocked worker still owns the sink"),
    );
    assert!(matches!(result, Err(MediaError::CaptureUnavailable)));
    assert_eq!(peer.connection_state(), PeerConnectionState::Failed);
    assert!(peer.switch_source(CaptureTarget::Pattern).is_err());
    drop(resume);
}

#[tokio::test]
async fn failed_source_change_restores_the_old_target_or_reports_failure() {
    let session = session().await;
    let peer = &session.peer;
    let feed = peer.feed.as_ref().unwrap();
    let requested = CaptureTarget::Source {
        kind: crate::CaptureKind::Screen,
        id: 43,
    };
    for restore in [true, false] {
        let mut attempts = Vec::new();
        let result = CaptureTask::switch(
            &feed.capture,
            requested,
            Duration::from_secs(3),
            |target, visible, startup| {
                attempts.push(target);
                if target == CaptureTarget::Pattern && restore {
                    CaptureTask::spawn(
                        target,
                        feed.sink.clone(),
                        feed.settings.clone(),
                        visible,
                        startup,
                    )
                } else {
                    Err(MediaError::CaptureUnavailable)
                }
            },
        );
        assert!(matches!(result, Err(MediaError::CaptureUnavailable)));
        assert_eq!(attempts, [requested, CaptureTarget::Pattern]);
        assert_eq!(peer.status().unavailable, !restore);
        assert_eq!(
            peer.connection_state(),
            if restore {
                PeerConnectionState::Connected
            } else {
                PeerConnectionState::Failed
            }
        );
    }
}

#[tokio::test]
async fn first_frame_failure_is_rolled_back_only_after_worker_exit() {
    let session = session().await;
    let peer = &session.peer;
    let feed = peer.feed.as_ref().unwrap();
    let target = CaptureTarget::Source {
        kind: crate::CaptureKind::Screen,
        id: 43,
    };
    for restore in [true, false] {
        let mut attempts = Vec::new();
        let result = CaptureTask::switch(
            &feed.capture,
            target,
            Duration::from_secs(3),
            |source, visible, startup| {
                attempts.push(source);
                if source == CaptureTarget::Pattern && restore {
                    CaptureTask::spawn(
                        source,
                        feed.sink.clone(),
                        feed.settings.clone(),
                        visible,
                        startup,
                    )
                } else {
                    CaptureTask::pending_source(source, feed.settings.clone(), startup, || {})
                }
            },
        );
        assert!(result.is_err());
        assert_eq!(attempts, [target, CaptureTarget::Pattern]);
        assert_eq!(peer.status().unavailable, !restore);
        if restore {
            assert!(peer.status().submitted > 0);
        }
    }
}

#[tokio::test]
async fn hidden_capture_cannot_confirm_a_new_display_or_publish_a_probe() {
    let session = session().await;
    let peer = &session.peer;
    peer.set_video_visible(false);
    let target = CaptureTarget::Source {
        kind: crate::CaptureKind::Screen,
        id: 43,
    };
    assert!(peer.switch_source(target).is_err());
    assert!(peer.status().paused);
    assert!(!peer.status().unavailable);
    assert_eq!(peer.status().submitted, 0);
    assert_eq!(
        peer.feed.as_ref().unwrap().capture.lock().unwrap().target,
        CaptureTarget::Pattern
    );
}

#[tokio::test]
async fn stop_or_timeout_during_startup_cannot_race_a_late_worker() {
    for stop in [true, false] {
        let session = session().await;
        let peer = session.peer.clone();
        let (entered, wait) = std::sync::mpsc::channel();
        let (resume, held) = std::sync::mpsc::channel();
        let mut held = Some(held);
        let change = thread::spawn(move || {
            let feed = peer.feed.as_ref().unwrap();
            CaptureTask::switch(
                &feed.capture,
                CaptureTarget::Pattern,
                if stop {
                    Duration::from_secs(3)
                } else {
                    Duration::from_millis(150)
                },
                |source, _, startup| {
                    let held = held.take().expect("cannot restart over a live worker");
                    let entered = entered.clone();
                    CaptureTask::pending_source(source, feed.settings.clone(), startup, move || {
                        entered.send(()).unwrap();
                        let _ = held.recv_timeout(Duration::from_secs(4));
                    })
                },
            )
        });
        wait.recv_timeout(Duration::from_secs(3)).unwrap();
        assert!(!session.peer.status().unavailable);
        if stop {
            session.peer.stop_capture();
        }
        assert!(change.join().unwrap().is_err());
        resume.send(()).unwrap();
        assert!(session.peer.status().unavailable);
        assert!(session.peer.switch_source(CaptureTarget::Pattern).is_err());
    }
}
