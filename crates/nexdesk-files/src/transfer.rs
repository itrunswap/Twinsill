use std::{
    collections::BTreeMap,
    io::{self, BufReader, BufWriter, Read, Seek, SeekFrom, Write},
    sync::{
        Arc, Mutex, Weak,
        atomic::{AtomicBool, Ordering},
    },
    time::{Duration, Instant},
};

use cap_std::{
    fs::{Dir, File},
    time::SystemTime,
};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};

#[cfg(windows)]
use crate::root::require_listed_name;
use crate::{
    Conflict, FileError, FileReply, FileRequest, MAX_FILE_SIZE, MAX_ITEMS, MAX_TRANSFER_TASKS,
    RelativePath, Root, TransferMode,
    resume::{Checkpoint, PendingCancel},
    root::{collision_name, file_identity, open_child, regular},
};

#[derive(Clone, Debug, Deserialize, Eq, PartialEq, Serialize)]
pub struct Stamp {
    pub size: u64,
    /// Legacy and small files use the full digest. For negotiated streaming
    /// this identifies the source (size, mtime and prefix); Commit / FinalBlock
    /// must supply the full content digest separately.
    pub sha256: [u8; 32],
}

const BUFFER: usize = 256 * 1024;
const CHECK_BYTES: u64 = 4 * 1024 * 1024;
const CHECK_INTERVAL: Duration = Duration::from_secs(1);

pub struct Outgoing {
    file: BufReader<File>,
    stamp: Stamp,
    modified: SystemTime,
    mode: TransferMode,
    cursor: u64,
    unchecked: u64,
    checked: Instant,
    hasher: Option<Sha256>,
}

impl Outgoing {
    pub fn open(
        root: &Root,
        path: &RelativePath,
        expected: Option<&Stamp>,
        canceled: impl Fn() -> bool,
    ) -> Result<Self, FileError> {
        Self::open_with_size(root, path, expected, canceled, |_| {})
    }

    pub fn open_with_size(
        root: &Root,
        path: &RelativePath,
        expected: Option<&Stamp>,
        canceled: impl Fn() -> bool,
        opened: impl FnOnce(u64),
    ) -> Result<Self, FileError> {
        Self::open_for(root, path, expected, canceled, opened, TransferMode::Legacy)
    }

    pub fn open_for(
        root: &Root,
        path: &RelativePath,
        expected: Option<&Stamp>,
        canceled: impl Fn() -> bool,
        opened: impl FnOnce(u64),
        mode: TransferMode,
    ) -> Result<Self, FileError> {
        let mut file = BufReader::with_capacity(BUFFER, root.source(path, &canceled)?);
        let before = file.get_ref().metadata()?;
        let size = before.len();
        if size > MAX_FILE_SIZE {
            return Err(FileError::Limit);
        }
        if expected.is_some_and(|previous| previous.size != size) {
            return Err(FileError::Changed);
        }
        if canceled() {
            return Err(FileError::Canceled);
        }
        let modified = before.modified()?;
        opened(size);
        let streaming = mode.streaming(size);
        let mut hash = Sha256::new();
        if streaming {
            hash.update(b"nexdesk-stream-v1");
            hash.update(size.to_be_bytes());
            let time = modified.into_std().duration_since(std::time::UNIX_EPOCH);
            hash.update([u8::from(time.is_err())]);
            hash.update(
                time.unwrap_or_else(|e| e.duration())
                    .as_nanos()
                    .to_be_bytes(),
            );
            hash_prefix(&mut file, &mut hash, crate::NATIVE_BLOCK as u64, &canceled)?;
            file.seek_relative(-(crate::NATIVE_BLOCK as i64))?;
        } else {
            hash_prefix(&mut file, &mut hash, size, &canceled)?;
            file.rewind()?;
        }
        let stamp = Stamp {
            size,
            sha256: hash.finalize().into(),
        };
        if expected.is_some_and(|previous| previous != &stamp) {
            return Err(FileError::Changed);
        }
        let mut source = Self {
            file,
            stamp,
            modified,
            mode,
            cursor: 0,
            unchecked: 0,
            checked: Instant::now(),
            hasher: streaming.then(Sha256::new),
        };
        source.check()?;
        Ok(source)
    }

    pub fn stamp(&self) -> &Stamp {
        &self.stamp
    }
    pub fn mode(&self) -> TransferMode {
        self.mode
    }

    pub fn block(&mut self, offset: u64) -> Result<Vec<u8>, FileError> {
        self.block_with_cancel(offset, || false)
    }

    pub fn block_with_cancel(
        &mut self,
        offset: u64,
        canceled: impl Fn() -> bool,
    ) -> Result<Vec<u8>, FileError> {
        let left = self
            .stamp
            .size
            .checked_sub(offset)
            .ok_or(FileError::Invalid)?;
        self.position(offset, &canceled)?;
        let len = left.min(self.mode.block_size() as u64) as usize;
        let mut bytes = vec![0; len];
        read_exact(&mut self.file, &mut bytes)?;
        if let Some(hash) = &mut self.hasher {
            hash.update(&bytes);
        }
        self.cursor += len as u64;
        self.unchecked += len as u64;
        if self.cursor == self.stamp.size
            || self.unchecked >= CHECK_BYTES
            || self.checked.elapsed() >= CHECK_INTERVAL
        {
            self.check()?;
        }
        Ok(bytes)
    }

    fn position(&mut self, offset: u64, canceled: &impl Fn() -> bool) -> Result<(), FileError> {
        if self.cursor == offset {
            return Ok(());
        }
        self.check()?;
        if let Some(hash) = &mut self.hasher {
            // A retransmission or a restart must never hash a range twice.
            if offset < self.cursor {
                self.file.rewind()?;
                self.cursor = 0;
                *hash = Sha256::new();
            }
            hash_prefix(&mut self.file, hash, offset - self.cursor, canceled)?;
        } else {
            self.file.seek(SeekFrom::Start(offset))?;
        }
        self.cursor = offset;
        self.check()
    }

    pub fn finish(&mut self, canceled: impl Fn() -> bool) -> Result<Option<[u8; 32]>, FileError> {
        if self.hasher.is_some() {
            self.position(self.stamp.size, &canceled)?;
        }
        self.check()?;
        Ok(self
            .hasher
            .as_ref()
            .map(|hash| hash.clone().finalize().into()))
    }

    fn check(&mut self) -> Result<(), FileError> {
        let meta = self.file.get_ref().metadata()?;
        if !regular(&meta) || meta.len() != self.stamp.size || meta.modified()? != self.modified {
            return Err(FileError::Changed);
        }
        self.checked = Instant::now();
        self.unchecked = 0;
        Ok(())
    }
}

fn read_exact(file: &mut impl Read, bytes: &mut [u8]) -> Result<(), FileError> {
    file.read_exact(bytes).map_err(|err| {
        if err.kind() == io::ErrorKind::UnexpectedEof {
            FileError::Changed
        } else {
            err.into()
        }
    })
}

fn hash_prefix(
    file: &mut impl Read,
    hash: &mut Sha256,
    mut size: u64,
    canceled: &impl Fn() -> bool,
) -> Result<(), FileError> {
    let mut buf = vec![0; size.min(BUFFER as u64) as usize];
    while size > 0 {
        if canceled() {
            return Err(FileError::Canceled);
        }
        let n = size.min(BUFFER as u64) as usize;
        read_exact(file, &mut buf[..n])?;
        hash.update(&buf[..n]);
        size -= n as u64;
    }
    Ok(())
}

