//! Two live actors over bounded channels. Drop audio packets to keep the
//! receiver's rolling loss report high without modifying feedback or ACKs.

use super::*;
use crate::{CongestionState, packet::Header};
use tokio::time::{sleep, sleep_until, timeout};

const HEAD: usize = 128;
const NEXT: usize = 256;
// One full selective-ACK window, plus the channel at the application boundary.
const BACKLOG: usize = u64::BITS as usize + STREAM_QUEUE;

#[derive(Default)]
struct Path {
    lose_head: bool,
    congested: bool,
    offline: bool,
    head_attempts: Vec<Instant>,
    first_new: Option<Instant>,
}

impl Path {
    fn drop_packet(&mut self, bytes: &[u8]) -> bool {
        if self.offline {
            return true;
        }
        match Header::decode(bytes).unwrap().kind {
            PacketType::AudioFrame => self.congested,
            PacketType::ReliableStream => {
                // Distinct record lengths let us observe the first send of
                // each class without inspecting or rewriting ciphertext.
                match bytes.len() - (HEADER_LEN + TIMESTAMP_LEN + TAG_LEN + 5) {
                    HEAD => {
                        self.head_attempts.push(io_now());
                        self.lose_head
                    }
                    NEXT => {
                        self.first_new.get_or_insert_with(io_now);
                        false
                    }
                    _ => false, // control heartbeat
                }
            }
            _ => false,
        }
    }
}

async fn forward(
    mut incoming: mpsc::Receiver<Vec<u8>>,
    outgoing: mpsc::Sender<Vec<u8>>,
    path: Arc<Mutex<Path>>,
) {
    // Timestamp on entry. Waiting for the preceding packet to arrive at
    // the peer before observing the next send would bias the ACK timer.
    let (tx, mut rx) = mpsc::channel(64);
    let collect = async move {
        while let Some(packet) = incoming.recv().await {
            if !path.lock().unwrap().drop_packet(&packet) {
                let at = tokio::time::Instant::now() + Duration::from_millis(2);
                if tx.send((at, packet)).await.is_err() {
                    return;
                }
            }
        }
    };
    let deliver = async move {
        while let Some((at, packet)) = rx.recv().await {
            sleep_until(at).await;
            if outgoing.send(packet).await.is_err() {
                return;
            }
        }
        // Either side can time out first. Keep the other path open so
        // its timeout cannot be replaced by a closed-channel error.
        outgoing.closed().await;
    };
    tokio::join!(collect, deliver);
}

struct Link {
    sender: Arc<Endpoint>,
    receiver: Endpoint,
    diagnostics: NativeDiagnostics,
    path: Arc<Mutex<Path>>,
    control: ReliableStream,
    received: ReliableStream,
}

impl Link {
    fn new() -> Self {
        let (tx, outbound) = mpsc::channel(64);
        let (deliver, rx) = mpsc::channel(64);
        let (reply, feedback) = mpsc::channel(64);
        let (ack, responses) = mpsc::channel(64);
        let path = Arc::new(Mutex::new(Path::default()));
        tokio::spawn(forward(outbound, deliver, path.clone()));
        tokio::spawn(forward(feedback, ack, path.clone()));
        let key = MasterKey::new([6; 32]);
        let diagnostics = NativeDiagnostics::default();
        let sender = Endpoint::connect_datagrams_with_diagnostics(
            responses,
            tx,
            key.clone(),
            8,
            Role::Controller,
            EndpointConfig::default(),
            diagnostics.clone(),
        )
        .unwrap();
        let sender = Arc::new(sender);
        // The loss signal must persist even while a file producer is blocked
        // or waiting for the next repair on the wire.
        let source = Arc::downgrade(&sender);
        tokio::spawn(async move {
            loop {
                sleep(Duration::from_millis(20)).await;
                let Some(endpoint) = source.upgrade() else {
                    return;
                };
                if endpoint.send_audio(vec![1]).is_err() {
                    return;
                }
            }
        });
        let receiver =
            Endpoint::connect_datagrams(rx, reply, key, 8, Role::Host, EndpointConfig::default())
                .unwrap();
        Self {
            control: sender.open_stream(StreamId::ControlInput).unwrap(),
            received: receiver.open_stream(StreamId::ControlInput).unwrap(),
            sender,
            receiver,
            diagnostics,
            path,
        }
    }

    // Collect end-to-end control latency under the same offered load.
    async fn heartbeats(&mut self, count: u16) -> Duration {
        let mut delays = Vec::new();
        for i in 0..count {
            let start = io_now();
            let input = i.to_be_bytes().to_vec();
            self.control.send(input.clone()).await.unwrap();
            assert_eq!(self.received.recv().await, Some(input));
            delays.push(io_now() - start);
            sleep(Duration::from_millis(40)).await;
        }
        delays.sort_unstable();
        delays[(delays.len() * 95).div_ceil(100) - 1]
    }

