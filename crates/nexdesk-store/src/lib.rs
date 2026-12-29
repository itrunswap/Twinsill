//! SQLite metadata and authenticated encryption for local credentials.
#![forbid(unsafe_code)]

mod account;
mod directory;
mod host_authentication;
mod preferences;
mod transfer_history;
mod trusted;
mod vault;
mod workspace;
pub use account::{AccountSession, directory_key};
pub use directory::RecentDirectory;
pub use host_authentication::{HostAuthentication, PasswordMode};
pub use nexdesk_files::FileAccessScope;
pub use preferences::{ApprovalPolicy, DesktopPermissions, DesktopPreferences};
pub use transfer_history::{TransferHistoryEntry, TransferHistoryRecord};
pub use trusted::{TrustedDevice, controller_key};
pub use workspace::{
    AssistLayout, DeviceCoverStyle, DevicesLayout, RemoteImeMode, SavedQuality, SessionPreset,
    SessionQualityPreset, SessionWindowChrome, WorkspacePreferences, WorkspaceProxy,
    WorkspaceThemeMode,
};

use std::{
    collections::HashMap,
    fs::{self, OpenOptions, TryLockError},
    io,
    net::SocketAddr,
    path::{Path, PathBuf},
    sync::{
        Arc, LazyLock, Mutex,
        atomic::{AtomicU64, Ordering},
    },
    thread,
    time::{Duration, Instant},
};

use nexdesk_platform::DisplayMode;
use nexdesk_session::pairing::{
    AccessCode, ConnectionSecret, HostIdentity, HostPairing, PairingError,
};
use rusqlite::{Connection, OptionalExtension, Transaction, TransactionBehavior, params};
use serde::{Deserialize, Serialize};
use vault::{LockedVault, Vault};
use zeroize::Zeroizing;

const HOST_ACCOUNT: &str = "local-host-v2";
const DIRECTORY_HOST_ACCOUNT: &str = "local-id-host-v1";
const PROFILE_VERSION: u8 = 1;
const SCHEMA_VERSION: i64 = 7;

// Keep successive connections to a profile ordered even when no Store is open
// between callbacks. In-memory databases each get their own order book.
#[derive(Default)]
struct CredentialOrder {
    forgotten: u64,
    saved: u64,
    connected: u64,
}
#[derive(Default)]
struct ProfileCredentialOrder {
    devices: HashMap<(String, String), CredentialOrder>,
    save_after: u64,
}
type CredentialOrders = Arc<Mutex<ProfileCredentialOrder>>;
static PROFILE_ORDERS: LazyLock<Mutex<HashMap<PathBuf, CredentialOrders>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));
static CREDENTIAL_SEQ: AtomicU64 = AtomicU64::new(1);

/// Reserve a distinct position at connection start, before reading a saved secret.
pub fn credential_write_token() -> u64 {
    CREDENTIAL_SEQ.fetch_add(1, Ordering::AcqRel)
}

#[cfg(test)]
mod recent_tests {
    use super::*;

    #[test]
    fn upgrade_recent_macs_preserves_rows_and_manual_edits()
    -> Result<(), Box<dyn std::error::Error>> {
        for version in 0..=3 {
            let dir = tempfile::tempdir()?;
            let store = Store::open_in(dir.path())?;
            let addr = "192.168.1.3:54015".parse()?;
            let pin = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA".parse()?;
            store.connected_secret_if_current(addr, pin, None, credential_write_token())?;
            for table in ["lan_recent", "id_recent"] {
                store.db.execute_batch(&format!("ALTER TABLE {table} DROP COLUMN mac_address; ALTER TABLE {table} DROP COLUMN mac_manual;"))?;
            }
            store.db.pragma_update(None, "user_version", version)?;
            drop(store);
            let store = Store::open_in(dir.path())?;
            assert_eq!(
                store
                    .db
                    .pragma_query_value(None, "user_version", |r| r.get::<_, i64>(0))?,
                SCHEMA_VERSION
            );
            assert!(store.directory_recent()?.is_empty());
            assert_eq!(store.recent()?[0].mac_address, None);
            let token = credential_write_token();
            store.connected_secret_if_current(addr, pin, None, token)?;
            let target = addr.to_string();
            let observe = || {
                store.update_connection_metadata(
                    "",
                    &target,
                    pin,
                    token,
                    (None, None),
                    Some("02:00:00:00:00:01".parse().unwrap()),
                )
            };
            observe()?;
            assert_eq!(
                store.recent()?[0].mac_address.as_deref(),
                Some("02:00:00:00:00:01")
            );
            store.set_device_mac("", &target, Some("02-00-00-00-00-AA".parse().unwrap()))?;
            observe()?;
            assert_eq!(
                store.recent()?[0].mac_address.as_deref(),
                Some("02:00:00:00:00:AA")
            );
            store.set_device_mac("", &target, None)?;
            observe()?;
            assert_eq!(store.recent()?[0].mac_address, None);
        }
        Ok(())
    }

