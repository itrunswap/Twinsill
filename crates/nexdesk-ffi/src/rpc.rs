use std::{collections::BTreeMap, future::Future, sync::Arc, time::Duration};

use nexdesk_files::TransferMode;
use nexdesk_media::ControlPipe;
use nexdesk_session::envelope::{encode, encode_native_file, unpack, unpack_native_file};
use serde::{Serialize, de::DeserializeOwned};
use tokio::{
    sync::{Notify, mpsc, oneshot},
    task::JoinHandle,
    time::{Instant, sleep_until, timeout, timeout_at},
};

#[derive(Clone, Copy, Debug)]
pub(crate) enum CallError {
    Lost,
    Invalid,
    Timeout,
}

type RawReply = Result<(Vec<u8>, Vec<u8>), CallError>;

struct Call {
    id: u64,
    packet: Vec<u8>,
    response: oneshot::Sender<RawReply>,
    deadline: Instant,
}

trait Pipe: Send + 'static {
    fn wait_open(&self) -> impl Future<Output = bool> + Send;
    fn is_closed(&self) -> bool;
    fn send(&self, packet: &[u8]) -> bool;
    fn recv(&mut self) -> impl Future<Output = Option<Vec<u8>>> + Send;
}

impl Pipe for ControlPipe {
    fn wait_open(&self) -> impl Future<Output = bool> + Send {
        self.wait_open()
    }

    fn is_closed(&self) -> bool {
        self.is_closed()
    }

    fn send(&self, packet: &[u8]) -> bool {
        self.send(packet)
    }

    fn recv(&mut self) -> impl Future<Output = Option<Vec<u8>>> + Send {
        self.recv()
    }
}

#[derive(Clone)]
pub(crate) struct Rpc {
    pub mode: TransferMode,
    pub peer: Option<String>,
    send: mpsc::Sender<Call>,
    canceled: Arc<Notify>,
}

pub(crate) struct PendingReply<'a> {
    receive: oneshot::Receiver<RawReply>,
    deadline: Instant,
    canceled: Option<&'a Notify>,
}

impl PendingReply<'_> {
    pub async fn receive<Out: DeserializeOwned>(mut self) -> Result<(Out, Vec<u8>), CallError> {
        let result = timeout_at(self.deadline, &mut self.receive)
            .await
            .map_err(|_| CallError::Timeout)?;
        self.canceled = None;
        let (message, binary) = result.map_err(|_| {
            if Instant::now() >= self.deadline {
                CallError::Timeout
            } else {
                CallError::Lost
            }
        })??;
        let reply = serde_json::from_slice(&message).map_err(|_| CallError::Invalid)?;
        Ok((reply, binary))
    }
}

impl Drop for PendingReply<'_> {
    fn drop(&mut self) {
        if let Some(canceled) = self.canceled {
            self.receive.close();
            canceled.notify_one();
        }
    }
}

impl Rpc {
    pub fn new(pipe: ControlPipe) -> (Self, JoinHandle<()>) {
        Self::worker(pipe, 12)
    }

    pub fn ordered(pipe: ControlPipe) -> (Self, JoinHandle<()>) {
        Self::worker(pipe, 1)
    }

    pub fn pipelined(pipe: ControlPipe, window: usize) -> (Self, JoinHandle<()>) {
        if window <= 1 {
            return Self::ordered(pipe);
        }
        Self::worker(pipe, window)
    }

    pub fn files(
        pipe: ControlPipe,
        window: usize,
        mode: TransferMode,
        peer: String,
    ) -> (Self, JoinHandle<()>) {
        let (mut client, task) = if mode == TransferMode::NativeV3 {
            Self::bounded(pipe, window, mode)
        } else {
            Self::pipelined(pipe, window)
        };
        client.peer = Some(peer);
        (client, task)
    }

    fn worker(pipe: impl Pipe, window: usize) -> (Self, JoinHandle<()>) {
        Self::bounded(pipe, window, TransferMode::Legacy)
    }
    fn bounded(mut pipe: impl Pipe, window: usize, mode: TransferMode) -> (Self, JoinHandle<()>) {
        let unpack = if mode == TransferMode::NativeV3 {
            unpack_native_file
        } else {
            unpack
        };
        let (send, mut calls) = mpsc::channel::<Call>(window.max(12));
        let canceled = Arc::new(Notify::new());
        let abandoned = canceled.clone();
        let worker = tokio::spawn(async move {
            if !timeout(Duration::from_secs(5), pipe.wait_open())
                .await
                .unwrap_or(false)
            {
                return;
            }
            let mut pending = BTreeMap::<u64, Call>::new();
            let mut outbound: Option<Call> = None;
            loop {
                if pipe.is_closed() {
                    break;
                }
                let now = Instant::now();
                // Each caller owns its deadline, so an expired reply can be
                // discarded without stalling the other request IDs.
                pending.retain(|_, call| call.deadline > now && !call.response.is_closed());
                if let Some(mut call) = outbound.take()
                    && call.deadline > now
                    && !call.response.is_closed()
                {
                    if pipe.send(&call.packet) {
                        // The bounded media pipe owns its copy after send.
                        call.packet = Vec::new();
                        pending.insert(call.id, call);
                    } else {
                        outbound = Some(call);
                    }
                }
                let retry = outbound
                    .as_ref()
                    .map(|call| call.deadline.min(now + Duration::from_millis(5)));
                let wake = pending
                    .values()
                    .map(|call| call.deadline)
                    .min()
                    .into_iter()
                    .chain(retry)
                    .min();
                let can_submit = outbound.is_none() && pending.len() < window;
                tokio::select! {
                    packet = pipe.recv() => {
                        let Some(packet) = packet else { break };
                        if let Some((id, message, data)) = unpack(&packet)
                            && let Some(call) = pending.remove(&id)
                        {
                            let _ = call.response.send(Ok((message, data)));
                        }
                    }
                    call = calls.recv(), if can_submit => {
                        let Some(call) = call else { break };
                        outbound = Some(call);
                    }
                    _ = abandoned.notified() => {}
                    _ = async { sleep_until(wake.unwrap()).await }, if wake.is_some() => {}
                }
            }
        });
        (
            Self {
                send,
                canceled,
                mode,
                peer: None,
            },
            worker,
        )
    }

    pub async fn call<In: Serialize, Out: DeserializeOwned>(
        &self,
        id: u64,
        data: Vec<u8>,
        request: &In,
        deadline: Duration,
    ) -> Result<(Out, Vec<u8>), CallError> {
        self.submit(id, data, request, deadline)
            .await?
            .receive()
            .await
    }

    /// Enqueue before handing back the reply future, so polling replies in a
    /// different order can never reorder writes to the channel.
    pub async fn submit<In: Serialize>(
        &self,
        id: u64,
        data: Vec<u8>,
        request: &In,
        deadline: Duration,
    ) -> Result<PendingReply<'_>, CallError> {
        let (send, receive) = oneshot::channel();
        let packet = if self.mode == TransferMode::NativeV3 {
            encode_native_file(id, request, data)
        } else {
            encode(id, request, data)
        }
        .ok_or(CallError::Invalid)?;
        let deadline = Instant::now() + deadline;
        timeout_at(
            deadline,
            self.send.send(Call {
                id,
                packet,
                response: send,
                deadline,
            }),
        )
        .await
        .map_err(|_| CallError::Timeout)?
        .map_err(|_| CallError::Lost)?;
        Ok(PendingReply {
            receive,
            deadline,
            canceled: Some(&self.canceled),
        })
    }

    pub fn closed(&self) -> bool {
        self.send.is_closed()
    }
}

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
