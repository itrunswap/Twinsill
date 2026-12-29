//! One authorized, video-free file session per transfer. Use the same bounded
//! RPC window, scoped paths, integrity checks and no-overwrite commits as the desktop.
use std::{
    collections::VecDeque,
    io::Write,
    path::{Path, PathBuf},
    time::{Duration, Instant},
};

use nexdesk_files::{
    Conflict, FileError, FileReply, FileRequest, Incoming, NATIVE_BLOCK, Opened, Outgoing,
    RelativePath, Root, TransferMode,
};
use nexdesk_session::{
    ConnectedDesktop,
    collaboration::Capabilities,
    control::{Action, ActionKind, ControlMessage},
    rpc::{CallError, PendingReply, Rpc, window},
};
use tokio::time::{interval, timeout};

use crate::{Result, account::printable, invalid};

const REQUEST_TIMEOUT: Duration = Duration::from_secs(120);
const UPLOAD_ID: u64 = 1;

#[cfg(test)]
mod tests;

pub struct Transfer {
    push: bool,
    local: PathBuf,
    remote: RelativePath,
}

fn drive(path: &str) -> bool {
    let b = path.as_bytes();
    b.len() >= 2 && b[0].is_ascii_alphabetic() && b[1] == b':'
}

impl Transfer {
    pub fn parse<'a>(command: &str, left: &'a str, right: &'a str) -> Result<(&'a str, Self)> {
        let push = command == "push";
        let (local, remote) = if push { (left, right) } else { (right, left) };
        let (target, path) = remote
            .split_once(':')
            .ok_or_else(|| invalid("expected TARGET:REMOTE_PATH"))?;
        if target.trim().is_empty()
            || target.contains(['/', '\\'])
            || path.is_empty()
            || local.is_empty()
            || (drive(remote) && path.starts_with(['/', '\\']))
        {
            return Err(
                invalid("expected TARGET:REMOTE_PATH, use TARGET:/ for the shared root").into(),
            );
        }
        let mut parts = Vec::new();
        let path = if drive(path) {
            if !path[2..].starts_with(['/', '\\']) {
                return Err(invalid("remote drive path must be absolute").into());
            }
            parts.push(format!("drive-{}", path[..1].to_ascii_uppercase()));
            &path[2..]
        } else {
            path
        };
        if !push && (path.is_empty() || path.ends_with(['/', '\\'])) {
            return Err(invalid("pull requires a file name").into());
        }
        for part in path.split(['/', '\\']) {
            if !part.is_empty() && part != "." {
                parts.push(part.to_owned());
            }
        }
        let remote = RelativePath(parts);
        remote.validate()?;
        if !push && remote.0.is_empty() {
            return Err(invalid("pull requires a file name").into());
        }
        Ok((
            target,
            Self {
                push,
                local: local.into(),
                remote,
            },
        ))
    }

    pub async fn run(self, mut session: ConnectedDesktop) -> Result<()> {
        let grant = if self.push {
            Capabilities::FILE_WRITE
        } else {
            Capabilities::FILE_READ
        };
        if session.connection.video_enabled
            || !session.capabilities.unwrap_or_default().includes(grant)
        {
            return Err(FileError::Denied.into());
        }
        let mode = if session.file_block_size == NATIVE_BLOCK {
            TransferMode::NativeV3
        } else {
            TransferMode::Legacy
        };
        let mut pipes = session
            .connection
            .view
            .take_pipes()
            .ok_or(FileError::Disconnected)?;
        let pipe = pipes.files.take().ok_or(FileError::Denied)?;
        let mut control = pipes.control;
        let opened = timeout(Duration::from_secs(10), async {
            let (a, b) = tokio::join!(control.wait_open(), pipe.wait_open());
            a && b
        })
        .await
        .unwrap_or(false);
        if !opened {
            return Err(FileError::Disconnected.into());
        }
        let (rpc, worker) = Rpc::files(
            pipe,
            window(mode),
            mode,
            session.connection.identity.to_string(),
        );
        let mut ticks = interval(Duration::from_millis(700));
        let process = self.copy(&rpc);
        tokio::pin!(process);
        let result = loop {
            tokio::select! {
                result = &mut process => break result,
                _ = ticks.tick() => {
                    if session.connection.view.has_ended() || control.is_closed() {
                        break Err(FileError::Disconnected.into());
                    }
                    control.send(&ControlMessage::Action(Action::simple(ActionKind::Heartbeat)).pack());
                }
                packet = control.recv() => {
                    if !matches!(packet.as_deref().and_then(ControlMessage::unpack), Some(ControlMessage::State(_))) {
                        break Err(FileError::Disconnected.into());
                    }
                }
                _ = tokio::signal::ctrl_c() => break Err(FileError::Canceled.into()),
            }
        };
        control.send(&ControlMessage::Action(Action::simple(ActionKind::Close)).pack());
        worker.abort();
        result
    }

    async fn copy(self, rpc: &Rpc) -> Result<()> {
        let local = std::path::absolute(self.local)?;
        let mut channel = Channel { rpc, sequence: 0 };
        let (name, digest) = if self.push {
            channel.push(&local, self.remote).await?
        } else {
            channel.pull(&local, self.remote).await?
        };
        let digest = digest
            .iter()
            .map(|b| format!("{b:02x}"))
            .collect::<String>();
        eprintln!("\n{}   SHA-256 verified  {digest}", printable(&name));
        Ok(())
    }
}