    async fn stall(&mut self) -> (Instant, ReliableStream) {
        let files = self.sender.open_stream(StreamId::Files).unwrap();
        {
            let mut path = self.path.lock().unwrap();
            path.congested = true;
            path.lose_head = true;
        }
        files.send(vec![1; HEAD]).await.unwrap();
        self.heartbeats(6).await;
        assert_eq!(self.sender.stats().congestion, CongestionState::Overuse);
        let queued_at = io_now();
        for i in 2..=BACKLOG {
            files.send(vec![i as u8; NEXT]).await.unwrap();
        }
        assert!(
            timeout(Duration::from_millis(20), files.send(vec![0; NEXT]))
                .await
                .is_err()
        );
        (queued_at, files)
    }

    async fn expect_timeout(self, reason: &str) {
        self.control.sender.send.closed().await;
        assert!(matches!(
            Arc::into_inner(self.sender).unwrap().close().await,
            Err(Error::ReliableTimeout)
        ));
        let failure = self.diagnostics.latest().unwrap();
        assert_eq!(failure.code, "actor_reliable_timeout");
        assert!(failure.detail.contains(reason), "{failure:?}");
    }
}

#[tokio::test(start_paused = true)]
async fn stalled_files_repair_before_new_data_and_whole_path_loss_is_bounded() {
    timeout(Duration::from_secs(60), async {
        let mut link = Link::new();
        let baseline = link.heartbeats(40).await;
        let mut received = link.receiver.open_stream(StreamId::Files).unwrap();
        let (queued_at, files) = link.stall().await;
        let loaded = link.heartbeats(100).await;
        assert!(loaded <= baseline + MAINTENANCE);
        assert_eq!(files.sender.send.capacity(), 0);
        assert!(link.sender.stats().reliable_unacked_ms >= 3000);
        let first_send = {
            let mut path = link.path.lock().unwrap();
            assert!(path.head_attempts.len() >= 4);
            assert!(path.first_new.is_none());
            path.lose_head = false;
            path.head_attempts[0]
        };
        assert_eq!(received.recv().await, Some(vec![1; HEAD]));
        // A full window frees a sender slot only once the missing record
        // has been acknowledged. New records must still wait for recovery.
        files.send(vec![0; NEXT]).await.unwrap();
        let unacked = io_now() - first_send;
        assert!(unacked >= Duration::from_secs(4) && unacked < Duration::from_secs(7));
        let paused = link.heartbeats(700).await;
        assert!(paused <= baseline + MAINTENANCE);
        // The remaining file records are only queued, not awaiting an ACK.
        assert!(link.sender.stats().reliable_unacked_ms < 100);
        assert_eq!(link.sender.stats().congestion, CongestionState::Overuse);
        {
            let mut path = link.path.lock().unwrap();
            assert!(path.first_new.is_none());
            path.congested = false;
        }
        for i in 2..=BACKLOG {
            assert_eq!(received.recv().await, Some(vec![i as u8; NEXT]));
        }
        assert_eq!(received.recv().await, Some(vec![0; NEXT]));
        let queued = link.path.lock().unwrap().first_new.unwrap() - queued_at;
        assert!(queued > Duration::from_secs(30));
        link.heartbeats(10).await;
        println!(
            "control P95: baseline {baseline:?}, loaded {loaded:?}, paused {paused:?}; \
             file unacked {unacked:?}, queued {queued:?}"
        );

        // Keep both channels alive. Only the absence of packets should end
        // the session, not closing the underlying in-memory datagram path.
        link.path.lock().unwrap().offline = true;
        let lost = io_now();
        link.expect_timeout("no authenticated peer packets").await;
        let disconnected = io_now() - lost;
        assert!(disconnected.abs_diff(ACK_TIMEOUT) <= Duration::from_millis(100));
        println!("complete loss: closed after {disconnected:?}");
    })
    .await
    .unwrap();
}

#[tokio::test(start_paused = true)]
async fn file_ack_deadline_still_applies_with_live_control_heartbeats() {
    timeout(Duration::from_secs(32), async {
        let mut link = Link::new();
        let (_queued_at, files) = link.stall().await;
        let first_send = link.path.lock().unwrap().head_attempts[0];
        while io_now() - first_send < Duration::from_millis(29_800) {
            link.heartbeats(1).await;
        }
        let path = link.path.clone();
        link.expect_timeout("reliable stream ACKs stopped progressing")
            .await;
        let stalled = io_now() - first_send;
        assert!(
            (Duration::from_secs(30)..Duration::from_millis(30_100)).contains(&stalled),
            "stalled {stalled:?}"
        );
        assert!(matches!(
            files.send(vec![0; NEXT]).await,
            Err(Error::Closed)
        ));
        let path = path.lock().unwrap();
        assert!(path.first_new.is_none());
        assert!(path.head_attempts.len() >= 25);
        println!(
            "file loss: timeout {stalled:?}, attempts {}",
            path.head_attempts.len()
        );
    })
    .await
    .unwrap();
}
