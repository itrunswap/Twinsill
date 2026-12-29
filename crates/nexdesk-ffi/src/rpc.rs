pub(crate) use nexdesk_session::rpc::{CallError, PendingReply, Rpc};

#[cfg(test)]
use {
    nexdesk_files::TransferMode,
    nexdesk_session::{
        envelope::{encode, encode_native_file},
        rpc::Pipe,
    },
    serde::{Serialize, de::DeserializeOwned},
    std::{future::Future, time::Duration},
    tokio::{sync::mpsc, time::timeout},
};

#[cfg(test)]
pub(crate) mod test_pipe {
    use std::future::ready;

    use nexdesk_session::envelope::decode;

    use super::*;

    struct MemoryPipe {
        outgoing: mpsc::Sender<Vec<u8>>,
        incoming: mpsc::Receiver<Vec<u8>>,
    }

    impl Pipe for MemoryPipe {
        fn wait_open(&self) -> impl Future<Output = bool> + Send {
            ready(!self.is_closed())
        }

        fn is_closed(&self) -> bool {
            self.outgoing.is_closed() || self.incoming.is_closed()
        }

        fn send(&self, packet: &[u8]) -> bool {
            self.outgoing.try_send(packet.to_vec()).is_ok()
        }

        fn recv(&mut self) -> impl Future<Output = Option<Vec<u8>>> + Send {
            self.incoming.recv()
        }
    }

    pub(crate) struct TestPeer {
        mode: TransferMode,
        pub requests: mpsc::Receiver<Vec<u8>>,
        pub replies: mpsc::Sender<Vec<u8>>,
    }

    impl TestPeer {
        pub async fn request<T: DeserializeOwned>(&mut self) -> (u64, T, Vec<u8>) {
            let packet = timeout(Duration::from_secs(5), self.requests.recv())
                .await
                .expect("request arrived within the window")
                .expect("connection is open");
            if self.mode == TransferMode::NativeV3 {
                nexdesk_session::envelope::decode_native_file(&packet)
            } else {
                decode(&packet)
            }
            .expect("valid request packet")
        }

        pub async fn respond<T: Serialize>(&self, id: u64, reply: &T, data: Vec<u8>) {
            self.replies
                .send(
                    if self.mode == TransferMode::NativeV3 {
                        encode_native_file(id, reply, data)
                    } else {
                        encode(id, reply, data)
                    }
                    .unwrap(),
                )
                .await
                .unwrap();
        }
    }

    pub(crate) fn pair(window: usize) -> (Rpc, TestPeer) {
        pair_mode(window, TransferMode::Legacy)
    }

    pub(crate) fn pair_mode(window: usize, mode: TransferMode) -> (Rpc, TestPeer) {
        let (outgoing, requests) = mpsc::channel(32);
        let (replies, incoming) = mpsc::channel(32);
        let (mut rpc, _) = Rpc::bounded(MemoryPipe { outgoing, incoming }, window, mode);
        rpc.peer = Some("authenticated-fixture".into());
        (
            rpc,
            TestPeer {
                requests,
                replies,
                mode,
            },
        )
    }

    #[tokio::test]
    async fn cancellation_frees_a_full_window_and_late_replies_are_ignored() {
        let (rpc, mut peer) = pair(2);
        let wait = Duration::from_secs(30);
        let first = rpc.submit(1, Vec::new(), &true, wait).await.unwrap();
        let second = rpc.submit(2, Vec::new(), &true, wait).await.unwrap();
        let third = rpc.submit(3, Vec::new(), &true, wait).await.unwrap();
        assert_eq!(peer.request::<bool>().await.0, 1);
        assert_eq!(peer.request::<bool>().await.0, 2);
        assert!(peer.requests.try_recv().is_err());
        drop(first);
        assert_eq!(peer.request::<bool>().await.0, 3);
        peer.respond(1, &false, Vec::new()).await;
        peer.respond(3, &true, Vec::new()).await;
        assert!(matches!(third.receive::<bool>().await, Ok((true, _))));
        drop(peer);
        assert!(matches!(
            second.receive::<bool>().await,
            Err(CallError::Lost)
        ));
    }
}

#[cfg(all(test, feature = "webrtc"))]
mod tests {
    use nexdesk_media::{
        CaptureTarget, Codec, ControllerOffer, DesktopMediaSettings, HostMedia, MediaConfig,
    };
    use nexdesk_session::envelope::unpack;

    use super::*;

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    #[ignore = "needs an isolated local ICE connection"]
    async fn a_late_reply_does_not_interrupt_the_next_request()
    -> Result<(), Box<dyn std::error::Error>> {
        let media = HostMedia::new(MediaConfig {
            capture: CaptureTarget::Pattern,
            codec: Codec::H264,
            fps: 15,
            audio_probe: false,
            #[cfg(target_os = "windows")]
            prefer_mf_h264: false,
        })?;
        let offer = ControllerOffer::desktop().await?;
        let (_host, answer, pipes) = media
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
        let mut view = offer.apply_answer(&answer).await?;
        let control = view.take_control().expect("controller channel");
        let mut receiver = pipes.control;
        assert!(timeout(Duration::from_secs(5), receiver.wait_open()).await?);
        assert!(timeout(Duration::from_secs(5), control.wait_open()).await?);
        let (rpc, _worker) = Rpc::new(control);

        let (expired, first) = tokio::join!(
            rpc.call::<_, bool>(1, Vec::new(), &true, Duration::from_millis(200)),
            timeout(Duration::from_secs(2), receiver.recv()),
        );
        assert!(matches!(expired, Err(CallError::Timeout)));
        assert_eq!(unpack(&first?.unwrap()).unwrap().0, 1);

        let reply = async {
            let next = timeout(Duration::from_secs(2), receiver.recv())
                .await?
                .unwrap();
            assert_eq!(unpack(&next).unwrap().0, 2);
            let late = encode(1, &false, Vec::new()).unwrap();
            let current = encode(2, &true, Vec::new()).unwrap();
            assert!(timeout(Duration::from_secs(2), receiver.send_wait(&late)).await?);
            assert!(timeout(Duration::from_secs(2), receiver.send_wait(&current)).await?);
            Ok::<_, tokio::time::error::Elapsed>(())
        };
        let (current, replied) = tokio::join!(
            rpc.call::<_, bool>(2, Vec::new(), &true, Duration::from_secs(3)),
            reply,
        );
        replied?;
        assert!(matches!(current, Ok((true, _))));
        Ok(())
    }
}