struct Progress {
    size: u64,
    base: u64,
    started: Instant,
    last: Option<Instant>,
}

impl Progress {
    fn new(size: u64, base: u64) -> Self {
        let mut progress = Self {
            size,
            base,
            started: Instant::now(),
            last: None,
        };
        progress.show(base);
        progress
    }
    fn show(&mut self, bytes: u64) {
        if bytes < self.size
            && self
                .last
                .is_some_and(|t| t.elapsed() < Duration::from_millis(100))
        {
            return;
        }
        self.last = Some(Instant::now());
        let rate = (bytes - self.base) as f64
            / self.started.elapsed().as_secs_f64().max(0.001)
            / 1048576.0;
        let pct = if self.size == 0 {
            100.0
        } else {
            100.0 * bytes as f64 / self.size as f64
        };
        eprint!(
            "\r{pct:5.1}%  {bytes} / {} bytes   {rate:.2} MiB/s    ",
            self.size
        );
        let _ = std::io::stderr().flush();
    }
}

fn rpc_error(error: CallError) -> FileError {
    match error {
        CallError::Lost => FileError::Disconnected,
        CallError::Invalid => FileError::Invalid,
        CallError::Timeout => FileError::Timeout,
    }
}

// Blocking hash and publish operations outlive a dropped JoinHandle. Signal
// cancellation to them if the peer disconnects or the user interrupts.
async fn disk<T: Send + 'static>(
    operation: impl FnOnce(&dyn Fn() -> bool) -> std::result::Result<T, FileError> + Send + 'static,
) -> Result<T> {
    let (watch, guard) = tokio::sync::oneshot::channel::<()>();
    let result = tokio::task::spawn_blocking(move || operation(&|| watch.is_closed())).await?;
    drop(guard);
    Ok(result?)
}

async fn reply(pending: PendingReply<'_>) -> Result<(FileReply, Vec<u8>)> {
    let (response, data) = pending
        .receive::<std::result::Result<FileReply, FileError>>()
        .await
        .map_err(rpc_error)?;
    let response = response?;
    if !data.is_empty()
        && !matches!(
            response,
            FileReply::Block { .. } | FileReply::FinalBlock { .. }
        )
    {
        return Err(FileError::Invalid.into());
    }
    Ok((response, data))
}

struct Channel<'a> {
    rpc: &'a Rpc,
    sequence: u64,
}

