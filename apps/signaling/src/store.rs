use std::{
    collections::HashMap,
    error::Error,
    io,
    net::IpAddr,
    path::Path,
    sync::{
        Mutex, RwLock,
        atomic::{AtomicU64, Ordering::Relaxed},
    },
    time::{Instant, SystemTime, UNIX_EPOCH},
};

use super::HEARTBEAT;
use nexdesk_core::{DeviceId, rate_limit_key};
use ring::rand::{SecureRandom, SystemRandom};
use rusqlite::{Connection, OptionalExtension, params};

type Result<T> = std::result::Result<T, Box<dyn Error + Send + Sync>>;

const NEW_DEVICES_PER_HOUR: u32 = 10;

pub(crate) struct Registry {
    database: Mutex<Connection>,
    cache: RwLock<DeviceCache>,
    refresh_failures: AtomicU64,
}

struct DeviceCache {
    version: i64,
    checked: Instant,
    checked_at: SystemTime,
    // Keep active IDs too so a revoked row pruned between polls stays denied.
    revoked: HashMap<DeviceId, bool>,
}

impl DeviceCache {
    fn load(database: &Connection, version: i64) -> Result<Self> {
        let mut statement = database.prepare("SELECT id, revoked FROM device")?;
        let mut rows = statement.query([])?;
        let mut revoked = HashMap::new();
        while let Some(row) = rows.next()? {
            revoked.insert(row.get::<_, String>(0)?.parse()?, row.get(1)?);
        }
        Ok(Self {
            version,
            revoked,
            checked: Instant::now(),
            checked_at: SystemTime::now(),
        })
    }

    fn version(database: &Connection) -> rusqlite::Result<i64> {
        database.query_row("PRAGMA data_version", [], |row| row.get(0))
    }
}

#[derive(serde::Serialize)]
pub(crate) struct Readiness {
    pub ok: bool,
    pub protocol: u16,
    cache_age_ms: Option<u128>,
    last_refresh_unix_ms: Option<u128>,
    refresh_failures: u64,
}