pub struct Incoming {
    parent: Dir,
    target: String,
    file: Option<BufWriter<File>>,
    checkpoint: Checkpoint,
    stamp: Stamp,
    offset: u64,
    conflict: Conflict,
    mode: TransferMode,
    hasher: Sha256,
    hashed_offset: u64,
    final_digest: Option<[u8; 32]>,
    last_flush: Instant,
    discard_on_drop: bool,
    cancel_check: Option<Box<dyn Fn() -> bool + Send + Sync>>,
}

impl Incoming {
    pub fn open(
        root: &Root,
        path: &RelativePath,
        stamp: Stamp,
        conflict: Conflict,
    ) -> Result<Option<Self>, FileError> {
        Self::open_for(
            root,
            path,
            stamp,
            conflict,
            TransferMode::Legacy,
            None,
            || false,
        )
    }

    pub fn open_for(
        root: &Root,
        path: &RelativePath,
        stamp: Stamp,
        conflict: Conflict,
        mode: TransferMode,
        peer: Option<&str>,
        canceled: impl Fn() -> bool,
    ) -> Result<Option<Self>, FileError> {
        let (parent, target) = root.parent(path)?;
        Self::open_in(
            parent,
            &root.display_parent(path),
            target,
            stamp,
            conflict,
            (mode, peer),
            canceled,
        )
    }

    fn open_in(
        parent: Dir,
        folder: &str,
        target: &str,
        stamp: Stamp,
        conflict: Conflict,
        (mode, peer): (TransferMode, Option<&str>),
        canceled: impl Fn() -> bool,
    ) -> Result<Option<Self>, FileError> {
        if stamp.size > MAX_FILE_SIZE {
            return Err(FileError::Limit);
        }
        match parent.symlink_metadata(target) {
            Ok(existing) => {
                #[cfg(windows)]
                require_listed_name(&parent, target, &canceled)?;
                if conflict == Conflict::Skip {
                    return Ok(None);
                }
                if conflict == Conflict::Replace && !regular(&existing) {
                    return Err(FileError::Conflict);
                }
            }
            Err(error) if error.kind() == io::ErrorKind::NotFound => {}
            Err(error) => return Err(error.into()),
        }
        let (checkpoint, mut file) =
            Checkpoint::acquire(&parent, folder, target, &stamp, conflict, peer)?;
        let offset = checkpoint.offset;
        let mut hasher = Sha256::new();
        // Rebuild the hash exactly once for the persisted contiguous prefix.
        hash_prefix(&mut file, &mut hasher, offset, &canceled)?;
        Ok(Some(Self {
            parent,
            target: target.to_owned(),
            file: Some(BufWriter::with_capacity(BUFFER, file)),
            checkpoint,
            stamp,
            offset,
            conflict,
            mode,
            hasher,
            hashed_offset: offset,
            final_digest: None,
            last_flush: Instant::now(),
            discard_on_drop: false,
            cancel_check: None,
        }))
    }

    pub fn offset(&self) -> u64 {
        self.offset
    }
    pub fn mode(&self) -> TransferMode {
        self.mode
    }
    pub fn cancel(&mut self) {
        self.discard_on_drop = true;
    }
    pub fn discard_if(&mut self, test: impl Fn() -> bool + Send + Sync + 'static) {
        self.cancel_check = Some(Box::new(test));
    }

    pub fn append(&mut self, offset: u64, bytes: &[u8]) -> Result<u64, FileError> {
        if offset != self.offset
            || !(1..=self.mode.block_size()).contains(&bytes.len())
            || bytes.len() as u64 > self.stamp.size - self.offset
            || self.discard_on_drop
        {
            self.cancel();
            return Err(FileError::Changed);
        }
        let file = self.file.as_mut().ok_or(FileError::Io)?;
        if let Err(error) = file.write_all(bytes) {
            self.cancel();
            return Err(error.into());
        }
        self.hasher.update(bytes);
        self.offset += bytes.len() as u64;
        self.hashed_offset += bytes.len() as u64;
        if self.offset - self.checkpoint.offset >= CHECK_BYTES
            || self.last_flush.elapsed() >= CHECK_INTERVAL
        {
            self.flush_checkpoint(false)?;
        }
        Ok(self.offset)
    }

    pub fn pause(&mut self) -> Result<(), FileError> {
        self.flush_checkpoint(true)
    }

    // Periodic checkpoints survive a process exit without forcing a disk
    // barrier every 4 MiB. Explicit pause and final publication sync the file.
    fn flush_checkpoint(&mut self, sync: bool) -> Result<(), FileError> {
        let file = self.file.as_mut().ok_or(FileError::Io)?;
        file.flush()?;
        if sync {
            file.get_ref().sync_data()?;
        }
        if self.offset != self.checkpoint.offset {
            self.checkpoint.record(self.offset)?;
        }
        self.last_flush = Instant::now();
        Ok(())
    }

    pub fn set_digest(&mut self, digest: Option<[u8; 32]>) -> Result<(), FileError> {
        if self.mode.streaming(self.stamp.size) != digest.is_some() {
            self.cancel();
            return Err(FileError::Invalid);
        }
        self.final_digest = digest;
        Ok(())
    }

    pub fn commit(mut self, canceled: impl Fn() -> bool) -> Result<Option<String>, FileError> {
        self.verify(&canceled)?;
        self.publish(canceled)
    }

    fn verify(&mut self, canceled: &impl Fn() -> bool) -> Result<(), FileError> {
        if canceled() {
            return Err(FileError::Canceled);
        }
        let file = self.file.as_mut().ok_or(FileError::Io)?;
        file.flush()?;
        let expected = if self.mode.streaming(self.stamp.size) {
            self.final_digest
        } else {
            Some(self.stamp.sha256)
        };
        let actual: [u8; 32] = self.hasher.clone().finalize().into();
        if self.discard_on_drop
            || self.offset != self.stamp.size
            || self.hashed_offset != self.offset
            || file.get_ref().metadata()?.len() != self.offset
            || Some(actual) != expected
        {
            self.cancel();
            return Err(FileError::Changed);
        }
        file.get_ref().sync_all()?;
        if canceled() {
            return Err(FileError::Canceled);
        }
        Ok(())
    }

    fn publish(self, canceled: impl Fn() -> bool) -> Result<Option<String>, FileError> {
        self.publish_with(canceled, |dir, from, to| dir.hard_link(from, dir, to))
    }

