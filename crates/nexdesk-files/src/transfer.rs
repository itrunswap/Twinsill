use std::{
    collections::BTreeMap,
    fmt::Write as _,
    io::{self, Read, Seek, SeekFrom, Write},
    sync::{
        Arc, Mutex, Weak,
        atomic::{AtomicBool, Ordering},
    },
};

use cap_fs_ext::{FollowSymlinks, OpenOptionsFollowExt};
use cap_std::{
    fs::{Dir, File, OpenOptions},
    time::SystemTime,
};
use ring::rand::{SecureRandom, SystemRandom};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};

#[cfg(windows)]
use crate::root::require_listed_name;
use crate::{
    BLOCK, Conflict, FileError, FileReply, FileRequest, MAX_FILE_SIZE, MAX_ITEMS,
    MAX_TRANSFER_TASKS, RelativePath, Root,
    root::{collision_name, file_identity, open_child, regular},
};

#[derive(Clone, Debug, Deserialize, Eq, PartialEq, Serialize)]
pub struct Stamp {
    pub size: u64,
    pub sha256: [u8; 32],
}

pub struct Outgoing {
    file: File,
    stamp: Stamp,
    modified: SystemTime,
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
        let mut file = root.source(path, &canceled)?;
        let before = file.metadata()?;
        if before.len() > MAX_FILE_SIZE {
            return Err(FileError::Limit);
        }
        let modified = before.modified()?;
        if expected.is_some_and(|previous| previous.size != before.len()) {
            return Err(FileError::Changed);
        }
        if canceled() {
            return Err(FileError::Canceled);
        }
        opened(before.len());
        let stamp = Stamp {
            size: before.len(),
            sha256: hash(&mut file, before.len(), canceled)?,
        };
        let source = Self {
            file,
            stamp,
            modified,
        };
        if expected.is_some_and(|previous| previous != &source.stamp) {
            return Err(FileError::Changed);
        }
        source.check()?;
        Ok(source)
    }

    pub fn stamp(&self) -> &Stamp {
        &self.stamp
    }

    pub fn block(&mut self, offset: u64) -> Result<Vec<u8>, FileError> {
        self.check()?;
        let left = self
            .stamp
            .size
            .checked_sub(offset)
            .ok_or(FileError::Invalid)?;
        let mut bytes = vec![0; left.min(BLOCK as u64) as usize];
        self.file.seek(SeekFrom::Start(offset))?;
        self.file.read_exact(&mut bytes)?;
        self.check()?;
        Ok(bytes)
    }

    fn check(&self) -> Result<(), FileError> {
        let meta = self.file.metadata()?;
        if !regular(&meta) || meta.len() != self.stamp.size || meta.modified()? != self.modified {
            return Err(FileError::Changed);
        }
        Ok(())
    }
}

pub struct Incoming {
    parent: Dir,
    target: String,
    temp: String,
    file: Option<File>,
    stamp: Stamp,
    offset: u64,
    conflict: Conflict,
}

impl Incoming {
    pub fn open(
        root: &Root,
        path: &RelativePath,
        stamp: Stamp,
        conflict: Conflict,
    ) -> Result<Option<Self>, FileError> {
        let (parent, target) = root.parent(path)?;
        Self::open_in(parent, target, stamp, conflict)
    }