pub(crate) enum Enrollment {
    Registered(DeviceId),
    Denied,
    KeyRequired,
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
        let cache = DeviceCache::load(&database, DeviceCache::version(&database)?)?;
        Ok(Self {
            database: Mutex::new(database),
            cache: RwLock::new(cache),
            refresh_failures: AtomicU64::new(0),
        })
    }

    pub fn register(
        &self,
        key: &str,
        identity: &str,
        can_enroll: bool,
        source: IpAddr,
    ) -> Result<Enrollment> {
        let mut database = self
            .database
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
                self.mark_registered(device.parse()?)
            } else {
                Ok(Enrollment::Denied)
            };
        }
        let size: u32 =
            transaction.query_row("SELECT COUNT(*) FROM device", [], |row| row.get(0))?;
        if size >= 10_000 {
            return Ok(Enrollment::Limited);
        }
        // Charge only new identities, atomically with insertion, even across restarts.
        let source = rate_limit_key(source).to_string();
        // Return the quota even on the keyless retry after a lost reply.
        // Do not request a new one-shot key until a slot is available.
        let recent: u32 = transaction.query_row(
            "SELECT COUNT(*) FROM enrollment_log WHERE source=?1 AND created_at > unixepoch()-3600",
            [&source],
            |row| row.get(0),
        )?;
        if recent >= NEW_DEVICES_PER_HOUR {
            return Ok(Enrollment::Limited);
        }
        if !can_enroll {
            return Ok(Enrollment::KeyRequired);
        }
        transaction.execute(
            "DELETE FROM enrollment_log WHERE created_at <= unixepoch()-3600",
            [],
        )?;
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
                return self.mark_registered(id.parse()?);
            }
        }
        Err(io::Error::other("failed to allocate a device ID").into())
    }

    fn mark_registered(&self, device: DeviceId) -> Result<Enrollment> {
        self.cache
            .write()
            .map_err(|_| io::Error::other("cache unavailable"))?
            .revoked
            .insert(device.clone(), false);
        Ok(Enrollment::Registered(device))
    }

    pub fn ready(&self) -> bool {
        self.cache
            .read()
            .is_ok_and(|value| value.checked.elapsed() < HEARTBEAT)
    }

    #[cfg(test)]
    pub fn expire(&self) {
        self.cache.write().unwrap().checked -= HEARTBEAT;
    }

    pub fn readiness(&self) -> Readiness {
        // Avoid the SQLite mutex. A blocked refresh must itself make the
        // readiness check fail once the heartbeat budget expires.
        let cache = self.cache.read().ok();
        let age = cache.as_ref().map(|value| value.checked.elapsed());
        Readiness {
            ok: age.is_some_and(|value| value < HEARTBEAT),
            protocol: nexdesk_directory::PROTOCOL_VERSION,
            cache_age_ms: age.map(|value| value.as_millis()),
            last_refresh_unix_ms: cache
                .as_ref()
                .and_then(|value| value.checked_at.duration_since(UNIX_EPOCH).ok())
                .map(|value| value.as_millis()),
            refresh_failures: self.refresh_failures.load(Relaxed),
        }
    }

    pub fn allowed(&self, device: &DeviceId) -> io::Result<bool> {
        let cache = self
            .cache
            .read()
            .map_err(|_| io::Error::other("cache unavailable"))?;
        if cache.checked.elapsed() >= HEARTBEAT {
            return Err(io::Error::other("device revocation cache is stale"));
        }
        Ok(cache.revoked.get(device) == Some(&false))
    }

    // SQLite changes data_version only for commits made by another connection.
    // Serialize reloads with local writes, but never hold the cache lock over SQL.
    pub fn refresh(&self) -> Result<()> {
        self.refresh_cache().inspect_err(|_| {
            self.refresh_failures.fetch_add(1, Relaxed);
        })
    }

    fn refresh_cache(&self) -> Result<()> {
        let database = self
            .database
            .lock()
            .map_err(|_| io::Error::other("registry unavailable"))?;
        let version = DeviceCache::version(&database)?;
        {
            let mut cache = self
                .cache
                .write()
                .map_err(|_| io::Error::other("cache unavailable"))?;
            if cache.version == version {
                cache.checked = Instant::now();
                cache.checked_at = SystemTime::now();
                return Ok(());
            }
        }
        self.reload(&database, version)
    }

    fn reload(&self, database: &Connection, version: i64) -> Result<()> {
        let updated = DeviceCache::load(database, version)?;
        *self
            .cache
            .write()
            .map_err(|_| io::Error::other("cache unavailable"))? = updated;
        Ok(())
    }

    pub fn checkpoint(&self) -> Result<()> {
        let database = self
            .database
            .lock()
            .map_err(|_| io::Error::other("registry unavailable"))?;
        let busy: i64 =
            database.query_row("PRAGMA wal_checkpoint(TRUNCATE)", [], |row| row.get(0))?;
        if busy != 0 {
            return Err(io::Error::other("registry WAL checkpoint busy").into());
        }
        Ok(())
    }

    pub fn revoke(&self, device: &DeviceId) -> Result<bool> {
        let database = self
            .database
            .lock()
            .map_err(|_| io::Error::other("registry unavailable"))?;
        let changed = database.execute(
            "UPDATE device SET revoked = 1, revoked_at = COALESCE(revoked_at, unixepoch()) WHERE id = ?1",
            [device.to_string()],
        )?;
        if changed == 1 {
            self.cache
                .write()
                .map_err(|_| io::Error::other("cache unavailable"))?
                .revoked
                .insert(device.clone(), true);
        }
        Ok(changed == 1)
    }

    pub fn prune_revoked(&self, days: u32) -> Result<usize> {
        let database = self
            .database
            .lock()
            .map_err(|_| io::Error::other("registry unavailable"))?;
        let count = database.execute(
            "DELETE FROM device WHERE revoked != 0 AND revoked_at <= unixepoch() - ?1 * 86400",
            [days],
        )?;
        self.reload(&database, DeviceCache::version(&database)?)?;
        Ok(count)
    }

    pub fn backup(&self, to: &Path) -> Result<()> {
        let path = to
            .to_str()
            .ok_or_else(|| io::Error::other("backup path is not UTF-8"))?;
        let database = self
            .database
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
    fn enrollment_is_only_required_for_new_devices() -> Result<()> {
        let tmp = tempfile::tempdir()?;
        let registry = Registry::open(&tmp.path().join("registry.db"))?;
        let ip = "127.0.0.1".parse()?;
        assert!(matches!(
            registry.register("key", "pin", false, ip)?,
            Enrollment::KeyRequired
        ));
        let Enrollment::Registered(id) = registry.register("key", "pin", true, ip)? else {
            panic!("registration failed")
        };
        assert!(
            matches!(registry.register("key", "pin", false, ip)?, Enrollment::Registered(known) if known == id)
        );
        assert!(matches!(
            registry.register("key", "different", true, ip)?,
            Enrollment::Denied
        ));
        registry.revoke(&id)?;
        for valid in [false, true] {
            assert!(matches!(
                registry.register("key", "pin", valid, ip)?,
                Enrollment::Denied
            ));
        }
        Ok(())
    }

    #[test]
    fn heartbeat_tracks_admin_commits_and_pruned_ids_without_sql() -> Result<()> {
        let tmp = tempfile::tempdir()?;
        let path = tmp.path().join("registry.db");
        let registry = Registry::open(&path)?;
        let Enrollment::Registered(device) =
            registry.register("key", "pin", true, "127.0.0.1".parse()?)?
        else {
            panic!("registration failed")
        };
        {
            let _held = registry.database.lock().unwrap();
            assert!(registry.allowed(&device)?);
        }
        registry.cache.write().unwrap().checked -= HEARTBEAT;
        assert!(registry.allowed(&device).is_err());
        registry.refresh()?;
        assert!(registry.allowed(&device)?);
        let admin = Registry::open(&path)?;
        assert!(admin.revoke(&device)?);
        assert!(!admin.allowed(&device)?);
        assert!(!Registry::open(&path)?.allowed(&device)?);
        registry.refresh()?;
        assert!(!registry.allowed(&device)?);
        Connection::open(&path)?.execute("UPDATE device SET revoked=0, revoked_at=NULL", [])?;
        registry.refresh()?;
        assert!(registry.allowed(&device)?);
        admin.revoke(&device)?;
        assert_eq!(admin.prune_revoked(0)?, 1);
        registry.refresh()?;
        assert!(!registry.allowed(&device)?);
        assert!(!admin.allowed(&device)?);
        registry.checkpoint()?;
        assert_eq!(tmp.path().join("registry.db-wal").metadata()?.len(), 0);
        Ok(())
    }

    #[test]
    fn failed_refresh_keeps_the_last_success_only_until_expiration() -> Result<()> {
        let tmp = tempfile::tempdir()?;
        let path = tmp.path().join("registry.db");
        let registry = Registry::open(&path)?;
        let source = "127.0.0.1".parse()?;
        let Enrollment::Registered(device) = registry.register("key", "pin", true, source)? else {
            panic!("registration failed")
        };
        let original = registry.readiness();
        assert!(original.ok && original.last_refresh_unix_ms.is_some());
        let admin = Connection::open(&path)?;
        admin.execute(
            "INSERT INTO device (id, registration_key, fingerprint) VALUES ('bad', 'bad', 'bad')",
            [],
        )?;
        assert!(registry.refresh().is_err());
        assert!(registry.allowed(&device)?);
        registry.expire();
        assert!(registry.refresh().is_err());
        let stale = registry.readiness();
        assert!(!stale.ok && !registry.ready());
        assert_eq!(stale.refresh_failures, 2);
        assert!(stale.cache_age_ms.unwrap() >= HEARTBEAT.as_millis());
        assert_eq!(stale.last_refresh_unix_ms, original.last_refresh_unix_ms);
        assert!(registry.allowed(&device).is_err());
        admin.execute("DELETE FROM device WHERE id='bad'", [])?;
        registry.refresh()?;
        assert!(registry.ready() && registry.allowed(&device)?);
        assert!(
            matches!(registry.register("key", "pin", false, source)?, Enrollment::Registered(same) if same == device)
        );
        Ok(())
    }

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
            registry.register("extra", "pin", false, ip)?,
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
            .database
            .lock()
            .unwrap()
            .execute("UPDATE enrollment_log SET created_at=unixepoch()-3600", [])?;
        assert!(matches!(
            registry.register("extra", "pin", false, ip)?,
            Enrollment::KeyRequired
        ));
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
        registry.database.lock().unwrap().execute(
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
