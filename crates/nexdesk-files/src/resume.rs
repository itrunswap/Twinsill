//! The private index is shared by the agent and desktop. A peer never supplies
//! an on-disk staging name or a path used by the background reaper.
use std::{
    io,
    path::{Path, PathBuf},
    time::Duration,
};

use cap_fs_ext::{FollowSymlinks, OpenOptionsFollowExt};
use cap_std::fs::{Dir, File, OpenOptions};
use ring::rand::{SecureRandom, SystemRandom};
use rusqlite::{Connection, OpenFlags, OptionalExtension, params};
use sha2::{Digest, Sha256};

use crate::{
    Conflict, FileError, Stamp,
    root::{file_identity, pin_inbox_folder, regular},
};

fn location() -> Result<PathBuf, FileError> {
    let data = std::env::var_os("NEXDESK_DATA_DIR")
        .map(PathBuf::from)
        .or_else(|| {
            directories::ProjectDirs::from("dev", "NexDesk", "NexDesk")
                .map(|d| d.data_local_dir().to_owned())
        })
        .ok_or(FileError::Io)?;
    Ok(data.join(".nexdesk-transfers.sqlite3"))
}

fn sql<T>(result: rusqlite::Result<T>) -> Result<T, FileError> {
    result.map_err(|_| FileError::Io)
}