    fn publish_with(
        mut self,
        canceled: impl Fn() -> bool,
        link: impl Fn(&Dir, &str, &str) -> io::Result<()>,
    ) -> Result<Option<String>, FileError> {
        if self.conflict == Conflict::Replace {
            match self.parent.symlink_metadata(&self.target) {
                Ok(meta) => {
                    if !regular(&meta) {
                        return Err(FileError::Conflict);
                    }
                    #[cfg(windows)]
                    require_listed_name(&self.parent, &self.target, &canceled)?;
                }
                Err(error) if error.kind() == io::ErrorKind::NotFound => {}
                Err(error) => return Err(error.into()),
            }
        }
        if canceled() {
            return Err(FileError::Canceled);
        }
        let from = &self.checkpoint.name;
        let meta = self.parent.symlink_metadata(from)?;
        if !regular(&meta)
            || file_identity(&meta) != self.checkpoint.identity
            || meta.len() != self.offset
        {
            self.cancel();
            return Err(FileError::Changed);
        }
        // Windows may disallow renaming an open handle. All policy and
        // identity checks above happen before releasing it.
        #[cfg(windows)]
        drop(self.file.take());
        if self.conflict == Conflict::Replace {
            crate::publish::rename(&self.parent, from, &self.target, true)?;
            self.discard_on_drop = true;
            return Ok(Some(self.target.clone()));
        }
        for index in 1..=256 {
            let name = collision_name(&self.target, index, true)?;
            match crate::publish::exclusive(
                &self.parent,
                from,
                &name,
                link(&self.parent, from, &name),
            ) {
                Ok(_) => {
                    self.discard_on_drop = true;
                    return Ok(Some(name));
                }
                Err(error) if error.kind() == io::ErrorKind::AlreadyExists => {
                    if self.conflict == Conflict::Skip {
                        self.discard_on_drop = true;
                        return Ok(None);
                    }
                }
                Err(error) => return Err(error.into()),
            }
        }
        Err(FileError::Conflict)
    }
}

impl Drop for Incoming {
    fn drop(&mut self) {
        if self.discard_on_drop || self.cancel_check.as_ref().is_some_and(|test| test()) {
            drop(self.file.take());
            let _ = crate::resume::remove_matching(
                &self.parent,
                &self.checkpoint.name,
                self.checkpoint.identity,
            );
            self.checkpoint.forget();
        } else if self.file.is_some() {
            // A crash may leave an uncheckpointed tail. Recovery truncates it.
            let _ = self.pause();
        }
    }
}

#[derive(Debug, Deserialize, Serialize)]
#[serde(tag = "state", rename_all = "snake_case")]
pub enum Opened {
    Writing { offset: u64 },
    Complete { name: Option<String> },
}

#[derive(Eq, PartialEq)]
struct Destination {
    id: u64,
    path: RelativePath,
    stamp: Stamp,
    conflict: Conflict,
}

struct CreatedDirectory {
    target: RelativePath,
    conflict: Conflict,
    name: Option<String>,
}

/// This state belongs to a single approved receiver, including its short reconnect window.
#[derive(Default)]
pub struct TransferStore {
    mode: TransferMode,
    peer: Option<String>,
    delivery: Option<Delivery>,
    reader: Option<Outgoing>,
    writer: Option<(Destination, Incoming)>,
    suspended: BTreeMap<u64, (Destination, Incoming)>,
    disconnected: BTreeMap<u64, (Destination, PendingCancel)>,
    committing: Option<(u64, Weak<AtomicBool>)>,
    committed: Option<(Destination, Option<String>)>,
    canceled_writer: Option<u64>,
    directories: BTreeMap<u64, CreatedDirectory>,
}

/// One consent covers exactly the submitted top-level names and file sizes.
/// Directory entries permit a subtree only below a folder this session created.
#[derive(Default)]
struct Delivery {
    session_inbox: bool,
    entries: Vec<(String, Option<u64>)>,
    claims: BTreeMap<u64, DeliveryClaim>,
    published: BTreeMap<u64, Option<String>>,
    // Actual names after conflict resolution, pinned by filesystem identity.
    // A folder that replaces one created by this delivery is unrelated.
    folders: BTreeMap<Vec<String>, (u64, u64)>,
}

struct DeliveryClaim {
    path: RelativePath,
    stamp: Option<Stamp>,
    conflict: Conflict,
}

fn parse_digest(bytes: &[u8]) -> Result<Option<[u8; 32]>, FileError> {
    if bytes.is_empty() {
        Ok(None)
    } else {
        Ok(Some(bytes.try_into().map_err(|_| FileError::Invalid)?))
    }
}

impl TransferStore {
    /// A display name or IP address is never a recovery identity.
    pub fn configure(&mut self, mode: TransferMode, peer: Option<String>) -> Result<(), FileError> {
        if (self.mode != mode || self.peer != peer)
            && (self.writer.is_some() || !self.suspended.is_empty() || self.committing.is_some())
        {
            return Err(FileError::Changed);
        }
        if self.peer != peer {
            self.disconnected.clear();
        }
        self.mode = mode;
        self.peer = peer;
        Ok(())
    }
    pub fn mode(&self) -> TransferMode {
        self.mode
    }

    /// The session may remain in the host's reconnect cache. Release staging
    /// locks immediately for verified peers so a freshly authorized session
    /// can also recover their bytes. Anonymous resumes need the live store.
    pub fn disconnect(&mut self) {
        self.reader = None;
        if self.peer.is_some() {
            let suspended = std::mem::take(&mut self.suspended).into_values();
            for (target, writer) in self.writer.take().into_iter().chain(suspended) {
                self.disconnected
                    .insert(target.id, (target, writer.checkpoint.pending_cancel()));
            }
        }
    }

    /// Append-only inbox for a single, explicitly consented live session.
    /// Recovery never grants access to another session's scope. No browsing,
    /// replacing or writing inside a directory we did not create.
    pub fn session_inbox() -> Self {
        Self {
            delivery: Some(Delivery {
                session_inbox: true,
                ..Default::default()
            }),
            ..Default::default()
        }
    }

    pub fn valid_delivery(entries: &[(String, Option<u64>)]) -> bool {
        (1..=32).contains(&entries.len())
            && entries.iter().all(|(name, size)| {
                RelativePath::default().child(name.clone()).is_ok()
                    && size.is_none_or(|size| size <= MAX_FILE_SIZE)
                    && !name
                        .chars()
                        .any(|c| matches!(c, '\u{202a}'..='\u{202e}' | '\u{2066}'..='\u{2069}'))
            })
    }

    pub fn bind_delivery(&mut self, entries: &[(String, Option<u64>)]) -> Result<(), FileError> {
        if !Self::valid_delivery(entries) {
            return Err(FileError::Invalid);
        }
        if let Some(existing) = &self.delivery {
            return if existing.entries == entries {
                Ok(())
            } else {
                Err(FileError::Denied)
            };
        }
        self.delivery = Some(Delivery {
            entries: entries.to_owned(),
            ..Default::default()
        });
        Ok(())
    }