    #[test]
    fn versioned_reopens_skip_schema_work() -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempfile::tempdir()?;
        let store = Store::open_in(dir.path())?;
        assert_eq!(
            store
                .db
                .pragma_query_value(None, "user_version", |row| row.get::<_, i64>(0))?,
            SCHEMA_VERSION
        );
        store.db.execute_batch("DROP TABLE session_event")?;
        drop(store);
        let store = Store::open_in(dir.path())?;
        assert!(!store.db.table_exists(None, "session_event")?);
        store.db.pragma_update(None, "user_version", 0)?;
        drop(store);
        assert!(
            Store::open_in(dir.path())?
                .db
                .table_exists(None, "session_event")?
        );
        Ok(())
    }

    #[test]
    fn lan_pairing_floor_survives_restart_and_password_removal()
    -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempfile::tempdir()?;
        let addr = "192.0.2.1:53980".parse()?;
        let store = Store::open_in(dir.path())?;
        assert_eq!(store.min_pairing_version(addr)?, 1);
        store.record_pairing_version(addr, 2, credential_write_token())?;
        drop(store);
        let store = Store::open_in(dir.path())?;
        store.record_pairing_version(addr, 1, credential_write_token())?;
        store.forget(addr, false)?;
        assert_eq!(store.min_pairing_version(addr)?, 2);
        let old = credential_write_token();
        store.forget(addr, true)?;
        store.record_pairing_version(addr, 2, old)?;
        assert_eq!(store.min_pairing_version(addr)?, 1);
        Ok(())
    }

    #[test]
    fn groups_and_metadata_only_apply_to_the_current_recent_record()
    -> Result<(), Box<dyn std::error::Error>> {
        let addr: SocketAddr = "127.0.0.1:54015".parse()?;
        let origin: nexdesk_directory::ServerOrigin = "https://metadata.test".parse()?;
        let device: nexdesk_core::DeviceId = "123456782".parse()?;
        let old = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA".parse()?;
        let new = "BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBA".parse()?;
        for directory in [false, true] {
            let store = Store::open_in_memory()?;
            let (server, target) = if directory {
                (origin.as_str(), device.to_string())
            } else {
                ("", addr.to_string())
            };
            let connect = |pin, token| {
                if directory {
                    store.directory_connected_secret_if_current(&origin, &device, pin, None, token)
                } else {
                    store.connected_secret_if_current(addr, pin, None, token)
                }
            };
            let update = |pin, token, name, os| {
                store.update_connection_metadata(
                    server,
                    &target,
                    pin,
                    token,
                    (Some(name), Some(os)),
                    None,
                )
            };
            let first = credential_write_token();
            connect(old, first)?;
            store.set_recent_group(server, &target, "team")?;
            if directory {
                store.directory_forget(&origin, &device, true)?;
            } else {
                store.forget(addr, true)?;
            }
            update(old, first, "removed", "linux")?;
            assert!(store.recent()?.is_empty() && store.directory_recent()?.is_empty());
            assert!(matches!(
                store.set_recent_group(server, &target, "team"),
                Err(StoreError::Invalid)
            ));
            store.set_recent_group(server, &target, "")?;
            let earlier = credential_write_token();
            let latest = credential_write_token();
            connect(new, latest)?;
            if directory {
                store.directory_rename(&origin, &device, "alias")?;
            } else {
                store.rename(addr, "alias")?;
            }
            update(new, latest, "current", "windows")?;
            connect(new, earlier)?;
            update(new, earlier, "late", "macos")?;
            update(old, first, "old", "linux")?;
            update(old, latest, "wrong pin", "linux")?;
            let row = if directory {
                let item = store.directory_recent()?.remove(0);
                (item.label, item.host_name, item.host_os)
            } else {
                let item = store.recent()?.remove(0);
                (item.label, item.host_name, item.host_os)
            };
            assert_eq!(row, ("alias".into(), "current".into(), "windows".into()));
        }
        Ok(())
    }

    #[test]
    fn legacy_recent_tables_migrate_without_losing_aliases()
    -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempfile::tempdir()?;
        let path = dir.path().join("desktop.sqlite3");
        Connection::open(&path)?.execute_batch(
            "CREATE TABLE lan_recent (endpoint TEXT PRIMARY KEY,label TEXT,identity TEXT,remembered INTEGER,connected_at INTEGER);
             CREATE TABLE id_recent (origin TEXT,device TEXT,label TEXT,identity TEXT,remembered INTEGER,connected_at INTEGER,PRIMARY KEY(origin,device));
             INSERT INTO lan_recent (endpoint,label,identity,remembered,connected_at)
             VALUES ('127.0.0.1:53980','办公室','pin',1,10);
             INSERT INTO id_recent (origin,device,label,identity,remembered,connected_at)
             VALUES ('https://office.test','123456789','家用电脑','pin',0,20);"
        )?;
        let addr = "127.0.0.1:53980".parse()?;
        let origin = "https://office.test".parse()?;
        let device = "123456789".parse()?;
        {
            let store = Store::open_at(&path)?;
            assert!(store.recent()?[0].host_name.is_empty());
            assert!(store.directory_recent()?[0].host_os.is_empty());
            store.update_recent_metadata(addr, Some("  WORK-PC  "), Some("Windows"))?;
            store.update_directory_metadata(&origin, &device, Some("Mac mini"), Some("macOS"))?;
            for (name, os) in [
                (None, Some(" ")),
                (Some(""), None),
                (Some("bad\nname"), Some("other")),
            ] {
                store.update_recent_metadata(addr, name, os)?;
                store.update_directory_metadata(&origin, &device, name, os)?;
            }
        }
        let reopened = Store::open_at(&path)?;
        let lan = &reopened.recent()?[0];
        assert_eq!(
            (&*lan.label, &*lan.host_name, &*lan.host_os),
            ("办公室", "WORK-PC", "windows")
        );
        assert!(lan.remembered);
        let id = &reopened.directory_recent()?[0];
        assert_eq!(
            (&*id.label, &*id.host_name, &*id.host_os),
            ("家用电脑", "Mac mini", "macos")
        );
        reopened.update_recent_metadata(addr, Some(&"机".repeat(65)), Some("LINUX"))?;
        let lan = &reopened.recent()?[0];
        assert_eq!((&*lan.host_name, &*lan.host_os), ("WORK-PC", "linux"));
        Ok(())
    }

    #[test]
    fn forget_supersedes_only_older_writes_for_the_same_device()
    -> Result<(), Box<dyn std::error::Error>> {
        let addr = "127.0.0.1:54001".parse()?;
        let origin = "https://team.test".parse()?;
        let other = "https://other.test".parse()?;
        let device = "123456781".parse()?;
        let pin = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA".parse()?;
        let code = ConnectionSecret::parse(
            b"test00",
            nexdesk_session::pairing::CredentialKind::Temporary,
        )?;
        for directory in [false, true] {
            let store = Store::open_in_memory()?;
            let save = |token, remember| {
                if directory {
                    store.directory_connected_secret_if_current(
                        &origin, &device, pin, remember, token,
                    )
                } else {
                    store.connected_secret_if_current(addr, pin, remember, token)
                }
            };
            let forget = |remove| {
                if directory {
                    store.directory_forget(&origin, &device, remove)
                } else {
                    store.forget(addr, remove)
                }
            };
            assert_eq!(save(credential_write_token(), Some(&code))?, Some(true));
            let old = credential_write_token();
            store.db.execute_batch(
                "CREATE TEMP TRIGGER fail_forget AFTER DELETE ON encrypted_secrets
                BEGIN SELECT RAISE(ABORT,'rollback'); END;",
            )?;
            assert!(matches!(forget(false), Err(StoreError::Database(_))));
            store.db.execute_batch("DROP TRIGGER fail_forget")?;
            assert_eq!(save(old, None)?, Some(true));
            for remove in [false, true] {
                let stale = credential_write_token();
                forget(remove)?;
                assert_eq!(save(stale, Some(&code))?, None);
                assert_eq!(save(stale, None)?, None);
                let row = if directory {
                    assert!(store.directory_secret(&origin, &device)?.is_none());
                    store.directory_recent()?.first().map(|r| r.remembered)
                } else {
                    assert!(store.remembered_secret(addr)?.is_none());
                    store.recent()?.first().map(|r| r.remembered)
                };
                assert_eq!(row, (!remove).then_some(false));
                assert_eq!(
                    store
                        .db
                        .query_row("SELECT count(*) FROM encrypted_secrets", [], |r| r
                            .get::<_, u32>(0))?,
                    0
                );
                assert_eq!(save(credential_write_token(), Some(&code))?, Some(true));
                assert_eq!(save(stale, None)?, None);
            }
            // The same device ID on another server has an independent order.
            assert_eq!(
                store.directory_connected_secret_if_current(
                    &other,
                    &device,
                    pin,
                    Some(&code),
                    old
                )?,
                Some(true)
            );
        }
        Ok(())
    }

    #[test]
    fn password_preference_gates_late_saves_without_forgetting_existing_secrets()
    -> Result<(), Box<dyn std::error::Error>> {
        let addr = "127.0.0.1:54012".parse()?;
        let origin = "https://ordered.test".parse()?;
        let device = "123456781".parse()?;
        let pin = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA".parse()?;
        let secret = |bytes: &[u8]| {
            ConnectionSecret::parse(bytes, nexdesk_session::pairing::CredentialKind::Temporary)
        };
        let old = secret(b"test01")?;
        let new = secret(b"test02")?;
        for directory in [false, true] {
            let store = Store::open_in_memory()?;
            let toggle = |save_passwords| {
                let mut preferences = store.workspace_preferences()?;
                preferences.save_passwords = save_passwords;
                store.save_workspace_preferences(preferences)
            };
            let save = |token, code| {
                if directory {
                    store.directory_connected_secret_if_current(
                        &origin,
                        &device,
                        pin,
                        Some(code),
                        token,
                    )
                } else {
                    store.connected_secret_if_current(addr, pin, Some(code), token)
                }
            };
            let current = || {
                if directory {
                    store.directory_secret(&origin, &device)
                } else {
                    store.remembered_secret(addr)
                }
            };
            let pending = credential_write_token();
            toggle(false)?;
            assert_eq!(save(pending, &old)?, Some(false));
            assert!(current()?.is_none());
            assert_eq!(store.recent()?.len() + store.directory_recent()?.len(), 1);
            toggle(true)?;
            assert_eq!(save(credential_write_token(), &old)?, Some(true));

            let delayed = credential_write_token();
            toggle(false)?;
            assert_eq!(save(credential_write_token(), &new)?, Some(true));
            assert!(
                current()?.is_some_and(|(_, value)| value.keyring_bytes() == old.keyring_bytes())
            );
            let disabled = credential_write_token();
            toggle(true)?;
            for token in [delayed, disabled] {
                assert_eq!(save(token, &new)?, Some(true));
                assert!(
                    current()?
                        .is_some_and(|(_, value)| value.keyring_bytes() == old.keyring_bytes())
                );
            }
            assert_eq!(save(credential_write_token(), &new)?, Some(true));
            assert!(
                current()?.is_some_and(|(_, value)| value.keyring_bytes() == new.keyring_bytes())
            );
        }
        Ok(())
    }

    #[test]
    fn saves_follow_intent_order_even_when_callbacks_or_transactions_finish_late()
    -> Result<(), Box<dyn std::error::Error>> {
        let addr = "127.0.0.1:54011".parse()?;
        let origin = "https://ordered.test".parse()?;
        let other = "https://other.test".parse()?;
        let device = "123456781".parse()?;
        let pin = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA".parse()?;
        let secret = |bytes: &[u8]| {
            ConnectionSecret::parse(bytes, nexdesk_session::pairing::CredentialKind::Temporary)
        };
        let old = secret(b"test01")?;
        let new = secret(b"test02")?;
        for directory in [false, true] {
            let store = Store::open_in_memory()?;
            let save = |token, code| {
                if directory {
                    store.directory_connected_secret_if_current(
                        &origin,
                        &device,
                        pin,
                        Some(code),
                        token,
                    )
                } else {
                    store.connected_secret_if_current(addr, pin, Some(code), token)
                }
            };
            let current = || {
                if directory {
                    store.directory_secret(&origin, &device)
                } else {
                    store.remembered_secret(addr)
                }
            };
            for reverse in [true, false] {
                let first = credential_write_token();
                let second = credential_write_token();
                if reverse {
                    assert_eq!(save(second, &new)?, Some(true));
                    assert_eq!(save(first, &old)?, None);
                } else {
                    assert_eq!(save(first, &old)?, Some(true));
                    assert_eq!(save(second, &new)?, Some(true));
                }
                assert!(
                    current()?
                        .is_some_and(|(_, value)| value.keyring_bytes() == new.keyring_bytes())
                );
                assert_eq!(
                    store.directory_connected_secret_if_current(
                        &other,
                        &device,
                        pin,
                        Some(&old),
                        first
                    )?,
                    Some(true)
                );
            }
            let earlier = credential_write_token();
            store.db.execute_batch(
                "CREATE TEMP TRIGGER reject_save AFTER UPDATE ON encrypted_secrets
                BEGIN SELECT RAISE(ABORT,'rollback'); END;",
            )?;
            assert!(save(credential_write_token(), &new).is_err());
            store.db.execute_batch("DROP TRIGGER reject_save")?;
            assert_eq!(save(earlier, &old)?, Some(true));
        }
        Ok(())
    }

    #[test]
    fn recent_and_encrypted_secret_roll_back_together() -> Result<(), Box<dyn std::error::Error>> {
        let addr = "127.0.0.1:53980".parse()?;
        let origin = "https://office.test".parse()?;
        let device = "123456789".parse()?;
        let original = AccessCode::parse(b"Z5Ta9p")?;
        let replacement = AccessCode::parse(b"X4La8s")?;
        let pin = HostPairing::enroll(&original)?.identity();
        for (table, directory) in [("lan_recent", false), ("id_recent", true)] {
            let store = Store::open_at(Path::new(":memory:"))?;
            let save = |code: &AccessCode| {
                if directory {
                    store.directory_connected(&origin, &device, pin, Some(code))
                } else {
                    store.connected(addr, pin, Some(code))
                }
            };
            let forget = |remove| {
                if directory {
                    store.directory_forget(&origin, &device, remove)
                } else {
                    store.forget(addr, remove)
                }
            };
            let count = |table: &str| {
                store
                    .db
                    .query_row(&format!("SELECT count(*) FROM {table}"), [], |row| {
                        row.get::<_, usize>(0)
                    })
            };
            let fail = |table: &str, action: &str| {
                store.db.execute_batch(&format!(
                    "CREATE TEMP TRIGGER reject_change AFTER {action} ON {table}
                 BEGIN SELECT RAISE(ABORT,'injected failure'); END;"
                ))
            };
            for name in [table, "encrypted_secrets"] {
                fail(name, "INSERT")?;
                assert!(matches!(save(&original), Err(StoreError::Database(_))));
                assert_eq!((count(table)?, count("encrypted_secrets")?), (0, 0));
                store.db.execute_batch("DROP TRIGGER reject_change")?;
            }
            assert!(save(&original)?);
            if directory {
                store.set_recent_group(origin.as_str(), &device.to_string(), "group")?;
            } else {
                store.set_recent_group("", &addr.to_string(), "group")?;
            }
            let encrypted = || {
                store.db.query_row(
                    "SELECT nonce, ciphertext FROM encrypted_secrets",
                    [],
                    |row| Ok((row.get::<_, Vec<u8>>(0)?, row.get::<_, Vec<u8>>(1)?)),
                )
            };
            let before = encrypted()?;
            for (name, action, remove) in [
                (table, "UPDATE", None),
                (table, "UPDATE", Some(false)),
                (table, "DELETE", Some(true)),
                ("recent_group", "DELETE", Some(true)),
                ("encrypted_secrets", "DELETE", Some(false)),
            ] {
                fail(name, action)?;
                let result = match remove {
                    Some(remove) => forget(remove),
                    None => save(&replacement).map(|_| ()),
                };
                assert!(matches!(result, Err(StoreError::Database(_))));
                store.db.execute_batch("DROP TRIGGER reject_change")?;
                assert!(store.db.is_autocommit());
                assert_eq!(encrypted()?, before);
                assert_eq!(count("recent_group")?, 1);
                let saved = if directory {
                    store.directory_code(&origin, &device)?
                } else {
                    store.remembered(addr)?
                };
                assert!(saved.is_some_and(|(_, code)| code.as_bytes() == original.as_bytes()));
            }
            forget(false)?;
            assert_eq!((count(table)?, count("encrypted_secrets")?), (1, 0));
            assert!(save(&replacement)?);
            forget(true)?;
            assert_eq!(
                (
                    count(table)?,
                    count("encrypted_secrets")?,
                    count("recent_group")?
                ),
                (0, 0, 0)
            );
        }
        Ok(())
    }

    #[test]
    fn desktop_database_uses_wal_and_allows_reads_during_writes()
    -> Result<(), Box<dyn std::error::Error>> {
        let directory = tempfile::tempdir()?;
        let path = directory.path().join("desktop.sqlite3");
        let writer = Store::open_at(&path)?;
        let reader = Store::open_at(&path)?;
        let mode: String = reader
            .db
            .pragma_query_value(None, "journal_mode", |row| row.get(0))?;
        assert_eq!(mode, "wal");
        let write = Transaction::new_unchecked(&writer.db, TransactionBehavior::Immediate)?;
        write.execute(
            "INSERT INTO lan_recent (endpoint,label,identity,remembered,connected_at)
             VALUES ('127.0.0.1:53980','LAN','pin',0,1)",
            [],
        )?;
        assert!(reader.recent()?.is_empty());
        write.commit()?;
        assert_eq!(reader.recent()?.len(), 1);
        Ok(())
    }

    #[test]
    fn expired_trusted_devices_are_hidden() -> Result<(), StoreError> {
        let store = Store::open_at(Path::new(":memory:"))?;
        store.db.execute_batch(
            "INSERT INTO trusted_controller VALUES
               ('lan','expired',1,0,unixepoch()),
               ('lan','active',1,0,unixepoch()+3600);",
        )?;
        let devices = store.trusted_devices()?;
        assert_eq!(devices.len(), 1);
        assert_eq!(devices[0].identity, "active");
        Ok(())
    }

    #[test]
    fn a_manual_connection_preserves_saved_credentials() -> Result<(), StoreError> {
        let store = Store::open_at(Path::new(":memory:"))?;
        let endpoint: SocketAddr = "127.0.0.1:53980".parse().unwrap();
        let origin: nexdesk_directory::ServerOrigin = "https://office.test".parse().unwrap();
        let device: nexdesk_core::DeviceId = "123456789".parse().unwrap();
        let identity = HostPairing::enroll(&AccessCode::parse(b"Z5Ta9p")?)?.identity();
        assert!(!store.connected(endpoint, identity, None)?);
        assert!(!store.directory_connected(&origin, &device, identity, None)?);
        store.db.execute_batch(
            "UPDATE lan_recent SET remembered=1;
             UPDATE id_recent SET remembered=1;",
        )?;
        assert!(store.connected(endpoint, identity, None)?);
        assert!(store.directory_connected(&origin, &device, identity, None)?);
        assert!(store.recent()?[0].remembered);
        assert!(store.directory_recent()?[0].remembered);
        Ok(())
    }

    #[test]
    fn recent_groups_follow_the_connection_scope_and_removal() -> Result<(), StoreError> {
        let store = Store::open_at(Path::new(":memory:"))?;
        store.db.execute_batch(
            "INSERT INTO lan_recent (endpoint,label,identity,remembered,connected_at)
             VALUES ('127.0.0.1:53980','LAN','pin',0,1);
             INSERT INTO id_recent (origin,device,label,identity,remembered,connected_at)
             VALUES ('https://office.test','123456789','办公电脑','pin',0,1),
                    ('https://home.test','123456789','家用电脑','pin',0,1);",
        )?;
        assert!(store.recent()?[0].group.is_empty());
        store.set_recent_group("", "127.0.0.1:53980", "工作台")?;
        store.set_recent_group("https://office.test", "123456789", " 办公室 ")?;
        assert_eq!(store.recent()?[0].group, "工作台");
        let ids = store.directory_recent()?;
        assert_eq!(ids[0].origin, "https://home.test");
        assert!(ids[0].group.is_empty());
        assert_eq!(ids[1].group, "办公室");

        store.forget("127.0.0.1:53980".parse().unwrap(), false)?;
        assert_eq!(store.recent()?[0].group, "工作台");
        store.forget("127.0.0.1:53980".parse().unwrap(), true)?;
        store.directory_forget(
            &"https://office.test".parse().unwrap(),
            &"123456789".parse().unwrap(),
            true,
        )?;
        let remaining: u32 =
            store
                .db
                .query_row("SELECT count(*) FROM recent_group", [], |row| row.get(0))?;
        assert_eq!(remaining, 0);
        Ok(())
    }
}