fn database(path: &Path) -> Result<Connection, FileError> {
    if let Some(parent) = path.parent() {
        std::fs::create_dir_all(parent)?;
    }
    let db = sql(Connection::open_with_flags(
        path,
        OpenFlags::default() | OpenFlags::SQLITE_OPEN_NOFOLLOW,
    ))?;
    sql(db.busy_timeout(Duration::from_secs(3)))?;
    // Simultaneous first opens (agent and desktop) can race to switch
    // journal mode. SQLite may return BUSY without using the busy handler.
    for attempt in 0..5 {
        match db.pragma_update(None, "journal_mode", "WAL") {
            Ok(()) => break,
            Err(e)
                if attempt < 4
                    && e.sqlite_error_code() == Some(rusqlite::ErrorCode::DatabaseBusy) =>
            {
                std::thread::sleep(Duration::from_millis(10 << attempt));
            }
            Err(_) => return Err(FileError::Io),
        }
    }
    sql(db.execute_batch("PRAGMA synchronous=NORMAL;
        CREATE TABLE IF NOT EXISTS partial (
            part TEXT PRIMARY KEY, folder TEXT NOT NULL, parent_id TEXT NOT NULL,
            file_id TEXT NOT NULL, target TEXT NOT NULL, peer BLOB,
            policy TEXT NOT NULL, size INTEGER NOT NULL, fingerprint BLOB NOT NULL,
            confirmed_offset INTEGER NOT NULL DEFAULT 0, created INTEGER NOT NULL DEFAULT (unixepoch()),
            generation INTEGER NOT NULL DEFAULT 0, updated INTEGER NOT NULL DEFAULT (unixepoch())
        );
        CREATE UNIQUE INDEX IF NOT EXISTS partial_owner ON partial(peer, folder, parent_id, target, policy);"))?;
    Ok(db)
}

fn identity(meta: &cap_std::fs::Metadata) -> String {
    let (dev, ino) = file_identity(meta);
    format!("{dev:x}.{ino:x}")
}

fn part_name() -> Result<String, FileError> {
    let mut bytes = [0; 16];
    SystemRandom::new()
        .fill(&mut bytes)
        .map_err(|_| FileError::Io)?;
    Ok(format!(".nexdesk-{:032x}.part", u128::from_be_bytes(bytes)))
}

fn valid_part(name: &str) -> bool {
    name.strip_prefix(".nexdesk-")
        .and_then(|s| s.strip_suffix(".part"))
        .is_some_and(|hex| hex.len() == 32 && hex.bytes().all(|b| b.is_ascii_hexdigit()))
}

fn open_part(
    parent: &Dir,
    name: &str,
    create: bool,
    expected: Option<&str>,
) -> Result<File, FileError> {
    if !valid_part(name) {
        return Err(FileError::Invalid);
    }
    if !create {
        let meta = parent.symlink_metadata(name)?;
        if !regular(&meta) || expected != Some(identity(&meta).as_str()) {
            return Err(FileError::Changed);
        }
    }
    let mut options = OpenOptions::new();
    options
        .read(true)
        .write(true)
        .create_new(create)
        .follow(FollowSymlinks::No);
    #[cfg(unix)]
    {
        use cap_std::fs::OpenOptionsExt;
        options.mode(0o600);
    }
    let file = parent.open_with(name, &options)?.into_std();
    match file.try_lock() {
        Ok(()) => {}
        Err(std::fs::TryLockError::WouldBlock) => return Err(FileError::Busy),
        Err(std::fs::TryLockError::Error(e))
            if create && e.kind() == io::ErrorKind::Unsupported => {}
        Err(std::fs::TryLockError::Error(e)) => return Err(e.into()),
    }
    let file = File::from_std(file);
    let meta = file.metadata()?;
    if !regular(&meta) || expected.is_some_and(|id| id != identity(&meta)) {
        return Err(FileError::Changed);
    }
    Ok(file)
}

// A cancel queued while disconnected may arrive after a different session
// has reopened the same file. Only the original generation may be discarded.
pub(crate) struct PendingCancel {
    name: String,
    generation: u64,
    id: (u64, u64),
}

impl PendingCancel {
    pub fn discard(&self, parent: &Dir) -> Result<(), FileError> {
        let db = database(&location()?)?;
        let expected = format!("{:x}.{:x}", self.id.0, self.id.1);
        let file = match open_part(parent, &self.name, false, Some(&expected)) {
            Ok(file) => file,
            Err(FileError::Missing | FileError::Busy | FileError::Changed) => return Ok(()),
            Err(e) => return Err(e),
        };
        let current: bool = sql(db.query_row(
            "SELECT EXISTS(SELECT 1 FROM partial WHERE part=?1 AND generation=?2 AND parent_id=?3)",
            params![
                self.name,
                self.generation,
                identity(&parent.dir_metadata()?)
            ],
            |row| row.get(0),
        ))?;
        if current {
            remove_matching(parent, &self.name, self.id)?;
            forget(&db, &self.name)?;
        }
        drop(file);
        Ok(())
    }
}

pub(crate) struct Checkpoint {
    db: Connection,
    generation: u64,
    pub name: String,
    pub offset: u64,
    pub identity: (u64, u64),
}

impl Checkpoint {
    pub fn pending_cancel(&self) -> PendingCancel {
        PendingCancel {
            name: self.name.clone(),
            generation: self.generation,
            id: self.identity,
        }
    }

    pub fn acquire(
        parent: &Dir,
        folder: &str,
        target: &str,
        stamp: &Stamp,
        conflict: Conflict,
        peer: Option<&str>,
    ) -> Result<(Self, File), FileError> {
        let db = database(&location()?)?;
        Self::acquire_in(db, parent, folder, target, stamp, conflict, peer)
    }

    fn acquire_in(
        db: Connection,
        parent: &Dir,
        folder: &str,
        target: &str,
        stamp: &Stamp,
        conflict: Conflict,
        peer: Option<&str>,
    ) -> Result<(Self, File), FileError> {
        // NULL never matches NULL: anonymous clients cannot claim another session's bytes.
        let peer = peer
            .filter(|v| !v.is_empty())
            .map(|key| Sha256::digest(key.as_bytes()).to_vec());
        let policy = format!("{conflict:?}");
        let parent_id = identity(&parent.dir_metadata()?);
        let saved = sql(db
            .query_row(
                "SELECT part,file_id,confirmed_offset,size,fingerprint FROM partial
             WHERE peer=?1 AND folder=?2 AND parent_id=?3 AND target=?4 AND policy=?5",
                params![peer, folder, parent_id, target, policy],
                |row| {
                    Ok((
                        row.get::<_, String>(0)?,
                        row.get::<_, String>(1)?,
                        row.get::<_, u64>(2)?,
                        row.get::<_, u64>(3)?,
                        row.get::<_, Vec<u8>>(4)?,
                    ))
                },
            )
            .optional())?;
        if let Some((name, file_id, offset, size, fingerprint)) = saved {
            match open_part(parent, &name, false, Some(&file_id)) {
                Ok(file) => {
                    // Recheck the row after acquiring the file lock. Another
                    // process may have updated its checkpoint in the meantime.
                    let generation = sql(db
                        .query_row(
                            "UPDATE partial SET generation=generation+1,updated=unixepoch()
                         WHERE part=?1 AND confirmed_offset=?2 RETURNING generation",
                            params![name, offset],
                            |row| row.get::<_, u64>(0),
                        )
                        .optional())?
                    .ok_or(FileError::Busy)?;
                    let meta = file.metadata()?;
                    if stamp.size != size
                        || fingerprint != stamp.sha256
                        || offset > size
                        || meta.len() < offset
                    {
                        remove_matching(parent, &name, file_identity(&meta))?;
                        forget(&db, &name)?;
                        return Err(FileError::Changed);
                    }
                    if meta.len() != offset {
                        file.set_len(offset)?;
                    }
                    let state = Self {
                        db,
                        generation,
                        name,
                        offset,
                        identity: file_identity(&meta),
                    };
                    return Ok((state, file));
                }
                Err(FileError::Missing) => forget(&db, &name)?,
                Err(FileError::Changed) => {
                    // A replacement at the old path is never ours to delete.
                    forget(&db, &name)?;
                    return Err(FileError::Changed);
                }
                Err(e) => return Err(e),
            }
        }
        let name = part_name()?;
        let file = open_part(parent, &name, true, None)?;
        let meta = file.metadata()?;
        let id = file_identity(&meta);
        if let Err(e) = db.execute(
            "INSERT INTO partial(part,folder,parent_id,file_id,target,peer,policy,size,fingerprint)
             VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9)",
            params![
                name,
                folder,
                parent_id,
                identity(&meta),
                target,
                peer,
                policy,
                stamp.size,
                stamp.sha256.as_slice()
            ],
        ) {
            drop(file);
            let _ = remove_matching(parent, &name, id);
            return Err(
                if e.sqlite_error_code() == Some(rusqlite::ErrorCode::ConstraintViolation) {
                    FileError::Busy
                } else {
                    FileError::Io
                },
            );
        }
        Ok((
            Self {
                db,
                name,
                generation: 0,
                offset: 0,
                identity: id,
            },
            file,
        ))
    }

    pub fn record(&mut self, offset: u64) -> Result<(), FileError> {
        if sql(self.db.execute(
            "UPDATE partial SET confirmed_offset=?1,updated=unixepoch() WHERE part=?2",
            params![offset, self.name],
        ))? != 1
        {
            return Err(FileError::Changed);
        }
        self.offset = offset;
        Ok(())
    }

    pub fn forget(&self) {
        let _ = forget(&self.db, &self.name);
    }
}

fn forget(db: &Connection, name: &str) -> Result<(), FileError> {
    sql(db.execute("DELETE FROM partial WHERE part=?1", [name]))?;
    Ok(())
}

pub(crate) fn remove_matching(parent: &Dir, name: &str, id: (u64, u64)) -> Result<(), FileError> {
    let meta = parent.symlink_metadata(name)?;
    if !valid_part(name) || !meta.is_file() || file_identity(&meta) != id {
        return Err(FileError::Changed);
    }
    parent.remove_file(name)?;
    Ok(())
}

/// Only visit indexed staging files. Never recurse through a user's drives,
/// follow a redirected leaf or remove a file that is still open for transfer.
pub fn cleanup_stale_transfers() -> Result<usize, FileError> {
    let path = location()?;
    if !path.is_file() {
        return Ok(0);
    }
    cleanup(&database(&path)?)
}

fn cleanup(db: &Connection) -> Result<usize, FileError> {
    let mut stmt = sql(db.prepare(
        "SELECT part,folder,parent_id,file_id FROM partial WHERE updated < unixepoch() - 7*86400",
    ))?;
    let stale = sql(sql(stmt.query_map([], |row| {
        Ok((
            row.get::<_, String>(0)?,
            row.get::<_, String>(1)?,
            row.get::<_, String>(2)?,
            row.get::<_, String>(3)?,
        ))
    }))?
    .collect::<Result<Vec<_>, _>>())?;
    drop(stmt);
    let mut removed = 0;
    for (name, folder, parent_id, file_id) in stale {
        let Ok(parent) = pin_inbox_folder(Path::new(&folder), false) else {
            continue;
        };
        if identity(&parent.dir_metadata()?) != parent_id {
            continue;
        }
        match open_part(&parent, &name, false, Some(&file_id)) {
            Ok(file) => {
                let still_stale: bool = sql(db.query_row(
                    "SELECT EXISTS(SELECT 1 FROM partial WHERE part=?1 AND updated < unixepoch()-7*86400)",
                    [&name],
                    |row| row.get(0),
                ))?;
                if !still_stale {
                    continue;
                }
                let id = file_identity(&file.metadata()?);
                if remove_matching(&parent, &name, id).is_err() {
                    continue;
                }
                removed += 1;
            }
            Err(FileError::Missing) => {}
            Err(_) => continue,
        }
        forget(db, &name)?;
    }
    Ok(removed)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reaper_only_removes_expired_unlocked_registered_parts()
    -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempfile::tempdir()?;
        let db_path = dir.path().join("fixture.sqlite3");
        let db = database(&db_path)?;
        let parent = pin_inbox_folder(dir.path(), false)?;
        let create = |target: &str| {
            Checkpoint::acquire_in(
                database(&db_path)?,
                &parent,
                dir.path().to_str().unwrap(),
                target,
                &Stamp {
                    size: 2,
                    sha256: [0; 32],
                },
                Conflict::Skip,
                Some("peer"),
            )
        };
        let (old, closed) = create("old")?;
        drop(closed);
        let (active, held) = create("active")?;
        let (new, closed) = create("new")?;
        drop(closed);
        db.execute(
            "UPDATE partial SET updated=unixepoch()-8*86400 WHERE target <> 'new'",
            [],
        )?;
        let unrelated = dir.path().join(".nexdesk-user.part");
        std::fs::write(&unrelated, b"unrelated")?;
        assert_eq!(cleanup(&db)?, 1);
        assert!(!dir.path().join(old.name).exists());
        assert!(dir.path().join(&active.name).exists());
        assert!(dir.path().join(new.name).exists());
        drop(held);
        assert_eq!(cleanup(&db)?, 1);
        assert_eq!(std::fs::read(unrelated)?, b"unrelated");
        assert_eq!(
            db.query_row("SELECT count(*) FROM partial", [], |row| row
                .get::<_, usize>(0))?,
            1
        );
        Ok(())
    }
}