    fn check_delivery(&mut self, request: &FileRequest) -> Result<(), FileError> {
        let Some(drop) = &mut self.delivery else {
            return Ok(());
        };
        let (id, path, stamp, conflict) = match request {
            FileRequest::Directory { id, path, conflict } => (*id, path, None, *conflict),
            FileRequest::WriteOpen {
                id,
                path,
                stamp,
                conflict,
            } => (*id, path, Some(stamp), *conflict),
            FileRequest::WriteBlock { .. }
            | FileRequest::Commit { .. }
            | FileRequest::Cancel { id: 1.. }
            | FileRequest::Suspend { id: 1.. } => return Ok(()),
            _ => return Err(FileError::Denied),
        };
        if conflict == Conflict::Replace {
            return Err(FileError::Denied);
        }
        path.validate()?;
        let (name, parent) = path.0.split_last().ok_or(FileError::Denied)?;
        if let Some(prior) = drop.claims.get(&id) {
            return if &prior.path == path
                && prior.stamp.as_ref() == stamp
                && prior.conflict == conflict
            {
                Ok(())
            } else {
                Err(FileError::Denied)
            };
        }
        if id == 0 || drop.claims.len() >= MAX_ITEMS {
            return Err(FileError::Limit);
        }
        if drop.session_inbox
            && (conflict != Conflict::KeepBoth
                || !Self::valid_delivery(&[(name.clone(), stamp.map(|s| s.size))]))
        {
            return Err(FileError::Denied);
        }
        if parent.is_empty() {
            if !drop.session_inbox {
                let size = stamp.map(|s| s.size);
                let approved = drop
                    .entries
                    .iter()
                    .filter(|(n, len)| n == name && *len == size)
                    .count();
                if drop
                    .claims
                    .values()
                    .filter(|claim| {
                        &claim.path == path && claim.stamp.as_ref().map(|s| s.size) == size
                    })
                    .count()
                    >= approved
                {
                    return Err(FileError::Denied);
                }
            }
        } else if !drop.folders.contains_key(parent) {
            return Err(FileError::Denied);
        }
        drop.claims.insert(
            id,
            DeliveryClaim {
                path: path.clone(),
                stamp: stamp.cloned(),
                conflict,
            },
        );
        Ok(())
    }

    pub fn install_reader(&mut self, reader: Outgoing) -> FileReply {
        let stamp = reader.stamp().clone();
        self.reader = Some(reader);
        FileReply::Source { stamp }
    }

    /// Cancel the current file operations while retaining completed uploads.
    pub fn abort_active(&mut self, pending_commit: Option<u64>) -> Option<u64> {
        self.reader = None;
        let writer = self.writer.take().map(|(target, mut writer)| {
            writer.cancel();
            target.id
        });
        let committing = self.committing.take().map(|(id, token)| {
            if let Some(cancellation) = token.upgrade() {
                cancellation.store(true, Ordering::Release);
            }
            id
        });
        let aborted = writer
            .or(committing)
            .or_else(|| pending_commit.filter(|id| self.completed(*id).is_none()));
        if let Some(id) = aborted {
            self.canceled_writer = Some(id);
        }
        aborted
    }

    /// Verify and flush an upload on a blocking worker without holding the
    /// store lock. Cancellation and publication are ordered by the same lock.
    pub fn commit_shared(
        transfers: &Mutex<Self>,
        id: u64,
        cancellation: &Arc<AtomicBool>,
        interrupted: impl Fn() -> bool,
    ) -> Result<FileReply, FileError> {
        Self::commit_shared_with_digest(transfers, id, cancellation, interrupted, &[])
    }

    pub fn commit_shared_with_digest(
        transfers: &Mutex<Self>,
        id: u64,
        cancellation: &Arc<AtomicBool>,
        interrupted: impl Fn() -> bool,
        digest: &[u8],
    ) -> Result<FileReply, FileError> {
        let canceled = || cancellation.load(Ordering::Acquire) || interrupted();
        let ticket = Arc::downgrade(cancellation);
        let (target, mut writer) = {
            let mut store = transfers.lock().map_err(|_| FileError::Io)?;
            if canceled() || store.canceled_writer == Some(id) {
                return Err(FileError::Canceled);
            }
            if let Some(reply) = store.completed(id) {
                return Ok(reply);
            }
            let pending = store.take_writer(id)?;
            store.committing = Some((id, ticket.clone()));
            pending
        };

        let verified = parse_digest(digest)
            .and_then(|digest| writer.set_digest(digest))
            .and_then(|()| writer.verify(&canceled));
        if matches!(verified, Err(FileError::Invalid)) {
            writer.cancel();
        }
        let mut store = transfers.lock().map_err(|_| FileError::Io)?;
        if store
            .committing
            .take_if(|(active, token)| *active == id && token.ptr_eq(&ticket))
            .is_none()
        {
            writer.cancel();
            return Err(FileError::Canceled);
        }
        verified?;
        let name = writer.publish(canceled)?;
        Ok(store.record_commit(target, name))
    }

    pub fn execute(
        &mut self,
        root: &Root,
        request: FileRequest,
        bytes: &[u8],
        canceled: impl Fn() -> bool,
    ) -> Result<(FileReply, Vec<u8>), FileError> {
        if canceled() {
            return Err(FileError::Canceled);
        }
        if !matches!(
            request,
            FileRequest::WriteBlock { .. } | FileRequest::Commit { .. }
        ) && !bytes.is_empty()
        {
            return Err(FileError::Invalid);
        }
        self.check_delivery(&request)?;
        if let FileRequest::WriteOpen { id, .. }
        | FileRequest::WriteBlock { id, .. }
        | FileRequest::Commit { id }
        | FileRequest::Suspend { id: id @ 1.. } = &request
            && self.canceled_writer == Some(*id)
        {
            return Err(FileError::Canceled);
        }
        let reply = match request {
            FileRequest::Stat { path } => FileReply::Stat {
                entry: root.stat(&path)?,
            },
            FileRequest::List { path, after } => FileReply::Page {
                page: root.page(&path, after.as_deref())?,
            },
            FileRequest::Directory { id, path, conflict } => FileReply::Directory {
                name: self.directory(root, id, path, conflict)?,
            },
            FileRequest::Rename { from, to } => {
                let writing = self.writer.is_some()
                    || !self.suspended.is_empty()
                    || self
                        .committing
                        .as_ref()
                        .is_some_and(|(_, token)| token.strong_count() > 0);
                root.rename(&from, &to, !writing, canceled)?;
                FileReply::Renamed
            }
            FileRequest::Delete { path } => {
                root.delete(&path, canceled)?;
                FileReply::Deleted
            }
            FileRequest::ReadOpen { path, expected } => {
                let reader = Outgoing::open_for(
                    root,
                    &path,
                    expected.as_ref(),
                    canceled,
                    |_| {},
                    self.mode,
                )?;
                self.install_reader(reader)
            }
            FileRequest::ReadBlock { offset } => {
                let reader = self.reader.as_mut().ok_or(FileError::Invalid)?;
                let block = reader.block_with_cancel(offset, &canceled)?;
                let reply = if offset + block.len() as u64 == reader.stamp.size
                    && let Some(sha256) = reader.finish(canceled)?
                {
                    FileReply::FinalBlock { offset, sha256 }
                } else {
                    FileReply::Block { offset }
                };
                return Ok((reply, block));
            }
            FileRequest::WriteOpen {
                id,
                path,
                stamp,
                conflict,
            } => {
                let target = Destination {
                    id,
                    path,
                    stamp,
                    conflict,
                };
                FileReply::Destination {
                    status: self.write_open(root, target, canceled)?,
                }
            }
            FileRequest::WriteBlock { id, offset } => {
                let (_, writer) = self
                    .writer
                    .as_mut()
                    .filter(|(target, _)| target.id == id)
                    .ok_or(FileError::Invalid)?;
                FileReply::Written {
                    offset: writer.append(offset, bytes)?,
                }
            }
            FileRequest::Commit { id } => self.commit(id, bytes, canceled)?,
            FileRequest::Suspend { id } => {
                if id == 0 {
                    self.reader = None;
                } else if !self.suspended.contains_key(&id) {
                    // Keep one active writer. Only a drained, explicitly
                    // suspended transfer can yield its slot to a new ID.
                    let mut writer = self.take_writer(id)?;
                    writer.1.pause()?;
                    self.suspended.insert(id, writer);
                }
                FileReply::Suspended
            }
            FileRequest::Cancel { id } => {
                // Publication and cancellation share the store lock. A late
                // cancel cannot undo a publish, even if its reply was lost.
                if id != 0
                    && let Some(reply) = self.completed(id)
                {
                    return Ok((reply, Vec::new()));
                }
                if let Some((target, ticket)) = self.disconnected.get(&id) {
                    let (parent, _) = self.destination_parent(root, &target.path)?;
                    ticket.discard(&parent)?;
                    self.disconnected.remove(&id);
                }
                if let Some((_, mut writer)) = self.suspended.remove(&id) {
                    writer.cancel();
                }
                if let Some((_, mut writer)) = self.writer.take_if(|(target, _)| target.id == id) {
                    writer.cancel();
                }
                if let Some((_, token)) = self.committing.take_if(|(active, _)| *active == id)
                    && let Some(cancellation) = token.upgrade()
                {
                    cancellation.store(true, Ordering::Release);
                }
                if id == 0 {
                    self.reader = None;
                }
                FileReply::Canceled
            }
        };
        Ok((reply, Vec::new()))
    }