#[derive(Debug, thiserror::Error)]
pub enum StoreError {
    #[error("the local data directory is unavailable")]
    DataDirectory,
    #[error("the local database is unavailable")]
    Database(#[from] rusqlite::Error),
    #[error("the local credential vault is unavailable")]
    Credentials(#[source] Box<dyn std::error::Error + Send + Sync>),
    #[error("the local credential lock is unavailable")]
    CredentialLock(#[source] io::Error),
    #[error("the saved device identity or credential is invalid")]
    Invalid,
    #[error(transparent)]
    Pairing(#[from] PairingError),
    #[error(transparent)]
    Controller(#[from] nexdesk_session::controller::ControllerError),
}

impl StoreError {
    pub fn is_busy(&self) -> bool {
        matches!(self, Self::Database(error) if matches!(error.sqlite_error_code(),
            Some(rusqlite::ErrorCode::DatabaseBusy | rusqlite::ErrorCode::DatabaseLocked)))
    }

    pub fn is_read_only(&self) -> bool {
        matches!(self, Self::Database(error) if error.sqlite_error_code() == Some(rusqlite::ErrorCode::ReadOnly))
    }
}

#[derive(Serialize)]
pub struct RecentDevice {
    pub endpoint: String,
    pub address: String,
    pub port: u16,
    pub label: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub host_name: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub host_os: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub mac_address: Option<String>,
    pub group: String,
    pub identity: String,
    pub remembered: bool,
    pub connected_at: i64,
}

#[derive(Deserialize, Serialize)]
pub struct HostPreferences {
    pub address: String,
    pub port: u16,
    pub source: String,
    #[serde(default)]
    pub share_root: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub directory: String,
}

pub struct Store {
    db: Connection,
    credential_lock_path: Option<PathBuf>,
    credential_orders: CredentialOrders,
    vault: Vault,
}

fn ensure_column(
    db: &Connection,
    table: &str,
    column: &str,
    definition: &str,
) -> Result<(), StoreError> {
    let exists: bool = db.query_row(
        "SELECT EXISTS(SELECT 1 FROM pragma_table_info(?1) WHERE name=?2)",
        params![table, column],
        |row| row.get(0),
    )?;
    if !exists {
        db.execute_batch(&format!(
            "ALTER TABLE {table} ADD COLUMN {column} {definition}"
        ))?;
    }
    Ok(())
}

fn recent_metadata<'a>(
    host_name: Option<&'a str>,
    host_os: Option<&str>,
) -> (Option<&'a str>, Option<&'static str>) {
    let name = host_name
        .map(str::trim)
        .filter(|s| !s.is_empty() && s.chars().count() <= 64 && !s.chars().any(char::is_control));
    let os = host_os.and_then(|raw| {
        ["windows", "macos", "linux"]
            .into_iter()
            .find(|os| os.eq_ignore_ascii_case(raw.trim()))
    });
    (name, os)
}

impl Store {
    /// An isolated, ephemeral database and vault with no system keyring access.
    pub fn open_in_memory() -> Result<Self, StoreError> {
        Self::open_at(Path::new(":memory:"))
    }

    // The profile's credential lock spans the check, transaction and publication.
    fn write_is_current(&self, key: &(String, String), token: u64, saving: bool) -> bool {
        self.credential_orders
            .lock()
            .unwrap_or_else(|error| error.into_inner())
            .devices
            .get(key)
            .is_none_or(|order| order.forgotten <= token && (!saving || order.saved <= token))
    }

    // Called inside the recent-row write transaction. An off/on cycle must
    // never reauthorize a save requested by an older, still connecting viewer.
    fn allowed_password<'a>(
        &self,
        token: u64,
        password: Option<&'a [u8]>,
    ) -> Result<Option<&'a [u8]>, StoreError> {
        if password.is_none() || !self.workspace_preferences()?.save_passwords {
            return Ok(None);
        }
        let orders = self
            .credential_orders
            .lock()
            .unwrap_or_else(|error| error.into_inner());
        Ok(password.filter(|_| token > orders.save_after))
    }

    fn note_connection(&self, key: (String, String), token: u64, saved: bool) {
        // A manual connection owns its display metadata even when it did not
        // request a password save. Late callbacks cannot take ownership back.
        let mut orders = self
            .credential_orders
            .lock()
            .unwrap_or_else(|error| error.into_inner());
        let order = orders.devices.entry(key).or_default();
        order.connected = order.connected.max(token);
        if saved {
            order.saved = token;
        }
    }

    fn note_forget(&self, origin: &str, target: String) {
        self.credential_orders
            .lock()
            .unwrap_or_else(|error| error.into_inner())
            .devices
            .entry((origin.to_owned(), target))
            .or_default()
            .forgotten = credential_write_token();
    }

    pub fn open() -> Result<Self, StoreError> {
        if let Some(path) = std::env::var_os("NEXDESK_DATA_DIR") {
            return Self::open_in(Path::new(&path));
        }
        let dirs = directories::ProjectDirs::from("dev", "NexDesk", "NexDesk")
            .ok_or(StoreError::DataDirectory)?;
        Self::open_in(dirs.data_local_dir())
    }

    /// Reuse the default profile for short synchronous operations. Release
    /// the guard before awaiting network or UI work. Explicit profiles stay isolated.
    pub fn shared() -> Result<std::sync::MutexGuard<'static, Self>, StoreError> {
        static STORE: std::sync::OnceLock<Mutex<Store>> = std::sync::OnceLock::new();
        if STORE.get().is_none() {
            let _ = STORE.set(Mutex::new(Self::open()?));
        }
        STORE
            .get()
            .ok_or(StoreError::Invalid)?
            .lock()
            .map_err(|_| StoreError::Invalid)
    }

    /// Open preferences for an explicit, isolated data directory.
    pub fn open_in(dir: &Path) -> Result<Self, StoreError> {
        if !dir.is_absolute() {
            return Err(StoreError::DataDirectory);
        }
        fs::create_dir_all(dir).map_err(|_| StoreError::DataDirectory)?;
        Self::open_at(&dir.join("desktop.sqlite3"))
    }

    fn open_at(path: &Path) -> Result<Self, StoreError> {
        let namespace = std::env::var_os("NEXDESK_CREDENTIAL_NAMESPACE");
        Self::open_at_with_vault(path, Vault::new(path, namespace.as_deref())?)
    }

    fn open_at_with_vault(path: &Path, vault: Vault) -> Result<Self, StoreError> {
        vault.protect_directory()?;
        let db = Connection::open(path)?;
        db.busy_timeout(Duration::from_secs(2))?;
        // Query first so subsequent connections do not negotiate a journal-mode
        // change while another process is using the database.
        let mode: String = db.pragma_query_value(None, "journal_mode", |row| row.get(0))?;
        if mode != "wal" && mode != "memory" {
            db.pragma_update(None, "journal_mode", "WAL")?;
        }
        let version = |db: &Connection| {
            db.pragma_query_value(None, "user_version", |row| row.get::<_, i64>(0))
        };
        if version(&db)? < SCHEMA_VERSION {
            let tx = Transaction::new_unchecked(&db, TransactionBehavior::Immediate)?;
            // Another process may have completed migration while we waited.
            if version(&tx)? < SCHEMA_VERSION {
                Self::migrate(&tx)?;
                tx.pragma_update(None, "user_version", SCHEMA_VERSION)?;
            }
            tx.commit()?;
        }
        let credential_lock_path =
            (path != Path::new(":memory:")).then(|| path.with_file_name("credentials.lock"));
        let credential_orders = match &credential_lock_path {
            Some(path) => PROFILE_ORDERS
                .lock()
                .unwrap_or_else(|error| error.into_inner())
                .entry(path.clone())
                .or_default()
                .clone(),
            None => CredentialOrders::default(),
        };
        Ok(Self {
            db,
            credential_lock_path,
            credential_orders,
            vault,
        })
    }

    fn migrate(db: &Transaction<'_>) -> Result<(), StoreError> {
        // An upgraded database may never have saved a settings row. It is
        // still an existing installation and must retain the manual default.
        let fresh: bool = db.query_row(
            "SELECT NOT EXISTS(SELECT 1 FROM sqlite_master WHERE type='table')",
            [],
            |row| row.get(0),
        )?;
        // SQLite cannot widen a CHECK constraint in place. Rename only after
        // removing the triggers, otherwise SQLite retargets them to the backup.
        let rebuild_fps = db.table_exists(None, "video_fps_overrides")?;
        if rebuild_fps {
            db.execute_batch(
                "DROP TRIGGER IF EXISTS clear_workspace_fps_on_update;
                 DROP TRIGGER IF EXISTS clear_workspace_fps_on_insert;
                 DROP TRIGGER IF EXISTS clear_desktop_fps_on_update;
                 DROP TRIGGER IF EXISTS clear_desktop_fps_on_insert;
                 ALTER TABLE video_fps_overrides RENAME TO previous_video_fps_overrides;",
            )?;
        }
        db.execute_batch(
            "CREATE TABLE IF NOT EXISTS lan_recent (
                endpoint TEXT PRIMARY KEY, label TEXT NOT NULL, identity TEXT NOT NULL,
                remembered INTEGER NOT NULL, connected_at INTEGER NOT NULL,
                host_name TEXT NOT NULL DEFAULT '', host_os TEXT NOT NULL DEFAULT ''
             );
             CREATE TABLE IF NOT EXISTS lan_pairing (
                endpoint TEXT PRIMARY KEY, min_pairing_version INTEGER NOT NULL DEFAULT 1
             );
             CREATE TABLE IF NOT EXISTS lan_listener (
                id INTEGER PRIMARY KEY CHECK (id=1), address TEXT NOT NULL,
                port INTEGER NOT NULL, source TEXT NOT NULL
             );
             CREATE TABLE IF NOT EXISTS host_authentication (
                directory INTEGER PRIMARY KEY CHECK(directory IN (0, 1)),
                mode TEXT NOT NULL, slot TEXT
             );
             CREATE TABLE IF NOT EXISTS lan_display_modes (
                identity TEXT NOT NULL, display TEXT NOT NULL, width INTEGER NOT NULL,
                height INTEGER NOT NULL, refresh_millihz INTEGER NOT NULL,
                PRIMARY KEY(identity, display)
             );
             CREATE TABLE IF NOT EXISTS lan_share_root (
                id INTEGER PRIMARY KEY CHECK (id=1), path TEXT NOT NULL
             );
             CREATE TABLE IF NOT EXISTS id_host_preferences (
                id INTEGER PRIMARY KEY CHECK (id=1), origin TEXT NOT NULL
             );
             CREATE TABLE IF NOT EXISTS cli_preferences (
                id INTEGER PRIMARY KEY CHECK (id=1), origin TEXT NOT NULL
             );
             CREATE TABLE IF NOT EXISTS id_recent (
                origin TEXT NOT NULL, device TEXT NOT NULL, label TEXT NOT NULL,
                identity TEXT NOT NULL, remembered INTEGER NOT NULL, connected_at INTEGER NOT NULL,
                host_name TEXT NOT NULL DEFAULT '', host_os TEXT NOT NULL DEFAULT '',
                PRIMARY KEY(origin, device)
             );
             CREATE TABLE IF NOT EXISTS recent_group (
                origin TEXT NOT NULL, target TEXT NOT NULL, name TEXT NOT NULL,
                PRIMARY KEY(origin, target)
             );
             CREATE TABLE IF NOT EXISTS desktop_preferences (
                id INTEGER PRIMARY KEY CHECK (id=1), use_self_hosted INTEGER NOT NULL,
                directory TEXT NOT NULL, lan_allowed INTEGER NOT NULL, address TEXT NOT NULL,
                port INTEGER NOT NULL, source TEXT NOT NULL, share_root TEXT NOT NULL,
                allow_shell INTEGER NOT NULL, download_root TEXT NOT NULL,
                quality TEXT NOT NULL, fps INTEGER NOT NULL
             );
             CREATE TABLE IF NOT EXISTS desktop_first_run (
                id INTEGER PRIMARY KEY CHECK(id=1)
             );
             CREATE TABLE IF NOT EXISTS desktop_access_review (
                id INTEGER PRIMARY KEY CHECK(id=1)
             );
             CREATE TABLE IF NOT EXISTS desktop_virtual_display (
                id INTEGER PRIMARY KEY CHECK(id=1), allowed INTEGER NOT NULL CHECK(allowed IN (0,1))
             );
             CREATE TABLE IF NOT EXISTS desktop_privacy (
                id INTEGER PRIMARY KEY CHECK(id=1), allowed INTEGER NOT NULL CHECK(allowed BETWEEN 0 AND 7)
             );
             CREATE TABLE IF NOT EXISTS desktop_file_changes (
                id INTEGER PRIMARY KEY CHECK(id=1), enabled INTEGER NOT NULL CHECK(enabled IN (0,1))
             );
             CREATE TABLE IF NOT EXISTS desktop_access_policy (
                id INTEGER PRIMARY KEY CHECK (id=1), unattended INTEGER NOT NULL
             );
             CREATE TABLE IF NOT EXISTS desktop_file_access (
                id INTEGER PRIMARY KEY CHECK (id=1), full_system INTEGER NOT NULL,
                ask_version INTEGER NOT NULL DEFAULT 0 CHECK (ask_version IN (0,1))
             );
             CREATE TABLE IF NOT EXISTS desktop_transport (
                id INTEGER PRIMARY KEY CHECK (id=1), force_relay INTEGER NOT NULL
             );
             CREATE TABLE IF NOT EXISTS desktop_id_receiver (
                id INTEGER PRIMARY KEY CHECK (id=1), enabled INTEGER NOT NULL
             );
             CREATE TABLE IF NOT EXISTS desktop_lan_discovery (
                id INTEGER PRIMARY KEY CHECK (id=1), enabled INTEGER NOT NULL
             );
             CREATE TABLE IF NOT EXISTS workspace_preferences (
                id INTEGER PRIMARY KEY CHECK (id=1), json TEXT NOT NULL
             );
             CREATE TABLE IF NOT EXISTS workspace_transport_policy (
                id INTEGER PRIMARY KEY CHECK (id=1)
             );
             CREATE TRIGGER IF NOT EXISTS clear_workspace_transport_on_update
                AFTER UPDATE ON workspace_preferences
                BEGIN DELETE FROM workspace_transport_policy WHERE id=NEW.id; END;
             CREATE TRIGGER IF NOT EXISTS clear_workspace_transport_on_insert
                AFTER INSERT ON workspace_preferences
                BEGIN DELETE FROM workspace_transport_policy WHERE id=NEW.id; END;
             CREATE TABLE IF NOT EXISTS workspace_auto_virtual_display (
                id INTEGER PRIMARY KEY CHECK (id=1)
             );
             CREATE TRIGGER IF NOT EXISTS clear_workspace_display_on_update
                AFTER UPDATE ON workspace_preferences
                BEGIN DELETE FROM workspace_auto_virtual_display WHERE id=NEW.id; END;
             CREATE TRIGGER IF NOT EXISTS clear_workspace_display_on_insert
                AFTER INSERT ON workspace_preferences
                BEGIN DELETE FROM workspace_auto_virtual_display WHERE id=NEW.id; END;
             CREATE TABLE IF NOT EXISTS workspace_keyboard_preferences (
                id INTEGER PRIMARY KEY CHECK (id=1), json TEXT NOT NULL
             );
             CREATE TABLE IF NOT EXISTS video_fps_overrides (
                scope TEXT PRIMARY KEY CHECK (scope IN ('desktop','workspace')),
                fps INTEGER NOT NULL CHECK (fps=0 OR (scope='workspace' AND fps=120)
                    OR (scope='desktop' AND fps BETWEEN 61 AND 240))
             );
             CREATE TRIGGER IF NOT EXISTS clear_workspace_fps_on_update
                AFTER UPDATE ON workspace_preferences
                BEGIN DELETE FROM video_fps_overrides WHERE scope='workspace'; END;
             CREATE TRIGGER IF NOT EXISTS clear_workspace_fps_on_insert
                AFTER INSERT ON workspace_preferences
                BEGIN DELETE FROM video_fps_overrides WHERE scope='workspace'; END;
             CREATE TRIGGER IF NOT EXISTS clear_desktop_fps_on_update
                AFTER UPDATE ON desktop_preferences
                BEGIN DELETE FROM video_fps_overrides WHERE scope='desktop'; END;
             CREATE TRIGGER IF NOT EXISTS clear_desktop_fps_on_insert
                AFTER INSERT ON desktop_preferences
                BEGIN DELETE FROM video_fps_overrides WHERE scope='desktop'; END;
             CREATE TABLE IF NOT EXISTS device_session_presets (
                mode TEXT NOT NULL, identity TEXT NOT NULL, json TEXT NOT NULL,
                updated_at INTEGER NOT NULL,
                PRIMARY KEY(mode, identity)
             );
             CREATE TABLE IF NOT EXISTS desktop_video (
                id INTEGER PRIMARY KEY CHECK (id=1), resolution INTEGER, max_mbps INTEGER,
                codec INTEGER, software INTEGER NOT NULL
             );
             CREATE TABLE IF NOT EXISTS desktop_inbox (
                id INTEGER PRIMARY KEY CHECK (id=1), enabled INTEGER NOT NULL
             );
             CREATE TABLE IF NOT EXISTS desktop_permissions (
                id INTEGER PRIMARY KEY CHECK (id=1), request_control INTEGER NOT NULL,
                request_capabilities INTEGER NOT NULL CHECK (request_capabilities BETWEEN 0 AND 63),
                device_authorization INTEGER NOT NULL, allow_control INTEGER NOT NULL,
                allowed_capabilities INTEGER NOT NULL CHECK (allowed_capabilities BETWEEN 0 AND 63)
             );
             CREATE TABLE IF NOT EXISTS trusted_controller (
                scope TEXT NOT NULL, identity TEXT NOT NULL, input INTEGER NOT NULL,
                capabilities INTEGER NOT NULL, expires_at INTEGER NOT NULL,
                PRIMARY KEY(scope, identity)
             );
             CREATE TABLE IF NOT EXISTS trusted_file_controller (
                scope TEXT NOT NULL, identity TEXT NOT NULL, full_system INTEGER NOT NULL,
                share_root TEXT NOT NULL, root_identity TEXT NOT NULL,
                capabilities INTEGER NOT NULL, expires_at INTEGER NOT NULL,
                CHECK ((full_system=1 AND share_root='' AND root_identity='')
                    OR (full_system=0 AND share_root<>'' AND root_identity<>'')),
                PRIMARY KEY(scope, identity)
             );
             CREATE TABLE IF NOT EXISTS session_event (
                id INTEGER PRIMARY KEY, time INTEGER NOT NULL, direction TEXT NOT NULL,
                mode TEXT NOT NULL, outcome TEXT NOT NULL
             );
             CREATE TABLE IF NOT EXISTS transfer_history (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                timestamp_secs INTEGER NOT NULL,
                direction TEXT NOT NULL,
                file_name TEXT NOT NULL,
                device_id TEXT NOT NULL,
                device_label TEXT NOT NULL,
                size_bytes INTEGER NOT NULL,
                elapsed_secs INTEGER NOT NULL,
                status TEXT NOT NULL,
                local_path TEXT NOT NULL,
                remote_path TEXT NOT NULL
             );
             CREATE TABLE IF NOT EXISTS encrypted_secrets (
                service TEXT NOT NULL, account TEXT NOT NULL, nonce BLOB NOT NULL,
                ciphertext BLOB NOT NULL, PRIMARY KEY(service, account)
             );
             CREATE TABLE IF NOT EXISTS vault_legacy_checked (
                service TEXT NOT NULL, account TEXT NOT NULL, PRIMARY KEY(service, account)
             );",
        )?;
        if rebuild_fps {
            db.execute_batch(
                "INSERT INTO video_fps_overrides SELECT scope,fps FROM previous_video_fps_overrides;
                 DROP TABLE previous_video_fps_overrides;",
            )?;
        }
        for table in ["lan_recent", "id_recent"] {
            ensure_column(db, table, "mac_address", "TEXT")?;
            ensure_column(db, table, "mac_manual", "INTEGER NOT NULL DEFAULT 0")?;
            for column in ["host_name", "host_os"] {
                ensure_column(db, table, column, "TEXT NOT NULL DEFAULT ''")?;
            }
        }
        ensure_column(
            db,
            "desktop_file_access",
            "ask_version",
            "INTEGER NOT NULL DEFAULT 0 CHECK (ask_version IN (0,1))",
        )?;
        preferences::initialize_file_access(db, fresh)?;
        workspace::split_inline_workspace_preferences(db)?;
        Ok(())
    }

