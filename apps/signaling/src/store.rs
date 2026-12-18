use std::{error::Error, io, net::IpAddr, path::Path, sync::Mutex};

use nexdesk_core::{DeviceId, rate_limit_key};
use ring::rand::{SecureRandom, SystemRandom};
use rusqlite::{Connection, OptionalExtension, params};

type Result<T> = std::result::Result<T, Box<dyn Error + Send + Sync>>;

const NEW_DEVICES_PER_HOUR: u32 = 10;

pub(crate) struct Registry(Mutex<Connection>);

pub(crate) enum Enrollment {
    Registered(DeviceId),
    Denied,
    Limited,
}

impl Registry {
    pub fn open(path: &Path) -> Result<Self> {
        let mut database = Connection::open(path)?;
        database.busy_timeout(std::time::Duration::from_secs(4))?;
        database.execute_batch(
            "PRAGMA journal_mode = WAL;
             CREATE TABLE IF NOT EXISTS device (
                id TEXT PRIMARY KEY,
                registration_key TEXT NOT NULL UNIQUE,
                fingerprint TEXT NOT NULL,
                revoked INTEGER NOT NULL DEFAULT 0
             );
             CREATE TABLE IF NOT EXISTS enrollment_log (
                source TEXT NOT NULL,
                created_at INTEGER NOT NULL
             );
             CREATE INDEX IF NOT EXISTS enrollment_source ON enrollment_log(source, created_at);
             CREATE INDEX IF NOT EXISTS enrollment_time ON enrollment_log(created_at);",
        )?;
        let transaction =
            database.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        if !transaction.column_exists(None, "device", "revoked_at")? {
            // Existing revocations have no reliable date. Start their retention period now.
            transaction.execute_batch(
                "ALTER TABLE device ADD COLUMN revoked_at INTEGER;
                 UPDATE device SET revoked_at=unixepoch() WHERE revoked != 0;",
            )?;
        }
        transaction.commit()?;
        Ok(Self(Mutex::new(database)))
    }

    pub fn register(
        &self,
        key: &str,
        identity: &str,
        can_enroll: bool,
        source: IpAddr,
    ) -> Result<Enrollment> {
        let mut database = self
            .0
            .lock()
            .map_err(|_| io::Error::other("registry unavailable"))?;
        let transaction =
            database.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let saved = transaction
            .query_row(
                "SELECT id, fingerprint, revoked FROM device WHERE registration_key = ?1",
                [key],
                |row| {
                    Ok((
                        row.get::<_, String>(0)?,
                        row.get::<_, String>(1)?,
                        row.get::<_, bool>(2)?,
                    ))
                },
            )
            .optional()?;
        if let Some((device, fingerprint, revoked)) = saved {
            return if fingerprint == identity && !revoked {
                Ok(Enrollment::Registered(device.parse()?))
            } else {
                Ok(Enrollment::Denied)
            };
        }
        let size: u32 =
            transaction.query_row("SELECT COUNT(*) FROM device", [], |row| row.get(0))?;
        if !can_enroll || size >= 10_000 {
            return Ok(Enrollment::Denied);
        }
        // Charge only new identities, atomically with insertion, even across restarts.
        let source = rate_limit_key(source).to_string();
        transaction.execute(
            "DELETE FROM enrollment_log WHERE created_at <= unixepoch()-3600",
            [],
        )?;
        let recent: u32 = transaction.query_row(
            "SELECT COUNT(*) FROM enrollment_log WHERE source=?1",
            [&source],
            |row| row.get(0),
        )?;
        if recent >= NEW_DEVICES_PER_HOUR {
            return Ok(Enrollment::Limited);
        }
        let random = SystemRandom::new();
        for _ in 0..16 {
            let mut bytes = [0; 8];
            random
                .fill(&mut bytes)
                .map_err(|_| io::Error::other("randomness unavailable"))?;
            let id = format!("{:09}", u64::from_le_bytes(bytes) % 1_000_000_000);
            let inserted = transaction.execute(
                "INSERT INTO device (id, registration_key, fingerprint) VALUES (?1, ?2, ?3)
                 ON CONFLICT(id) DO NOTHING",
                params![id, key, identity],
            )?;
            if inserted == 1 {
                transaction.execute(
                    "INSERT INTO enrollment_log(source, created_at) VALUES (?1, unixepoch())",
                    [&source],
                )?;
                transaction.commit()?;
                return Ok(Enrollment::Registered(id.parse()?));
            }
        }
        Err(io::Error::other("failed to allocate a device ID").into())
    }

    pub fn allowed(&self, device: &DeviceId) -> Result<bool> {
        let database = self
            .0
            .lock()
            .map_err(|_| io::Error::other("registry unavailable"))?;
        let allowed = database
            .query_row(
                "SELECT revoked = 0 FROM device WHERE id = ?1",
                [device.to_string()],
                |row| row.get(0),
            )
            .optional()?
            .unwrap_or(false);
        Ok(allowed)
    }