impl<'a> Channel<'a> {
    async fn submit(&mut self, request: FileRequest, bytes: Vec<u8>) -> Result<PendingReply<'a>> {
        self.sequence += 1;
        Ok(self
            .rpc
            .submit(self.sequence, bytes, &request, REQUEST_TIMEOUT)
            .await
            .map_err(rpc_error)?)
    }

    async fn push(&mut self, local: &Path, remote: RelativePath) -> Result<(String, [u8; 32])> {
        let name = local
            .file_name()
            .and_then(|s| s.to_str())
            .ok_or(FileError::Invalid)?
            .to_owned();
        let path = remote.child(name.clone())?;
        let root = Root::open(local.parent().ok_or(FileError::Invalid)?)?;
        let mode = self.rpc.mode;
        eprintln!("Preparing upload...");
        let mut source = disk(move |canceled| {
            Outgoing::open_for(
                &root,
                &RelativePath(vec![name]),
                None,
                canceled,
                |_| {},
                mode,
            )
        })
        .await?;
        let stamp = source.stamp().clone();
        let size = stamp.size;
        let id = UPLOAD_ID;
        let open = self
            .submit(
                FileRequest::WriteOpen {
                    id,
                    path,
                    stamp: stamp.clone(),
                    conflict: Conflict::KeepBoth,
                },
                vec![],
            )
            .await?;
        let (
            FileReply::Destination {
                status: Opened::Writing { offset: mut next },
            },
            _,
        ) = reply(open).await?
        else {
            return Err(FileError::Invalid.into());
        };
        if next > size {
            return Err(FileError::Changed.into());
        }
        let mut progress = Progress::new(size, next);
        let mut pending = VecDeque::new();
        while next < size || !pending.is_empty() {
            while next < size && pending.len() < window(mode) {
                let offset = next;
                let (reader, block) = disk(move |canceled| {
                    let block = source.block_with_cancel(offset, canceled)?;
                    Ok((source, block))
                })
                .await?;
                source = reader;
                next += block.len() as u64;
                let ack = self
                    .submit(FileRequest::WriteBlock { id, offset }, block)
                    .await?;
                pending.push_back((next, ack));
            }
            if let Some((expected, ack)) = pending.pop_front() {
                if !matches!(reply(ack).await?.0, FileReply::Written { offset } if offset == expected)
                {
                    return Err(FileError::Changed.into());
                }
                progress.show(expected);
            }
        }
        let digest = disk(move |canceled| source.finish(canceled)).await?;
        let commit = self
            .submit(
                FileRequest::Commit { id },
                digest.map(Vec::from).unwrap_or_default(),
            )
            .await?;
        let (FileReply::Complete { name: Some(name) }, _) = reply(commit).await? else {
            return Err(FileError::Invalid.into());
        };
        Ok((name, digest.unwrap_or(stamp.sha256)))
    }

    async fn pull(&mut self, local: &Path, path: RelativePath) -> Result<(String, [u8; 32])> {
        let name = path.0.last().ok_or(FileError::Invalid)?.clone();
        let root = Root::open(local)?;
        let mode = self.rpc.mode;
        let peer = self.rpc.peer.clone();
        eprintln!("Preparing download...");
        let open = self
            .submit(
                FileRequest::ReadOpen {
                    path,
                    expected: None,
                },
                vec![],
            )
            .await?;
        let (FileReply::Source { stamp }, _) = reply(open).await? else {
            return Err(FileError::Invalid.into());
        };
        let size = stamp.size;
        let mut digest = stamp.sha256;
        let mut writer = disk(move |canceled| {
            Incoming::open_for(
                &root,
                &RelativePath(vec![name]),
                stamp,
                Conflict::KeepBoth,
                mode,
                peer.as_deref(),
                canceled,
            )
        })
        .await?
        .ok_or(FileError::Conflict)?;
        let mut next = writer.offset();
        let mut progress = Progress::new(size, next);
        let mut pending = VecDeque::new();
        // A resumed streaming file may have every byte but still need the final digest.
        let mut eof = next == size && mode.streaming(size);
        while next < size || eof || !pending.is_empty() {
            while (next < size || eof) && pending.len() < window(mode) {
                let length = (size - next).min(mode.block_size() as u64);
                let ack = self
                    .submit(FileRequest::ReadBlock { offset: next }, vec![])
                    .await?;
                pending.push_back((next, length, ack));
                next += length;
                eof = false;
            }
            if let Some((expected, length, ack)) = pending.pop_front() {
                let (response, block) = reply(ack).await?;
                let (offset, hash) = match response {
                    FileReply::Block { offset } => (offset, None),
                    FileReply::FinalBlock { offset, sha256 } => (offset, Some(sha256)),
                    _ => return Err(FileError::Invalid.into()),
                };
                if offset != expected
                    || length != block.len() as u64
                    || hash.is_some() != (expected + length == size && mode.streaming(size))
                {
                    writer.cancel();
                    return Err(FileError::Changed.into());
                }
                if let Some(hash) = hash {
                    writer.set_digest(Some(hash))?;
                    digest = hash;
                }
                if !block.is_empty() {
                    let (incoming, written) = tokio::task::spawn_blocking(move || {
                        let written = writer.append(offset, &block);
                        (writer, written)
                    })
                    .await?;
                    writer = incoming;
                    progress.show(written?);
                }
            }
        }
        let name = disk(move |canceled| writer.commit(canceled))
            .await?
            .ok_or(FileError::Conflict)?;
        Ok((name, digest))
    }
}