    // Use the verified handle for creation as well, so another name lookup
    // cannot switch destinations after the identity check.
    fn destination_parent<'a>(
        &self,
        root: &Root,
        path: &'a RelativePath,
    ) -> Result<(Dir, &'a str), FileError> {
        let (parent, target) = root.parent(path)?;
        if let Some(delivery) = &self.delivery
            && let Some((_, parts)) = path.0.split_last()
            && !parts.is_empty()
        {
            let expected = delivery.folders.get(parts).ok_or(FileError::Denied)?;
            if file_identity(&parent.dir_metadata()?) != *expected {
                return Err(FileError::Changed);
            }
        }
        Ok((parent, target))
    }

    fn directory(
        &mut self,
        root: &Root,
        id: u64,
        path: RelativePath,
        conflict: Conflict,
    ) -> Result<Option<String>, FileError> {
        if let Some(created) = self.directories.get(&id) {
            if created.target != path || created.conflict != conflict {
                return Err(FileError::Changed);
            }
            return Ok(created.name.clone());
        }
        if self.directories.len() >= MAX_ITEMS {
            self.directories.pop_first();
        }
        let (parent, basename) = self.destination_parent(root, &path)?;
        let name = Root::create_directory_in(&parent, basename, conflict)?;
        if let Some(delivery) = &mut self.delivery
            && let Some(actual) = &name
        {
            let mut output = path.0.clone();
            *output.last_mut().ok_or(FileError::Invalid)? = actual.clone();
            let identity = file_identity(&open_child(&parent, actual)?.dir_metadata()?);
            delivery.folders.insert(output, identity);
        }
        self.directories.insert(
            id,
            CreatedDirectory {
                target: path,
                conflict,
                name: name.clone(),
            },
        );
        Ok(name)
    }

    fn write_open(
        &mut self,
        root: &Root,
        request: Destination,
        canceled: impl Fn() -> bool,
    ) -> Result<Opened, FileError> {
        if let Some(name) = self
            .delivery
            .as_ref()
            .and_then(|drop| drop.published.get(&request.id))
        {
            return Ok(Opened::Complete { name: name.clone() });
        }
        if let Some((target, name)) = &self.committed
            && target.id == request.id
        {
            if target != &request {
                return Err(FileError::Changed);
            }
            return Ok(Opened::Complete { name: name.clone() });
        }
        if let Some((_, token)) = &self.committing
            && token
                .upgrade()
                .is_some_and(|cancellation| !cancellation.load(Ordering::Acquire))
        {
            return Err(FileError::Limit);
        }
        self.committing = None;
        if let Some((target, writer)) = &self.writer {
            if target != &request {
                return Err(FileError::Changed);
            }
            return Ok(Opened::Writing {
                offset: writer.offset(),
            });
        }
        if let Some((target, writer)) = self.suspended.get(&request.id) {
            if target != &request {
                return Err(FileError::Changed);
            }
            let offset = writer.offset();
            self.writer = self.suspended.remove(&request.id);
            return Ok(Opened::Writing { offset });
        }
        if let Some((previous, _)) = self.disconnected.get(&request.id) {
            if previous != &request {
                return Err(FileError::Changed);
            }
        } else if self.suspended.len() + self.disconnected.len() >= MAX_TRANSFER_TASKS {
            return Err(FileError::Limit);
        }
        let (parent, target) = self.destination_parent(root, &request.path)?;
        let opened = Incoming::open_in(
            parent,
            &root.display_parent(&request.path),
            target,
            request.stamp.clone(),
            request.conflict,
            (self.mode, self.peer.as_deref()),
            canceled,
        )?;
        self.disconnected.remove(&request.id);
        match opened {
            Some(writer) => {
                let offset = writer.offset();
                self.writer = Some((request, writer));
                Ok(Opened::Writing { offset })
            }
            None => {
                self.record_commit(request, None);
                Ok(Opened::Complete { name: None })
            }
        }
    }

    fn commit(
        &mut self,
        id: u64,
        digest: &[u8],
        canceled: impl Fn() -> bool,
    ) -> Result<FileReply, FileError> {
        if let Some(reply) = self.completed(id) {
            return Ok(reply);
        }
        let (target, mut writer) = self.take_writer(id)?;
        if let Err(e) = parse_digest(digest).and_then(|digest| writer.set_digest(digest)) {
            writer.cancel();
            return Err(e);
        }
        let name = writer.commit(canceled)?;
        Ok(self.record_commit(target, name))
    }

    fn completed(&self, id: u64) -> Option<FileReply> {
        if let Some(name) = self
            .delivery
            .as_ref()
            .and_then(|drop| drop.published.get(&id))
        {
            return Some(FileReply::Complete { name: name.clone() });
        }
        let (target, name) = self.committed.as_ref()?;
        (target.id == id).then(|| FileReply::Complete { name: name.clone() })
    }

    fn take_writer(&mut self, id: u64) -> Result<(Destination, Incoming), FileError> {
        if self
            .writer
            .as_ref()
            .is_none_or(|(target, _)| target.id != id)
        {
            return Err(FileError::Invalid);
        }
        self.writer.take().ok_or(FileError::Invalid)
    }

    fn record_commit(&mut self, target: Destination, name: Option<String>) -> FileReply {
        if let Some(drop) = &mut self.delivery {
            drop.published.insert(target.id, name.clone());
        }
        self.committed = Some((target, name.clone()));
        FileReply::Complete { name }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn stamp(data: &[u8]) -> Stamp {
        Stamp {
            size: data.len() as u64,
            sha256: Sha256::digest(data).into(),
        }
    }

    fn output() -> RelativePath {
        RelativePath(vec!["output.bin".into()])
    }

    #[test]
    fn buffered_stream_hash_survives_rewinds_and_restarts() -> Result<(), Box<dyn std::error::Error>>
    {
        let directory = tempfile::tempdir()?;
        let root = Root::open(directory.path())?;
        let data: Vec<_> = (0..crate::STREAM_THRESHOLD as usize + 73)
            .map(|i| (i % 251) as u8)
            .collect();
        let path = RelativePath(vec!["source.bin".into()]);
        std::fs::write(directory.path().join("source.bin"), &data)?;
        let mode = TransferMode::NativeV3;
        let mut reader = Outgoing::open_for(&root, &path, None, || false, |_| {}, mode)?;
        let fingerprint = reader.stamp().clone();
        let full = stamp(&data).sha256;
        assert_ne!(fingerprint.sha256, full);
        assert!(reader.hasher.is_some());
        let open = || {
            Incoming::open_for(
                &root,
                &output(),
                fingerprint.clone(),
                Conflict::KeepBoth,
                mode,
                Some("peer-a"),
                || false,
            )
        };
        let mut writer = open()?.unwrap();
        for _ in 0..5 {
            let offset = writer.offset();
            writer.append(offset, &reader.block(offset)?)?;
        }
        let confirmed = writer.offset();
        drop(writer);
        let mut other = Incoming::open_for(
            &root,
            &output(),
            fingerprint.clone(),
            Conflict::KeepBoth,
            mode,
            Some("peer-b"),
            || false,
        )?
        .unwrap();
        assert_eq!(other.offset(), 0);
        other.cancel();
        drop(other);
        let mut writer = open()?.unwrap();
        assert_eq!(writer.offset(), confirmed);
        assert_eq!(writer.hashed_offset, confirmed);
        let mut reader =
            Outgoing::open_for(&root, &path, Some(&fingerprint), || false, |_| {}, mode)?;
        let replay = reader.block(confirmed)?;
        assert_eq!(reader.block(confirmed)?, replay);
        writer.append(confirmed, &replay)?;
        while writer.offset() < fingerprint.size {
            let offset = writer.offset();
            writer.append(offset, &reader.block(offset)?)?;
        }
        let digest = reader.finish(|| false)?;
        assert_eq!(digest, Some(full));
        writer.set_digest(digest)?;
        writer.commit(|| false)?;
        assert_eq!(std::fs::read(directory.path().join("output.bin"))?, data);
        assert_eq!(std::fs::read_dir(directory.path())?.count(), 2);
        Ok(())
    }

    #[test]
    fn replayed_cancel_only_discards_its_original_checkpoint()
    -> Result<(), Box<dyn std::error::Error>> {
        let directory = tempfile::tempdir()?;
        let root = Root::open(directory.path())?;
        let mut first = TransferStore::default();
        first.configure(TransferMode::Legacy, Some("device".into()))?;
        first.execute(&root, open(1, "file"), &[], || false)?;
        first.disconnect();
        first.execute(&root, FileRequest::Cancel { id: 1 }, &[], || false)?;
        assert_eq!(std::fs::read_dir(directory.path())?.count(), 0);
        first.execute(&root, open(2, "file"), &[], || false)?;
        first.disconnect();
        let mut next = TransferStore::default();
        next.configure(TransferMode::Legacy, Some("device".into()))?;
        next.execute(&root, open(3, "file"), &[], || false)?;
        next.disconnect();
        first.execute(&root, FileRequest::Cancel { id: 2 }, &[], || false)?;
        assert_eq!(std::fs::read_dir(directory.path())?.count(), 1);
        next.execute(&root, FileRequest::Cancel { id: 3 }, &[], || false)?;
        assert_eq!(std::fs::read_dir(directory.path())?.count(), 0);
        Ok(())
    }

    #[test]
    fn fresh_session_can_resume_while_disconnected_store_is_cached()
    -> Result<(), Box<dyn std::error::Error>> {
        let directory = tempfile::tempdir()?;
        let root = Root::open(directory.path())?;
        let request = |id| FileRequest::WriteOpen {
            id,
            path: output(),
            stamp: stamp(b"abcdef"),
            conflict: Conflict::Skip,
        };
        let mut cached = TransferStore::default();
        cached.configure(TransferMode::Legacy, Some("device".into()))?;
        cached.execute(&root, request(1), &[], || false)?;
        cached.execute(
            &root,
            FileRequest::WriteBlock { id: 1, offset: 0 },
            b"abc",
            || false,
        )?;
        let mut new = TransferStore::default();
        new.configure(TransferMode::Legacy, Some("device".into()))?;
        assert!(matches!(
            new.execute(&root, request(2), &[], || false),
            Err(FileError::Busy)
        ));
        cached.disconnect();
        assert!(matches!(
            new.execute(&root, request(2), &[], || false)?.0,
            FileReply::Destination {
                status: Opened::Writing { offset: 3 }
            }
        ));
        new.execute(
            &root,
            FileRequest::WriteBlock { id: 2, offset: 3 },
            b"def",
            || false,
        )?;
        new.execute(&root, FileRequest::Commit { id: 2 }, &[], || false)?;
        assert_eq!(
            std::fs::read(directory.path().join("output.bin"))?,
            b"abcdef"
        );
        Ok(())
    }

    #[test]
    fn abrupt_exit_recovers_only_the_durable_prefix() -> Result<(), Box<dyn std::error::Error>> {
        const CHILD: &str = "TWINSILL_PARTIAL_PROCESS_FIXTURE";
        let data = vec![0x4b; CHECK_BYTES as usize + BUFFER * 2];
        let mode = TransferMode::NativeV3;
        let open = |root: &Root| {
            Incoming::open_for(
                root,
                &output(),
                stamp(&data),
                Conflict::KeepBoth,
                mode,
                Some("restart-peer"),
                || false,
            )
        };
        if let Some(path) = std::env::var_os(CHILD) {
            let root = Root::open(std::path::Path::new(&path))?;
            let mut writer = open(&root)?.unwrap();
            for block in data.chunks(mode.block_size()) {
                writer.append(writer.offset(), block)?;
            }
            // Simulate process termination without any destructor or pause.
            std::mem::forget(writer);
            return Ok(());
        }
        let directory = tempfile::tempdir()?;
        let status = std::process::Command::new(std::env::current_exe()?)
            .args([
                "--exact",
                "transfer::tests::abrupt_exit_recovers_only_the_durable_prefix",
            ])
            .env(CHILD, directory.path())
            .output()?;
        assert!(status.status.success(), "{status:?}");
        let root = Root::open(directory.path())?;
        let mut writer = open(&root)?.unwrap();
        assert_eq!(writer.offset(), CHECK_BYTES);
        for block in data[CHECK_BYTES as usize..].chunks(mode.block_size()) {
            writer.append(writer.offset(), block)?;
        }
        writer.commit(|| false)?;
        assert_eq!(std::fs::read(directory.path().join("output.bin"))?, data);
        Ok(())
    }

    #[test]
    fn changed_source_and_wrong_digest_discard_the_partial()
    -> Result<(), Box<dyn std::error::Error>> {
        let directory = tempfile::tempdir()?;
        let root = Root::open(directory.path())?;
        let open = |data: &[u8]| {
            Incoming::open_for(
                &root,
                &output(),
                stamp(data),
                Conflict::Skip,
                TransferMode::Legacy,
                Some("peer"),
                || false,
            )
        };
        let mut first = open(b"abcd")?.unwrap();
        first.append(0, b"ab")?;
        drop(first);
        assert_eq!(std::fs::read_dir(directory.path())?.count(), 1);
        assert!(matches!(open(b"abce"), Err(FileError::Changed)));
        assert_eq!(std::fs::read_dir(directory.path())?.count(), 0);
        let mut corrupt = open(b"abcd")?.unwrap();
        corrupt.append(0, b"abce")?;
        assert_eq!(corrupt.commit(|| false), Err(FileError::Changed));
        assert_eq!(std::fs::read_dir(directory.path())?.count(), 0);
        Ok(())
    }

    #[test]
    fn legacy_hash_is_eager_and_eof_rechecks_buffered_source()
    -> Result<(), Box<dyn std::error::Error>> {
        let directory = tempfile::tempdir()?;
        let root = Root::open(directory.path())?;
        let path = directory.path().join("output.bin");
        let data = vec![6; crate::BLOCK + 1];
        std::fs::write(&path, &data)?;
        let mut reader = Outgoing::open(&root, &output(), None, || false)?;
        assert_eq!(reader.stamp(), &stamp(&data));
        assert_eq!(reader.block(0)?.len(), 12288);
        std::fs::OpenOptions::new()
            .append(true)
            .open(path)?
            .write_all(b"x")?;
        assert_eq!(reader.block(crate::BLOCK as u64), Err(FileError::Changed));
        assert!(!TransferMode::NativeV3.streaming(crate::STREAM_THRESHOLD));
        assert!(!TransferMode::Legacy.streaming(crate::STREAM_THRESHOLD + 1));
        Ok(())
    }

    #[test]
    fn unsupported_links_never_clobber_late_destinations() -> Result<(), Box<dyn std::error::Error>>
    {
        for conflict in [Conflict::KeepBoth, Conflict::Skip] {
            for occupied in [false, true] {
                let directory = tempfile::tempdir()?;
                let root = Root::open(directory.path())?;
                let mut writer =
                    Incoming::open(&root, &output(), stamp(b"new"), conflict)?.unwrap();
                writer.append(0, b"new")?;
                writer.verify(&|| false)?;
                let path = directory.path().join("output.bin");
                if occupied {
                    std::fs::write(&path, b"old")?;
                }
                let result = writer
                    .publish_with(|| false, |_, _, _| Err(io::ErrorKind::Unsupported.into()))?;
                if occupied {
                    assert_eq!(std::fs::read(&path)?, b"old");
                    if conflict == Conflict::Skip {
                        assert_eq!(result, None);
                        continue;
                    }
                    assert_eq!(result.as_deref(), Some("output (2).bin"));
                }
                assert_eq!(
                    std::fs::read(directory.path().join(result.unwrap()))?,
                    b"new"
                );
            }
        }
        Ok(())
    }

    #[test]
    fn missing_stream_commit_digest_is_not_a_valid_commit() -> Result<(), Box<dyn std::error::Error>>
    {
        let directory = tempfile::tempdir()?;
        let root = Root::open(directory.path())?;
        let mut store = TransferStore::default();
        store.configure(TransferMode::NativeV3, Some("fixture".into()))?;
        let mut request = open(4, "stream");
        if let FileRequest::WriteOpen { stamp, .. } = &mut request {
            stamp.size = crate::STREAM_THRESHOLD + 1;
        }
        store.execute(&root, request, &[], || false)?;
        assert!(matches!(
            store.execute(&root, FileRequest::Commit { id: 4 }, &[], || false),
            Err(FileError::Invalid)
        ));
        assert_eq!(std::fs::read_dir(directory.path())?.count(), 0);
        Ok(())
    }

    fn open(id: u64, name: &str) -> FileRequest {
        FileRequest::WriteOpen {
            id,
            path: RelativePath(vec![name.to_owned()]),
            stamp: Stamp {
                size: 0,
                sha256: Sha256::digest([]).into(),
            },
            conflict: Conflict::Skip,
        }
    }

    #[test]
    fn delivery_replays_the_same_file_but_denies_new_claims_and_changed_content()
    -> Result<(), Box<dyn std::error::Error>> {
        let directory = tempfile::tempdir()?;
        let root = Root::open(directory.path())?;
        let mut store = TransferStore::default();
        let entries = [("first".into(), Some(0)), ("second".into(), Some(0))];
        store.bind_delivery(&entries)?;
        for (id, name) in [(1, "first"), (2, "second")] {
            store.execute(&root, open(id, name), &[], || false)?;
            store.execute(&root, FileRequest::Commit { id }, &[], || false)?;
        }
        store.bind_delivery(&entries)?;
        assert!(store.bind_delivery(&[("third".into(), Some(0))]).is_err());
        assert!(
            matches!(store.execute(&root, FileRequest::Commit { id: 1 }, &[], || false)?,
            (FileReply::Complete { name: Some(name) }, _) if name == "first")
        );
        let mut changed = open(1, "first");
        if let FileRequest::WriteOpen { stamp, .. } = &mut changed {
            stamp.sha256[0] ^= 1;
        }
        for request in [
            changed,
            open(1, "second"),
            open(3, "first"),
            open(4, "third"),
        ] {
            assert!(matches!(
                store.execute(&root, request, &[], || false),
                Err(FileError::Denied)
            ));
        }
        assert_eq!(std::fs::read_dir(directory.path())?.count(), 2);
        Ok(())
    }

    #[test]
    fn session_inbox_keeps_copies_and_blocks_unrelated_operations()
    -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempfile::tempdir()?;
        let root = Root::open(dir.path())?;
        let mut store = TransferStore::session_inbox();
        std::fs::write(dir.path().join("说明.txt"), "original")?;
        let make = |id, conflict| {
            let mut request = open(id, "说明.txt");
            if let FileRequest::WriteOpen { conflict: c, .. } = &mut request {
                *c = conflict
            }
            request
        };
        for id in 1..=3 {
            store.execute(&root, make(id, Conflict::KeepBoth), &[], || false)?;
            store.execute(&root, FileRequest::Commit { id }, &[], || false)?;
        }
        assert_eq!(std::fs::read_dir(dir.path())?.count(), 4);
        let path = RelativePath(vec!["说明.txt".into()]);
        for req in [
            make(4, Conflict::Replace),
            make(5, Conflict::Skip),
            FileRequest::Stat { path: path.clone() },
            FileRequest::Delete { path },
        ] {
            assert!(matches!(
                store.execute(&root, req, &[], || false),
                Err(FileError::Denied)
            ));
        }
        assert_eq!(
            std::fs::read_to_string(dir.path().join("说明.txt"))?,
            "original"
        );
        Ok(())
    }

    #[test]
    fn delivery_only_writes_below_created_directories() -> Result<(), Box<dyn std::error::Error>> {
        let directory = tempfile::tempdir()?;
        std::fs::create_dir(directory.path().join("photos"))?;
        let root = Root::open(directory.path())?;
        let mut store = TransferStore::default();
        store.bind_delivery(&[("photos".into(), None)])?;
        let folder = FileRequest::Directory {
            id: 1,
            path: RelativePath(vec!["photos".into()]),
            conflict: Conflict::KeepBoth,
        };
        let (FileReply::Directory { name: Some(name) }, _) =
            store.execute(&root, folder, &[], || false)?
        else {
            panic!("expected a new folder")
        };
        assert_ne!(name, "photos");
        let child = |target: &str, policy| {
            let mut entry = open(2, "image");
            if let FileRequest::WriteOpen { path, conflict, .. } = &mut entry {
                path.0.insert(0, target.into());
                *conflict = policy;
            }
            entry
        };
        for entry in [
            child("photos", Conflict::KeepBoth),
            child(&name, Conflict::Replace),
        ] {
            assert!(matches!(
                store.execute(&root, entry, &[], || false),
                Err(FileError::Denied)
            ));
        }
        store.execute(&root, child(&name, Conflict::KeepBoth), &[], || false)?;
        store.execute(&root, FileRequest::Commit { id: 2 }, &[], || false)?;
        assert!(directory.path().join(name).join("image").exists());
        assert!(!directory.path().join("photos/image").exists());
        Ok(())
    }

    #[test]
    fn replaced_delivery_folder_cannot_receive_late_files_or_subfolders()
    -> Result<(), Box<dyn std::error::Error>> {
        for quick in [false, true] {
            let dir = tempfile::tempdir()?;
            let root = Root::open(dir.path())?;
            let mut store = if quick {
                TransferStore::session_inbox()
            } else {
                let mut store = TransferStore::default();
                store.bind_delivery(&[("photos".into(), None)])?;
                store
            };
            let create = |id, path| FileRequest::Directory {
                id,
                path: RelativePath(path),
                conflict: Conflict::KeepBoth,
            };
            store.execute(&root, create(1, vec!["photos".into()]), &[], || false)?;
            let folder = dir.path().join("photos");
            std::fs::rename(&folder, dir.path().join("moved"))?;
            std::fs::create_dir(&folder)?;
            let mut write = open(2, "late.txt");
            if let FileRequest::WriteOpen { path, conflict, .. } = &mut write {
                *conflict = Conflict::KeepBoth;
                path.0.insert(0, "photos".into());
            }
            for request in [write, create(3, vec!["photos".into(), "subfolder".into()])] {
                assert!(matches!(
                    store.execute(&root, request, &[], || false),
                    Err(FileError::Changed)
                ));
            }
            assert_eq!(std::fs::read_dir(&folder)?.count(), 0);
            assert_eq!(std::fs::read_dir(dir.path().join("moved"))?.count(), 0);
        }
        Ok(())
    }

    #[test]
    fn late_cancel_replays_published_name_without_disturbing_new_writer()
    -> Result<(), Box<dyn std::error::Error>> {
        let directory = tempfile::tempdir()?;
        let root = Root::open(directory.path())?;
        let mut store = TransferStore::default();
        store.execute(&root, open(1, "first"), &[], || false)?;
        store.execute(&root, FileRequest::Commit { id: 1 }, &[], || false)?;
        store.execute(&root, open(2, "next"), &[], || false)?;
        for _ in 0..2 {
            assert!(matches!(
                store.execute(&root, FileRequest::Cancel { id: 1 }, &[], || false)?,
                (FileReply::Complete { name: Some(name) }, data) if name == "first" && data.is_empty()
            ));
        }
        for id in [0, 2] {
            assert!(matches!(
                store.execute(&root, FileRequest::Cancel { id }, &[], || false)?,
                (FileReply::Canceled, _)
            ));
        }
        assert!(directory.path().join("first").exists());
        assert_eq!(std::fs::read_dir(directory.path())?.count(), 1);
        Ok(())
    }

    #[test]
    fn suspend_after_host_abort_reports_canceled_only_for_that_writer()
    -> Result<(), Box<dyn std::error::Error>> {
        let directory = tempfile::tempdir()?;
        let root = Root::open(directory.path())?;
        let mut store = TransferStore::default();
        store.execute(&root, open(1, "one"), &[], || false)?;
        assert_eq!(store.abort_active(None), Some(1));
        assert!(matches!(
            store.execute(&root, FileRequest::Suspend { id: 1 }, &[], || false),
            Err(FileError::Canceled)
        ));
        assert!(matches!(
            store.execute(&root, FileRequest::Suspend { id: 0 }, &[], || false)?,
            (FileReply::Suspended, _)
        ));
        assert_eq!(std::fs::read_dir(directory.path())?.count(), 0);
        Ok(())
    }

    #[test]
    fn suspended_writers_are_bounded_and_released_by_id() -> Result<(), Box<dyn std::error::Error>>
    {
        let directory = tempfile::tempdir()?;
        let root = Root::open(directory.path())?;
        let mut store = TransferStore::default();
        let mut request = |operation| {
            store
                .execute(&root, operation, &[], || false)
                .map(|(reply, _)| reply)
        };
        for id in 1..=MAX_TRANSFER_TASKS as u64 {
            request(open(id, &format!("file{id}")))?;
            for _ in 0..2 {
                assert!(matches!(
                    request(FileRequest::Suspend { id })?,
                    FileReply::Suspended
                ));
            }
        }
        assert!(matches!(request(open(1, "wrong")), Err(FileError::Changed)));
        let extra = MAX_TRANSFER_TASKS as u64 + 1;
        assert!(matches!(request(open(extra, "new")), Err(FileError::Limit)));
        request(FileRequest::Cancel { id: 1 })?;
        request(open(extra, "new"))?;
        for id in 2..=MAX_TRANSFER_TASKS as u64 {
            request(FileRequest::Cancel { id })?;
        }
        assert!(matches!(
            request(FileRequest::Commit { id: extra })?,
            FileReply::Complete { name: Some(_) }
        ));
        assert!(directory.path().join("new").is_file());
        assert_eq!(std::fs::read_dir(directory.path())?.count(), 1);
        Ok(())
    }

    #[cfg(windows)]
    #[test]
    fn protected_staging_file_rejects_short_alias_for_read_and_replace()
    -> Result<(), Box<dyn std::error::Error>> {
        let directory = tempfile::tempdir()?;
        let root = Root::open(directory.path())?;
        let name = ".nexdesk-staging-regression.part";
        let protected = directory.path().join(name);
        std::fs::write(&protected, b"in-progress upload")?;
        let stamp = Stamp {
            size: 0,
            sha256: Sha256::digest([]).into(),
        };
        let mut writer = Incoming::open(
            &root,
            &RelativePath(vec!["upload.txt".into()]),
            stamp.clone(),
            Conflict::Replace,
        )?
        .ok_or(FileError::Missing)?;

        let output = std::process::Command::new("cmd.exe")
            .args(["/D", "/C", "dir", "/X", "/A:-D"])
            .current_dir(directory.path())
            .output()?;
        assert!(output.status.success());
        let listing = String::from_utf8_lossy(&output.stdout);
        let alias = listing.lines().find_map(|line| {
            line.trim_end()
                .strip_suffix(name)?
                .split_ascii_whitespace()
                .last()
                .filter(|entry| entry.contains('~'))
        });
        let Some(alias) = alias else {
            eprintln!("No 8.3 alias on the test volume");
            return Ok(());
        };
        let path = RelativePath(vec![alias.into()]);
        assert!(matches!(root.stat(&path), Err(FileError::Denied)));
        assert!(matches!(
            Outgoing::open(&root, &path, None, || false),
            Err(FileError::Denied)
        ));
        for conflict in [Conflict::Replace, Conflict::KeepBoth, Conflict::Skip] {
            assert!(matches!(
                Incoming::open(&root, &path, stamp.clone(), conflict),
                Err(FileError::Denied)
            ));
        }

        // The commit must recheck the name after staging has already begun.
        writer.target = alias.into();
        assert_eq!(writer.commit(|| false), Err(FileError::Denied));
        assert_eq!(std::fs::read(&protected)?, b"in-progress upload");
        Ok(())
    }
}