    pub fn revoke(&self, device: &DeviceId) -> Result<bool> {
        let database = self
            .0
            .lock()
            .map_err(|_| io::Error::other("registry unavailable"))?;
        let changed = database.execute(
            "UPDATE device SET revoked = 1, revoked_at = COALESCE(revoked_at, unixepoch()) WHERE id = ?1",
            [device.to_string()],
        )?;
        Ok(changed == 1)
    }

    pub fn prune_revoked(&self, days: u32) -> Result<usize> {
        let database = self
            .0
            .lock()
            .map_err(|_| io::Error::other("registry unavailable"))?;
        Ok(database.execute(
            "DELETE FROM device WHERE revoked != 0 AND revoked_at <= unixepoch() - ?1 * 86400",
            [days],
        )?)
    }

    pub fn backup(&self, to: &Path) -> Result<()> {
        let path = to
            .to_str()
            .ok_or_else(|| io::Error::other("backup path is not UTF-8"))?;
        let database = self
            .0
            .lock()
            .map_err(|_| io::Error::other("registry unavailable"))?;
        std::fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(to)?;
        if let Err(error) = database.execute("VACUUM main INTO ?1", [path]) {
            let _ = std::fs::remove_file(to);
            return Err(error.into());
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn enrollment_budget_survives_restart_and_exempts_reconnects() -> Result<()> {
        let tmp = tempfile::tempdir()?;
        let path = tmp.path().join("registry.db");
        let registry = Registry::open(&path)?;
        for i in 1..=NEW_DEVICES_PER_HOUR {
            let source = format!("2001:db8::{i}").parse()?;
            assert!(matches!(
                registry.register(&i.to_string(), "pin", true, source)?,
                Enrollment::Registered(_)
            ));
        }
        drop(registry);
        let registry = Registry::open(&path)?;
        let ip = "2001:db8::ff".parse()?;
        assert!(matches!(
            registry.register("extra", "pin", true, ip)?,
            Enrollment::Limited
        ));
        assert!(matches!(
            registry.register("1", "pin", false, ip)?,
            Enrollment::Registered(_)
        ));
        assert!(matches!(
            registry.register("other", "pin", true, "2001:db8:0:1::1".parse()?)?,
            Enrollment::Registered(_)
        ));
        registry
            .0
            .lock()
            .unwrap()
            .execute("UPDATE enrollment_log SET created_at=unixepoch()-3600", [])?;
        assert!(matches!(
            registry.register("extra", "pin", true, ip)?,
            Enrollment::Registered(_)
        ));
        Ok(())
    }

    #[test]
    fn pruning_migrates_old_revocations_and_preserves_live_devices() -> Result<()> {
        let tmp = tempfile::tempdir()?;
        let path = tmp.path().join("registry.db");
        Connection::open(&path)?.execute_batch(
            "CREATE TABLE device(id TEXT PRIMARY KEY, registration_key TEXT UNIQUE, fingerprint TEXT, revoked INTEGER DEFAULT 0);
             INSERT INTO device VALUES ('111111111','a','a',1),('222222222','b','b',0),('333333333','c','c',0);",
        )?;
        let registry = Registry::open(&path)?;
        assert_eq!(registry.prune_revoked(1)?, 0);
        registry.0.lock().unwrap().execute(
            "UPDATE device SET revoked_at=unixepoch()-86401 WHERE revoked=1",
            [],
        )?;
        registry.revoke(&"222222222".parse()?)?;
        assert_eq!(registry.prune_revoked(1)?, 1);
        assert_eq!(registry.prune_revoked(0)?, 1);
        assert!(registry.allowed(&"333333333".parse()?)?);
        Ok(())
    }

    #[test]
    fn backup_copies_the_registry_and_preserves_an_existing_destination() -> Result<()> {
        let tmp = tempfile::tempdir()?;
        let registry = Registry::open(&tmp.path().join("registry.sqlite3"))?;
        let Enrollment::Registered(device) =
            registry.register("test-public-key", "test-pin", true, "127.0.0.1".parse()?)?
        else {
            panic!("test device was not registered");
        };
        let destination = tmp.path().join("backup.sqlite3");
        registry.backup(&destination)?;
        let snapshot = std::fs::read(&destination)?;
        let backup =
            Connection::open_with_flags(&destination, rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY)?;
        let saved: (String, String, bool) = backup.query_row(
            "SELECT id, fingerprint, revoked FROM device WHERE id=?1",
            [device.to_string()],
            |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?)),
        )?;
        assert_eq!(saved, (device.to_string(), "test-pin".into(), false));
        assert_eq!(
            backup.query_row("PRAGMA integrity_check", [], |row| row.get::<_, String>(0))?,
            "ok"
        );
        drop(backup);
        let Err(error) = registry.backup(&destination) else {
            panic!("backup must refuse to overwrite a snapshot");
        };
        assert_eq!(
            error.downcast_ref::<io::Error>().map(io::Error::kind),
            Some(io::ErrorKind::AlreadyExists)
        );
        assert_eq!(std::fs::read(&destination)?, snapshot);
        Ok(())
    }
}