    /// Serialize key initialization and credential updates across the agent and clients.
    fn lock_credentials(&self) -> Result<LockedVault<'_>, StoreError> {
        let Some(path) = &self.credential_lock_path else {
            return Ok(LockedVault::new(self, None));
        };
        let mut options = OpenOptions::new();
        options.read(true).write(true).create(true).truncate(false);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            options.mode(0o600);
        }
        let lock = options.open(path).map_err(StoreError::CredentialLock)?;
        let deadline = Instant::now() + Duration::from_secs(2);
        let mut backoff = [2, 5, 10].into_iter();
        loop {
            match lock.try_lock() {
                Ok(()) => return Ok(LockedVault::new(self, Some(lock))),
                Err(TryLockError::WouldBlock) if Instant::now() < deadline => {
                    thread::sleep(
                        Duration::from_millis(backoff.next().unwrap_or(20))
                            .min(deadline.saturating_duration_since(Instant::now())),
                    );
                }
                Err(TryLockError::WouldBlock) => {
                    return Err(StoreError::CredentialLock(io::ErrorKind::TimedOut.into()));
                }
                Err(TryLockError::Error(error)) => return Err(StoreError::CredentialLock(error)),
            }
        }
    }

    pub fn recent(&self) -> Result<Vec<RecentDevice>, StoreError> {
        let mut statement = self.db.prepare(
            "SELECT endpoint, label, identity, remembered, connected_at, COALESCE(g.name,''), r.host_name, r.host_os, r.mac_address
             FROM lan_recent r LEFT JOIN recent_group g ON g.origin='' AND g.target=r.endpoint
             ORDER BY connected_at DESC, endpoint LIMIT 32",
        )?;
        let rows = statement.query_map([], |row| {
            let endpoint: String = row.get(0)?;
            let parsed = endpoint.parse::<SocketAddr>().map_err(|error| {
                rusqlite::Error::FromSqlConversionFailure(
                    0,
                    rusqlite::types::Type::Text,
                    Box::new(error),
                )
            })?;
            Ok(RecentDevice {
                endpoint,
                address: parsed.ip().to_string(),
                port: parsed.port(),
                label: row.get(1)?,
                identity: row.get(2)?,
                remembered: row.get(3)?,
                connected_at: row.get(4)?,
                group: row.get(5)?,
                host_name: row.get(6)?,
                host_os: row.get(7)?,
                mac_address: row.get(8)?,
            })
        })?;
        rows.collect::<Result<Vec<_>, _>>()
            .map_err(StoreError::from)
    }

    // Independent of first-frame history and password storage. A file-only session
    // also authenticates the peer, and its next connection must not downgrade.
    pub fn min_pairing_version(&self, addr: SocketAddr) -> Result<u8, StoreError> {
        Ok(self
            .db
            .query_row(
                "SELECT min_pairing_version FROM lan_pairing WHERE endpoint=?1",
                [addr.to_string()],
                |row| row.get(0),
            )
            .optional()?
            .unwrap_or(1))
    }

    pub fn record_pairing_version(
        &self,
        addr: SocketAddr,
        version: u8,
        token: u64,
    ) -> Result<(), StoreError> {
        if version < nexdesk_core::SCOPED_PAIRING_VERSION {
            return Ok(());
        }
        let _guard = self.lock_credentials()?;
        if self.write_is_current(&(String::new(), addr.to_string()), token, false) {
            self.db.execute(
                "INSERT INTO lan_pairing(endpoint, min_pairing_version) VALUES(?1, ?2)
                 ON CONFLICT(endpoint) DO UPDATE SET min_pairing_version=MAX(min_pairing_version, excluded.min_pairing_version)",
                params![addr.to_string(), version],
            )?;
        }
        Ok(())
    }

    pub fn pin(&self, addr: SocketAddr) -> Result<Option<HostIdentity>, StoreError> {
        self.lan_row(addr)?
            .map(|(identity, _)| identity.parse().map_err(StoreError::from))
            .transpose()
    }

    fn lan_row(&self, addr: SocketAddr) -> Result<Option<(String, bool)>, StoreError> {
        Ok(self
            .db
            .query_row(
                "SELECT identity,remembered FROM lan_recent WHERE endpoint=?1",
                [addr.to_string()],
                |row| Ok((row.get(0)?, row.get(1)?)),
            )
            .optional()?)
    }

    pub fn remembered(
        &self,
        addr: SocketAddr,
    ) -> Result<Option<(HostIdentity, AccessCode)>, StoreError> {
        Ok(self
            .remembered_secret(addr)?
            .and_then(|(pin, secret)| match secret {
                ConnectionSecret::Temporary(code) => Some((pin, code)),
                ConnectionSecret::Security(_) => None,
            }))
    }

    pub fn remembered_secret(
        &self,
        addr: SocketAddr,
    ) -> Result<Option<(HostIdentity, ConnectionSecret)>, StoreError> {
        let vault = self.lock_credentials()?;
        let Some((identity, true)) = self.lan_row(addr)? else {
            return Ok(None);
        };
        let pin = identity.parse()?;
        let secret = vault.read_secret(&remote_account(addr, pin))?;
        secret
            .map(|value| Ok((pin, ConnectionSecret::from_keyring(&value)?)))
            .transpose()
    }

    /// Record a session only after successful authentication and a decoded media frame.
    pub fn connected(
        &self,
        addr: SocketAddr,
        pin: HostIdentity,
        remember: Option<&AccessCode>,
    ) -> Result<bool, StoreError> {
        self.record_connection(
            addr,
            pin,
            remember.map(AccessCode::as_bytes),
            credential_write_token(),
        )
        .map(Option::unwrap_or_default)
    }

    pub fn connected_secret(
        &self,
        addr: SocketAddr,
        pin: HostIdentity,
        remember: Option<&ConnectionSecret>,
    ) -> Result<bool, StoreError> {
        self.connected_secret_if_current(addr, pin, remember, credential_write_token())
            .map(Option::unwrap_or_default)
    }

    /// None means a later forget or saved credential superseded this write.
    pub fn connected_secret_if_current(
        &self,
        addr: SocketAddr,
        pin: HostIdentity,
        remember: Option<&ConnectionSecret>,
        token: u64,
    ) -> Result<Option<bool>, StoreError> {
        let encoded = remember.map(ConnectionSecret::keyring_bytes);
        self.record_connection(
            addr,
            pin,
            encoded.as_ref().map(|bytes| bytes.as_slice()),
            token,
        )
    }

    fn record_connection(
        &self,
        addr: SocketAddr,
        pin: HostIdentity,
        remember: Option<&[u8]>,
        token: u64,
    ) -> Result<Option<bool>, StoreError> {
        let vault = self.lock_credentials()?;
        let key = (String::new(), addr.to_string());
        if !self.write_is_current(&key, token, remember.is_some()) {
            return Ok(None);
        }
        let transaction = Transaction::new_unchecked(&self.db, TransactionBehavior::Immediate)?;
        let remember = self.allowed_password(token, remember)?;
        let previous = self.lan_row(addr)?;
        if let Some((identity, _)) = &previous
            && identity.parse::<HostIdentity>()? != pin
        {
            return Err(StoreError::Invalid);
        }
        let had_password = previous.is_some_and(|(_, remembered)| remembered);
        let account = remote_account(addr, pin);
        if let Some(code) = remember {
            vault.write_secret(&account, code)?;
        }
        let remembered = had_password || remember.is_some();
        transaction.execute(
            "INSERT INTO lan_recent (endpoint, label, identity, remembered, connected_at)
             VALUES (?1, ?1, ?2, ?3, unixepoch())
             ON CONFLICT(endpoint) DO UPDATE SET remembered=excluded.remembered,
             connected_at=excluded.connected_at",
            params![addr.to_string(), pin.to_string(), remembered],
        )?;
        transaction.commit()?;
        self.note_connection(key, token, remember.is_some());
        Ok(Some(remembered))
    }

    /// A manual correction (including clearing the address) takes precedence
    /// over the host's automatically selected network interface.
    pub fn set_device_mac(
        &self,
        origin: &str,
        target: &str,
        mac: Option<nexdesk_core::MacAddress>,
    ) -> Result<(), StoreError> {
        let mac = mac.map(|value| value.to_string());
        let changed = if origin.is_empty() {
            self.db.execute(
                "UPDATE lan_recent SET mac_address=?2, mac_manual=1 WHERE endpoint=?1",
                params![target, mac],
            )?
        } else {
            self.db.execute(
                "UPDATE id_recent SET mac_address=?3, mac_manual=1 WHERE origin=?1 AND device=?2",
                params![origin, target, mac],
            )?
        };
        if changed == 1 {
            Ok(())
        } else {
            Err(StoreError::Invalid)
        }
    }

    pub fn update_recent_metadata(
        &self,
        addr: SocketAddr,
        host_name: Option<&str>,
        host_os: Option<&str>,
    ) -> Result<(), StoreError> {
        self.write_recent_metadata("", &addr.to_string(), None, host_name, host_os, None)
    }

    /// An asynchronous viewer may only update the record it established.
    pub fn update_connection_metadata(
        &self,
        origin: &str,
        target: &str,
        identity: HostIdentity,
        token: u64,
        host: (Option<&str>, Option<&str>),
        mac: Option<nexdesk_core::MacAddress>,
    ) -> Result<(), StoreError> {
        let _guard = self.lock_credentials()?;
        let current = self
            .credential_orders
            .lock()
            .unwrap_or_else(|error| error.into_inner())
            .devices
            .get(&(origin.to_owned(), target.to_owned()))
            .is_some_and(|order| order.connected == token && order.forgotten <= token);
        if !current {
            return Ok(());
        }
        self.write_recent_metadata(origin, target, Some(identity), host.0, host.1, mac)
    }

    fn write_recent_metadata(
        &self,
        origin: &str,
        target: &str,
        identity: Option<HostIdentity>,
        host_name: Option<&str>,
        host_os: Option<&str>,
        mac: Option<nexdesk_core::MacAddress>,
    ) -> Result<(), StoreError> {
        let mac = mac.map(|value| value.to_string());
        let (name, os) = recent_metadata(host_name, host_os);
        if name.is_none() && os.is_none() && mac.is_none() {
            return Ok(());
        }
        let identity = identity.map(|pin| pin.to_string());
        if origin.is_empty() {
            self.db.execute(
                "UPDATE lan_recent SET host_name=COALESCE(?2,host_name), host_os=COALESCE(?3,host_os),
                 mac_address=CASE WHEN mac_manual=0 THEN COALESCE(?5,mac_address) ELSE mac_address END
                 WHERE endpoint=?1 AND (?4 IS NULL OR identity=?4)",
                params![target, name, os, identity, mac],
            )?;
        } else {
            self.db.execute(
                "UPDATE id_recent SET host_name=COALESCE(?3,host_name), host_os=COALESCE(?4,host_os),
                 mac_address=CASE WHEN mac_manual=0 THEN COALESCE(?6,mac_address) ELSE mac_address END
                 WHERE origin=?1 AND device=?2 AND (?5 IS NULL OR identity=?5)",
                params![origin, target, name, os, identity, mac],
            )?;
        }
        Ok(())
    }

    pub fn rename(&self, addr: SocketAddr, label: &str) -> Result<(), StoreError> {
        let label = label.trim();
        if label.is_empty() || label.chars().count() > 64 || label.chars().any(char::is_control) {
            return Err(StoreError::Invalid);
        }
        self.db.execute(
            "UPDATE lan_recent SET label=?2 WHERE endpoint=?1",
            params![addr.to_string(), label],
        )?;
        Ok(())
    }

    pub fn set_recent_group(
        &self,
        origin: &str,
        target: &str,
        name: &str,
    ) -> Result<(), StoreError> {
        let name = name.trim();
        if name.chars().count() > 40 || name.chars().any(char::is_control) {
            return Err(StoreError::Invalid);
        }
        if name.is_empty() {
            self.db.execute(
                "DELETE FROM recent_group WHERE origin=?1 AND target=?2",
                params![origin, target],
            )?;
        } else {
            let changed = self.db.execute(
                "INSERT INTO recent_group (origin, target, name)
                 SELECT ?1,?2,?3 WHERE
                     (?1='' AND EXISTS(SELECT 1 FROM lan_recent WHERE endpoint=?2)) OR
                     EXISTS(SELECT 1 FROM id_recent WHERE origin=?1 AND device=?2)
                 ON CONFLICT(origin,target) DO UPDATE SET name=excluded.name",
                params![origin, target, name],
            )?;
            if changed == 0 {
                return Err(StoreError::Invalid);
            }
        }
        Ok(())
    }

    pub fn forget(&self, addr: SocketAddr, remove_recent: bool) -> Result<(), StoreError> {
        let vault = self.lock_credentials()?;
        let transaction = Transaction::new_unchecked(&self.db, TransactionBehavior::Immediate)?;
        let retired = if let Some((pin, true)) = self.lan_row(addr)? {
            let account = remote_account(addr, pin.parse()?);
            vault.delete_secret(&account)?;
            Some(account)
        } else {
            None
        };
        transaction.execute(
            if remove_recent {
                "DELETE FROM lan_recent WHERE endpoint=?1"
            } else {
                "UPDATE lan_recent SET remembered=0 WHERE endpoint=?1"
            },
            [addr.to_string()],
        )?;
        if remove_recent {
            transaction.execute(
                "DELETE FROM lan_pairing WHERE endpoint=?1",
                [addr.to_string()],
            )?;
            self.set_recent_group("", &addr.to_string(), "")?;
        }
        transaction.commit()?;
        self.note_forget("", addr.to_string());
        if let Some(account) = retired {
            vault.retire_legacy_secret(&account);
        }
        Ok(())
    }

    pub fn host_preferences(&self) -> Result<Option<HostPreferences>, StoreError> {
        self.db
            .query_row(
                "SELECT l.address,l.port,l.source,COALESCE(r.path,''),COALESCE(d.origin,'')
                 FROM lan_listener l LEFT JOIN lan_share_root r ON r.id=l.id
                 LEFT JOIN id_host_preferences d ON d.id=l.id WHERE l.id=1",
                [],
                |row| {
                    Ok(HostPreferences {
                        address: row.get(0)?,
                        port: row.get(1)?,
                        source: row.get(2)?,
                        share_root: row.get(3)?,
                        directory: row.get(4)?,
                    })
                },
            )
            .optional()
            .map_err(StoreError::from)
    }

    pub fn display_mode(
        &self,
        identity: HostIdentity,
        display: &str,
    ) -> Result<Option<DisplayMode>, StoreError> {
        Ok(self.db.query_row(
            "SELECT width,height,refresh_millihz FROM lan_display_modes WHERE identity=?1 AND display=?2",
            params![identity.to_string(), display],
            |row| Ok(DisplayMode { width: row.get(0)?, height: row.get(1)?, refresh_millihz: row.get(2)? }),
        ).optional()?.filter(|mode| mode.valid()))
    }

    pub fn confirm_display_mode(
        &self,
        identity: HostIdentity,
        display: &str,
        mode: DisplayMode,
    ) -> Result<(), StoreError> {
        if display.is_empty() || display.len() > 64 || !mode.valid() {
            return Err(StoreError::Invalid);
        }
        self.db.execute(
            "INSERT INTO lan_display_modes (identity,display,width,height,refresh_millihz) VALUES (?1,?2,?3,?4,?5)
             ON CONFLICT(identity,display) DO UPDATE SET width=excluded.width,height=excluded.height,refresh_millihz=excluded.refresh_millihz",
            params![identity.to_string(), display, mode.width, mode.height, mode.refresh_millihz],
        )?;
        Ok(())
    }

    pub fn save_host_preferences(&self, settings: &HostPreferences) -> Result<(), StoreError> {
        let origin = settings.directory.trim();
        if !origin.is_empty() {
            origin
                .parse::<nexdesk_directory::ServerOrigin>()
                .map_err(|_| StoreError::Invalid)?;
        }
        let transaction = Transaction::new_unchecked(&self.db, TransactionBehavior::Immediate)?;
        transaction.execute(
            "INSERT INTO lan_listener (id,address,port,source) VALUES (1,?1,?2,?3)
             ON CONFLICT(id) DO UPDATE SET address=excluded.address,port=excluded.port,source=excluded.source",
            params![settings.address, settings.port, settings.source],
        )?;
        transaction.execute(
            "INSERT INTO lan_share_root (id,path) VALUES (1,?1)
             ON CONFLICT(id) DO UPDATE SET path=excluded.path",
            [&settings.share_root],
        )?;
        transaction.execute(
            "INSERT INTO id_host_preferences (id,origin) VALUES (1,?1)
             ON CONFLICT(id) DO UPDATE SET origin=excluded.origin",
            [origin],
        )?;
        transaction.commit()?;
        Ok(())
    }
}

