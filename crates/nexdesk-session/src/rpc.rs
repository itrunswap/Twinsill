//! Bounded, correlated requests for the desktop and CLI data channels.
use std::{collections::BTreeMap, future::Future, sync::Arc, time::Duration};

use crate::envelope::{encode, encode_native_file, unpack, unpack_native_file};
use nexdesk_files::TransferMode;
use nexdesk_media::ControlPipe;
use serde::{Serialize, de::DeserializeOwned};
use tokio::{
    sync::{Notify, mpsc, oneshot},
    task::JoinHandle,
    time::{Instant, sleep_until, timeout, timeout_at},
};

#[derive(Clone, Copy, Debug)]
pub enum CallError {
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

pub trait Pipe: Send + 'static {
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
pub struct Rpc {
    pub mode: TransferMode,
    pub peer: Option<String>,
    send: mpsc::Sender<Call>,
    canceled: Arc<Notify>,
}

pub struct PendingReply<'a> {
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
    pub fn bounded(
        mut pipe: impl Pipe,
        window: usize,
        mode: TransferMode,
    ) -> (Self, JoinHandle<()>) {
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

pub const PIPELINE_DEPTH: usize = 16;
pub fn window(mode: TransferMode) -> usize {
    match mode {
        TransferMode::Legacy => PIPELINE_DEPTH,
        TransferMode::NativeV3 => 64.min(8 * 1024 * 1024 / nexdesk_core::NATIVE_FILE_PACKET_LIMIT),
    }
}