    fn open_in(
        parent: Dir,
        target: &str,
        stamp: Stamp,
        conflict: Conflict,
    ) -> Result<Option<Self>, FileError> {
        if stamp.size > MAX_FILE_SIZE {
            return Err(FileError::Limit);
        }
        match parent.symlink_metadata(target) {
            Ok(existing) => {
                #[cfg(windows)]
                require_listed_name(&parent, target, &|| false)?;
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
        let mut random = [0; 16];
        SystemRandom::new()
            .fill(&mut random)
            .map_err(|_| FileError::Io)?;
        let mut temp = String::from(".nexdesk-");
        for byte in random {
            write!(temp, "{byte:02x}").map_err(|_| FileError::Io)?;
        }
        temp.push_str(".part");
        let mut options = OpenOptions::new();
        options
            .create_new(true)
            .read(true)
            .write(true)
            .follow(FollowSymlinks::No);
        let file = parent.open_with(&temp, &options)?;
        Ok(Some(Self {
            parent,
            target: target.to_owned(),
            temp,
            file: Some(file),
            stamp,
            offset: 0,
            conflict,
        }))
    }

    pub fn offset(&self) -> u64 {
        self.offset
    }

    pub fn append(&mut self, offset: u64, bytes: &[u8]) -> Result<u64, FileError> {
        if offset != self.offset
            || !(1..=BLOCK).contains(&bytes.len())
            || bytes.len() as u64 > self.stamp.size - self.offset
        {
            return Err(FileError::Changed);
        }
        let file = self.file.as_mut().ok_or(FileError::Io)?;
        file.seek(SeekFrom::Start(offset))?;
        if let Err(error) = file.write_all(bytes) {
            file.set_len(offset)?;
            return Err(error.into());
        }
        self.offset += bytes.len() as u64;
        Ok(self.offset)
    }

    pub fn commit(mut self, canceled: impl Fn() -> bool) -> Result<Option<String>, FileError> {
        self.verify(&canceled)?;
        self.publish(canceled)
    }

    fn verify(&mut self, canceled: &impl Fn() -> bool) -> Result<(), FileError> {
        let file = self.file.as_mut().ok_or(FileError::Io)?;
        if self.offset != self.stamp.size
            || file.metadata()?.len() != self.offset
            || hash(file, self.offset, canceled)? != self.stamp.sha256
        {
            return Err(FileError::Changed);
        }
        if canceled() {
            return Err(FileError::Canceled);
        }
        file.sync_all()?;
        Ok(())
    }

    fn publish(mut self, canceled: impl Fn() -> bool) -> Result<Option<String>, FileError> {
        if canceled() {
            return Err(FileError::Canceled);
        }
        let file = self.file.take().ok_or(FileError::Io)?;
        let meta = file.metadata()?;
        let staged = self.parent.symlink_metadata(&self.temp)?;
        if !regular(&staged)
            || cap_fs_ext::MetadataExt::ino(&meta) != cap_fs_ext::MetadataExt::ino(&staged)
            || cap_fs_ext::MetadataExt::dev(&meta) != cap_fs_ext::MetadataExt::dev(&staged)
        {
            return Err(FileError::Changed);
        }
        drop(file);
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
            self.parent.rename(&self.temp, &self.parent, &self.target)?;
            self.temp.clear();
            return Ok(Some(self.target.clone()));
        }
        for index in 1..=256 {
            let name = collision_name(&self.target, index, true)?;
            match self.parent.hard_link(&self.temp, &self.parent, &name) {
                Ok(()) => return Ok(Some(name)),
                Err(error) if error.kind() == io::ErrorKind::AlreadyExists => {
                    if self.conflict == Conflict::Skip {
                        return Ok(None);
                    }
                }
                Err(error)
                    if error.kind() == io::ErrorKind::Unsupported
                        || cfg!(windows) && matches!(error.raw_os_error(), Some(1 | 50)) =>
                {
                    // Replacing a name after checking it would race another writer.
                    return Err(FileError::UnsupportedDestination);
                }
                Err(error) => return Err(error.into()),
            }
        }
        Err(FileError::Conflict)
    }
}

impl Drop for Incoming {
    fn drop(&mut self) {
        drop(self.file.take());
        if !self.temp.is_empty() {
            let _ = self.parent.remove_file(&self.temp);
        }
    }
}

fn hash(file: &mut File, size: u64, canceled: impl Fn() -> bool) -> Result<[u8; 32], FileError> {
    let mut digest = Sha256::new();
    let mut buffer = vec![0; 128 * 1024];
    let mut left = size;
    file.seek(SeekFrom::Start(0))?;
    while left > 0 {
        if canceled() {
            return Err(FileError::Canceled);
        }
        let bytes = file.read(&mut buffer[..left.min(128 * 1024) as usize])?;
        if bytes == 0 {
            return Err(FileError::Changed);
        }
        digest.update(&buffer[..bytes]);
        left -= bytes as u64;
    }
    let mut trailing = [0];
    if file.read(&mut trailing)? != 0 {
        return Err(FileError::Changed);
    }
    Ok(digest.finalize().into())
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
    delivery: Option<Delivery>,
    reader: Option<Outgoing>,
    writer: Option<(Destination, Incoming)>,
    suspended: BTreeMap<u64, (Destination, Incoming)>,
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

impl TransferStore {
    /// Append-only inbox for a single, explicitly consented live session.
    /// Keep the same path, child-directory and idempotency guards as a
    /// standalone delivery. No browsing, replacing, resuming in another
    /// session or writing inside a directory we did not create.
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
        let writer = self.writer.take().map(|(target, _)| target.id);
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

        let verified = writer.verify(&canceled);
        let mut store = transfers.lock().map_err(|_| FileError::Io)?;
        if store
            .committing
            .take_if(|(active, token)| *active == id && token.ptr_eq(&ticket))
            .is_none()
        {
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
        if !matches!(request, FileRequest::WriteBlock { .. }) && !bytes.is_empty() {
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
                let reader = Outgoing::open(root, &path, expected.as_ref(), canceled)?;
                self.install_reader(reader)
            }
            FileRequest::ReadBlock { offset } => {
                let block = self
                    .reader
                    .as_mut()
                    .ok_or(FileError::Invalid)?
                    .block(offset)?;
                return Ok((FileReply::Block { offset }, block));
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
                    status: self.write_open(root, target)?,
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
            FileRequest::Commit { id } => self.commit(id, canceled)?,
            FileRequest::Suspend { id } => {
                if id == 0 {
                    self.reader = None;
                } else if !self.suspended.contains_key(&id) {
                    // Keep one active writer. Only a drained, explicitly
                    // suspended transfer can yield its slot to a new ID.
                    let writer = self.take_writer(id)?;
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
                self.suspended.remove(&id);
                if self
                    .writer
                    .as_ref()
                    .is_some_and(|(target, _)| target.id == id)
                {
                    self.writer = None;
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

    fn write_open(&mut self, root: &Root, request: Destination) -> Result<Opened, FileError> {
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
        if self.suspended.len() >= MAX_TRANSFER_TASKS {
            return Err(FileError::Limit);
        }
        let (parent, target) = self.destination_parent(root, &request.path)?;
        match Incoming::open_in(parent, target, request.stamp.clone(), request.conflict)? {
            Some(writer) => {
                self.writer = Some((request, writer));
                Ok(Opened::Writing { offset: 0 })
            }
            None => {
                self.record_commit(request, None);
                Ok(Opened::Complete { name: None })
            }
        }
    }

    fn commit(&mut self, id: u64, canceled: impl Fn() -> bool) -> Result<FileReply, FileError> {
        if let Some(reply) = self.completed(id) {
            return Ok(reply);
        }
        let (target, writer) = self.take_writer(id)?;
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