pub fn local_host() -> Result<(AccessCode, HostPairing), StoreError> {
    host_credential(&Store::open()?, HOST_ACCOUNT)
}

pub fn directory_host() -> Result<(AccessCode, HostPairing), StoreError> {
    Store::open()?.directory_host()
}

impl Store {
    pub fn directory_host(&self) -> Result<(AccessCode, HostPairing), StoreError> {
        host_credential(self, DIRECTORY_HOST_ACCOUNT)
    }
}

fn host_credential(store: &Store, account: &str) -> Result<(AccessCode, HostPairing), StoreError> {
    let vault = store.lock_credentials()?;
    if let Some(bytes) = vault.read_secret(account)? {
        return decode_host(&bytes);
    }
    let code = AccessCode::generate()?;
    let pairing = HostPairing::enroll(&code)?;
    save_host_credential(&vault, account, &code, &pairing)?;
    Ok((code, pairing))
}

fn decode_host(bytes: &[u8]) -> Result<(AccessCode, HostPairing), StoreError> {
    let (version, payload) = bytes.split_first().ok_or(StoreError::Invalid)?;
    if *version != PROFILE_VERSION || payload.len() <= 6 {
        return Err(StoreError::Invalid);
    }
    let (code, setup) = payload.split_at(6);
    let code = AccessCode::parse(code)?;
    let pairing = HostPairing::from_setup(&code, setup)?;
    Ok((code, pairing))
}

pub fn save_local_host(code: &AccessCode, pairing: &HostPairing) -> Result<(), StoreError> {
    let store = Store::open()?;
    save_host_credential(&store.lock_credentials()?, HOST_ACCOUNT, code, pairing)
}

pub fn save_directory_host(code: &AccessCode, pairing: &HostPairing) -> Result<(), StoreError> {
    let store = Store::open()?;
    save_host_credential(
        &store.lock_credentials()?,
        DIRECTORY_HOST_ACCOUNT,
        code,
        pairing,
    )
}

fn save_host_credential(
    vault: &LockedVault<'_>,
    account: &str,
    code: &AccessCode,
    pairing: &HostPairing,
) -> Result<(), StoreError> {
    let setup = pairing.export_setup();
    let mut payload = Zeroizing::new(Vec::with_capacity(7 + setup.len()));
    payload.push(PROFILE_VERSION);
    payload.extend_from_slice(code.as_bytes());
    payload.extend_from_slice(&setup);
    vault.write_secret(account, &payload)
}

fn remote_account(addr: SocketAddr, identity: HostIdentity) -> String {
    format!("remote:{addr}:{identity}")
}
