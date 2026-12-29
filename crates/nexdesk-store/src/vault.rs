use std::{cell::OnceCell, ffi::OsStr, fs::File, io, path::Path};

#[cfg(all(unix, any(target_os = "macos", test)))]
use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};
#[cfg(all(windows, test))]
use std::os::windows::fs::OpenOptionsExt;
#[cfg(any(target_os = "macos", test))]
use std::{
    fs::{self, OpenOptions},
    io::{Read, Write},
    path::PathBuf,
};

use ring::{
    aead::{self, Aad, LessSafeKey, Nonce, UnboundKey},
    rand::{SecureRandom, SystemRandom},
};
use rusqlite::{OptionalExtension, params};
use zeroize::Zeroizing;

use crate::{Store, StoreError};

const SERVICE: &str = "dev.nexdesk.lan";
const MASTER_ACCOUNT: &str = "vault-master-key-v1";
const KEY_LEN: usize = 32;
type MasterKey = Zeroizing<[u8; KEY_LEN]>;

pub(super) struct Vault {
    service: String,
    storage: KeyStorage,
    master: OnceCell<MasterKey>,
}

enum KeyStorage {
    Memory,
    #[cfg(any(target_os = "macos", test))]
    File(PathBuf),
    #[cfg(any(target_os = "windows", target_os = "linux"))]
    Keyring,
}

impl Vault {
    pub(super) fn new(database: &Path, namespace: Option<&OsStr>) -> Result<Self, StoreError> {
        let namespace = namespace.map(validate_namespace).transpose()?;
        let storage = if database == Path::new(":memory:") {
            KeyStorage::Memory
        } else {
            #[cfg(target_os = "macos")]
            {
                KeyStorage::File(key_path(database, namespace))
            }
            #[cfg(any(target_os = "windows", target_os = "linux"))]
            {
                KeyStorage::Keyring
            }
            #[cfg(not(any(target_os = "macos", target_os = "windows", target_os = "linux")))]
            return Err(StoreError::DataDirectory);
        };
        Ok(Self {
            service: namespace.map_or_else(|| SERVICE.to_owned(), |ns| format!("{SERVICE}.{ns}")),
            storage,
            master: OnceCell::new(),
        })
    }

    pub(super) fn protect_directory(&self) -> Result<(), StoreError> {
        #[cfg(all(unix, any(target_os = "macos", test)))]
        if let KeyStorage::File(path) = &self.storage {
            let directory = path.parent().ok_or(StoreError::DataDirectory)?;
            let metadata = fs::metadata(directory).map_err(unavailable)?;
            if metadata.permissions().mode() & 0o7777 != 0o700 {
                fs::set_permissions(directory, fs::Permissions::from_mode(0o700))
                    .map_err(unavailable)?;
            }
        }
        Ok(())
    }
}

/// Access to secrets is scoped to the Store's interprocess credential lock.
pub(super) struct LockedVault<'a> {
    store: &'a Store,
    _lock: Option<File>,
}

impl<'a> LockedVault<'a> {
    pub(super) fn new(store: &'a Store, lock: Option<File>) -> Self {
        Self { store, _lock: lock }
    }

    pub(super) fn read_secret(
        &self,
        account: &str,
    ) -> Result<Option<Zeroizing<Vec<u8>>>, StoreError> {
        let secret = self.read_encrypted(account)?;
        #[cfg(any(target_os = "windows", target_os = "linux"))]
        if secret.is_none() && matches!(self.store.vault.storage, KeyStorage::Keyring) {
            return self.migrate_legacy_secret(account);
        }
        Ok(secret)
    }

    // New account namespaces never had legacy system keyring entries. A
    // signed-out status check must not prompt to unlock the system keyring.
    pub(super) fn read_encrypted(
        &self,
        account: &str,
    ) -> Result<Option<Zeroizing<Vec<u8>>>, StoreError> {
        check_account(account)?;
        let service = &self.store.vault.service;
        let encrypted: Option<(Vec<u8>, Vec<u8>)> = self
            .store
            .db
            .query_row(
                "SELECT nonce,ciphertext FROM encrypted_secrets WHERE service=?1 AND account=?2",
                params![service, account],
                |row| Ok((row.get(0)?, row.get(1)?)),
            )
            .optional()?;
        if let Some((nonce, bytes)) = encrypted {
            let nonce =
                Nonce::try_assume_unique_for_key(&nonce).map_err(|_| StoreError::Invalid)?;
            let mut bytes = Zeroizing::new(bytes);
            let length = self
                .cipher()?
                .open_in_place(nonce, Aad::from(aad(service, account)), &mut bytes)
                .map_err(|_| StoreError::Invalid)?
                .len();
            bytes.truncate(length);
            return Ok(Some(bytes));
        }
        Ok(None)
    }

    pub(super) fn write_secret(&self, account: &str, secret: &[u8]) -> Result<(), StoreError> {
        check_account(account)?;
        let service = &self.store.vault.service;
        let mut nonce = [0; aead::NONCE_LEN];
        fill_random(&mut nonce)?;
        let mut bytes = Zeroizing::new(Vec::with_capacity(
            secret.len() + aead::AES_256_GCM.tag_len(),
        ));
        bytes.extend_from_slice(secret);
        self.cipher()?
            .seal_in_place_append_tag(
                Nonce::assume_unique_for_key(nonce),
                Aad::from(aad(service, account)),
                &mut *bytes,
            )
            .map_err(|_| StoreError::Invalid)?;
        self.store.db.execute(
            "INSERT INTO encrypted_secrets VALUES (?1,?2,?3,?4)
             ON CONFLICT(service,account) DO UPDATE SET
               nonce=excluded.nonce,ciphertext=excluded.ciphertext",
            params![service, account, nonce.as_slice(), bytes.as_slice()],
        )?;
        Ok(())
    }

    pub(super) fn delete_secret(&self, account: &str) -> Result<(), StoreError> {
        check_account(account)?;
        #[cfg(any(target_os = "windows", target_os = "linux"))]
        if matches!(self.store.vault.storage, KeyStorage::Keyring) {
            // Prevent an obsolete keyring entry from being restored after deletion.
            self.mark_legacy_checked(account)?;
        }
        self.store.db.execute(
            "DELETE FROM encrypted_secrets WHERE service=?1 AND account=?2",
            params![self.store.vault.service, account],
        )?;
        if self.store.db.is_autocommit() {
            self.retire_legacy_secret(account);
        }
        Ok(())
    }

    /// Remove legacy copies only after the encrypted replacement or deletion commits.
    pub(super) fn retire_legacy_secret(&self, account: &str) {
        #[cfg(any(target_os = "windows", target_os = "linux"))]
        if matches!(self.store.vault.storage, KeyStorage::Keyring)
            && let Ok(entry) = self.keyring_entry(account)
        {
            // The new vault is already authoritative, including after a removal.
            let _ = entry.delete_credential();
        }
        #[cfg(not(any(target_os = "windows", target_os = "linux")))]
        let _ = account;
    }

    #[cfg(any(target_os = "windows", target_os = "linux"))]
    fn migrate_legacy_secret(
        &self,
        account: &str,
    ) -> Result<Option<Zeroizing<Vec<u8>>>, StoreError> {
        let checked: bool = self.store.db.query_row(
            "SELECT EXISTS (
                SELECT 1 FROM vault_legacy_checked WHERE service=?1 AND account=?2
             )",
            params![self.store.vault.service, account],
            |row| row.get(0),
        )?;
        if checked {
            return Ok(None);
        }
        let secret = self.read_keyring(account)?;
        if let Some(secret) = &secret {
            self.write_secret(account, secret)?;
            if self.store.db.is_autocommit() {
                self.retire_legacy_secret(account);
            }
        }
        self.mark_legacy_checked(account)?;
        Ok(secret)
    }

    #[cfg(any(target_os = "windows", target_os = "linux"))]
    fn mark_legacy_checked(&self, account: &str) -> Result<(), StoreError> {
        self.store.db.execute(
            "INSERT OR IGNORE INTO vault_legacy_checked VALUES (?1,?2)",
            params![self.store.vault.service, account],
        )?;
        Ok(())
    }

    #[cfg(any(target_os = "windows", target_os = "linux"))]
    fn keyring_entry(&self, account: &str) -> Result<keyring::Entry, StoreError> {
        keyring::Entry::new(&self.store.vault.service, account).map_err(unavailable)
    }

    #[cfg(any(target_os = "windows", target_os = "linux"))]
    fn read_keyring(&self, account: &str) -> Result<Option<Zeroizing<Vec<u8>>>, StoreError> {
        match self.keyring_entry(account)?.get_secret() {
            Ok(secret) => Ok(Some(Zeroizing::new(secret))),
            Err(keyring::Error::NoEntry) => Ok(None),
            Err(error) => Err(unavailable(error)),
        }
    }

    fn cipher(&self) -> Result<LessSafeKey, StoreError> {
        let vault = &self.store.vault;
        let master = match vault.master.get() {
            Some(master) => master,
            None => {
                let loaded = self.load_master()?;
                vault.master.get_or_init(|| loaded)
            }
        };
        let key = UnboundKey::new(&aead::CHACHA20_POLY1305, master.as_ref())
            .map_err(|_| StoreError::Invalid)?;
        Ok(LessSafeKey::new(key))
    }

    fn load_master(&self) -> Result<MasterKey, StoreError> {
        match &self.store.vault.storage {
            KeyStorage::Memory => new_key(),
            #[cfg(any(target_os = "macos", test))]
            KeyStorage::File(path) => {
                if let Some(master) = read_key_file(path)? {
                    return Ok(master);
                }
                let master = self.new_persistent_master()?;
                write_key_file(path, &master)?;
                Ok(master)
            }
            #[cfg(any(target_os = "windows", target_os = "linux"))]
            KeyStorage::Keyring => {
                if let Some(bytes) = self.read_keyring(MASTER_ACCOUNT)? {
                    let master = bytes
                        .as_slice()
                        .try_into()
                        .map_err(|_| StoreError::Invalid)?;
                    return Ok(Zeroizing::new(master));
                }
                let master = self.new_persistent_master()?;
                self.keyring_entry(MASTER_ACCOUNT)?
                    .set_secret(master.as_ref())
                    .map_err(unavailable)?;
                Ok(master)
            }
        }
    }

    #[cfg(any(target_os = "macos", target_os = "windows", target_os = "linux", test))]
    fn new_persistent_master(&self) -> Result<MasterKey, StoreError> {
        let has_secrets: bool = self.store.db.query_row(
            "SELECT EXISTS(SELECT 1 FROM encrypted_secrets WHERE service=?1)",
            [&self.store.vault.service],
            |row| row.get(0),
        )?;
        if has_secrets {
            // A missing master must never be replaced while existing data needs it.
            return Err(StoreError::Invalid);
        }
        new_key()
    }
}

fn validate_namespace(namespace: &OsStr) -> Result<&str, StoreError> {
    let namespace = namespace.to_str().ok_or(StoreError::Invalid)?;
    if namespace.is_empty()
        || namespace.len() > 48
        || !namespace
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || byte == b'-')
    {
        return Err(StoreError::Invalid);
    }
    Ok(namespace)
}

fn check_account(account: &str) -> Result<(), StoreError> {
    if account.is_empty() || account == MASTER_ACCOUNT || account.contains('\0') {
        return Err(StoreError::Invalid);
    }
    Ok(())
}

fn aad(service: &str, account: &str) -> String {
    format!("{service}\0{account}")
}

fn unavailable(error: impl std::error::Error + Send + Sync + 'static) -> StoreError {
    StoreError::Credentials(Box::new(error))
}

fn fill_random(bytes: &mut [u8]) -> Result<(), StoreError> {
    SystemRandom::new()
        .fill(bytes)
        .map_err(|_| unavailable(io::Error::other("system random generator unavailable")))
}

fn new_key() -> Result<MasterKey, StoreError> {
    let mut key = Zeroizing::new([0; KEY_LEN]);
    fill_random(key.as_mut())?;
    Ok(key)
}

#[cfg(any(target_os = "macos", test))]
fn key_path(database: &Path, namespace: Option<&str>) -> PathBuf {
    match namespace {
        Some(namespace) => database.with_file_name(format!("vault.{namespace}.key")),
        None => database.with_file_name("vault.key"),
    }
}

#[cfg(any(target_os = "macos", test))]
fn read_key_file(path: &Path) -> Result<Option<MasterKey>, StoreError> {
    let mut options = OpenOptions::new();
    options.read(true);
    #[cfg(unix)]
    options.custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK);
    #[cfg(windows)]
    options.custom_flags(0x0020_0000); // FILE_FLAG_OPEN_REPARSE_POINT
    let mut file = match options.open(path) {
        Ok(file) => file,
        Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(None),
        Err(error) => return Err(unavailable(error)),
    };
    let metadata = file.metadata().map_err(unavailable)?;
    if !metadata.is_file() || metadata.len() != KEY_LEN as u64 {
        return Err(StoreError::Invalid);
    }
    #[cfg(unix)]
    if metadata.permissions().mode() & 0o077 != 0 {
        return Err(unavailable(io::Error::new(
            io::ErrorKind::PermissionDenied,
            "vault.key must not be accessible by group or others (expected mode 0600)",
        )));
    }
    #[cfg(target_os = "macos")]
    nexdesk_platform::exclude_from_backup(&file).map_err(unavailable)?;
    let mut master = Zeroizing::new([0; KEY_LEN]);
    file.read_exact(master.as_mut()).map_err(unavailable)?;
    Ok(Some(master))
}

#[cfg(any(target_os = "macos", test))]
fn write_key_file(path: &Path, master: &MasterKey) -> Result<(), StoreError> {
    let mut random = [0; 8];
    fill_random(&mut random)?;
    let temporary = path.with_extension(format!("key.{:016x}.tmp", u64::from_ne_bytes(random)));
    let mut options = OpenOptions::new();
    options.write(true).create_new(true);
    #[cfg(unix)]
    options.mode(0o600);
    let mut file = options.open(&temporary).map_err(unavailable)?;
    let result = (|| -> io::Result<()> {
        #[cfg(unix)]
        file.set_permissions(fs::Permissions::from_mode(0o600))?;
        #[cfg(target_os = "macos")]
        nexdesk_platform::exclude_from_backup(&file)?;
        file.write_all(master.as_ref())?;
        file.sync_all()?;
        drop(file);
        fs::rename(&temporary, path)?;
        #[cfg(unix)]
        if let Some(parent) = path.parent() {
            File::open(parent)?.sync_all()?;
        }
        Ok(())
    })();
    if result.is_err() {
        let _ = fs::remove_file(&temporary);
    }
    result.map_err(unavailable)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn open_file(directory: &Path, namespace: Option<&str>) -> Result<Store, StoreError> {
        let database = directory.join("desktop.sqlite3");
        let mut vault = Vault::new(&database, namespace.map(OsStr::new))?;
        // Exercise the macOS storage policy without accessing the test user's keyring.
        vault.storage = KeyStorage::File(key_path(&database, namespace));
        Store::open_at_with_vault(&database, vault)
    }

    #[test]
    fn credentials_round_trip_update_with_a_fresh_nonce_and_delete() -> Result<(), StoreError> {
        let store = Store::open_at(Path::new(":memory:"))?;
        let vault = store.lock_credentials()?;
        let stored = || {
            store.db.query_row(
                "SELECT nonce,ciphertext FROM encrypted_secrets WHERE account='fixture'",
                [],
                |row| Ok((row.get::<_, Vec<u8>>(0)?, row.get::<_, Vec<u8>>(1)?)),
            )
        };
        assert!(vault.read_secret("fixture")?.is_none());
        vault.write_secret("fixture", b"fixture secret")?;
        let (nonce, ciphertext) = stored()?;
        assert_eq!(nonce.len(), aead::NONCE_LEN);
        assert_ne!(&ciphertext[..b"fixture secret".len()], b"fixture secret");
        assert_eq!(&**vault.read_secret("fixture")?.unwrap(), b"fixture secret");
        vault.write_secret("fixture", b"changed secret")?;
        assert_ne!(stored()?.0, nonce);
        assert_eq!(&**vault.read_secret("fixture")?.unwrap(), b"changed secret");
        vault.delete_secret("fixture")?;
        assert!(vault.read_secret("fixture")?.is_none());
        Ok(())
    }

    #[test]
    fn changing_the_account_invalidates_the_ciphertext() -> Result<(), StoreError> {
        let store = Store::open_at(Path::new(":memory:"))?;
        let vault = store.lock_credentials()?;
        vault.write_secret("original", b"fixture")?;
        store.db.execute(
            "UPDATE encrypted_secrets SET account='renamed' WHERE account='original'",
            [],
        )?;
        assert!(matches!(
            vault.read_secret("renamed"),
            Err(StoreError::Invalid)
        ));
        Ok(())
    }

    #[test]
    fn namespaced_vaults_isolate_accounts_in_the_same_database()
    -> Result<(), Box<dyn std::error::Error>> {
        let directory = tempfile::tempdir()?;
        let first = open_file(directory.path(), Some("first"))?;
        let second = open_file(directory.path(), Some("second"))?;
        first.lock_credentials()?.write_secret("shared", b"first")?;
        assert!(second.lock_credentials()?.read_secret("shared")?.is_none());
        second
            .lock_credentials()?
            .write_secret("shared", b"second")?;
        let vault = first.lock_credentials()?;
        assert_eq!(&**vault.read_secret("shared")?.unwrap(), b"first");
        vault.delete_secret("shared")?;
        drop(vault);
        assert_eq!(
            &**second.lock_credentials()?.read_secret("shared")?.unwrap(),
            b"second"
        );
        assert!(directory.path().join("vault.first.key").is_file());
        assert!(directory.path().join("vault.second.key").is_file());
        assert!(!directory.path().join("vault.key").exists());
        assert!(matches!(
            Vault::new(Path::new(":memory:"), Some(OsStr::new("../secret"))),
            Err(StoreError::Invalid)
        ));
        Ok(())
    }

    #[cfg(unix)]
    #[test]
    fn key_file_refuses_links_and_does_not_repair_insecure_permissions()
    -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempfile::tempdir()?;
        let key = dir.path().join("vault.key");
        let link = dir.path().join("linked.key");
        write_key_file(&key, &new_key()?)?;
        std::os::unix::fs::symlink(&key, &link)?;
        assert!(matches!(
            read_key_file(&link),
            Err(StoreError::Credentials(_))
        ));
        for mode in [0o640, 0o604] {
            fs::set_permissions(&key, fs::Permissions::from_mode(mode))?;
            assert!(matches!(
                read_key_file(&key),
                Err(StoreError::Credentials(_))
            ));
            assert_eq!(fs::metadata(&key)?.permissions().mode() & 0o777, mode);
        }
        fs::remove_file(&key)?;
        assert!(read_key_file(&link).is_err());
        Ok(())
    }

    #[test]
    fn file_master_survives_reopen_and_missing_key_is_not_replaced()
    -> Result<(), Box<dyn std::error::Error>> {
        let directory = tempfile::tempdir()?;
        let path = directory.path().join("vault.key");
        let read = |store: &Store| store.lock_credentials()?.read_secret("fixture");
        {
            let store = open_file(directory.path(), None)?;
            assert!(read(&store)?.is_none());
            assert!(!path.exists());
            store
                .lock_credentials()?
                .write_secret("fixture", b"stored")?;
        }
        assert_eq!(fs::metadata(&path)?.len(), KEY_LEN as u64);
        #[cfg(unix)]
        {
            assert_eq!(
                fs::metadata(directory.path())?.permissions().mode() & 0o7777,
                0o700
            );
            assert_eq!(fs::metadata(&path)?.permissions().mode() & 0o7777, 0o600);
        }
        assert_eq!(
            &**read(&open_file(directory.path(), None)?)?.unwrap(),
            b"stored"
        );
        fs::remove_file(&path)?;
        let store = open_file(directory.path(), None)?;
        assert!(matches!(read(&store), Err(StoreError::Invalid)));
        assert!(matches!(
            store.lock_credentials()?.write_secret("new", b"unrelated"),
            Err(StoreError::Invalid)
        ));
        assert!(!path.exists());
        Ok(())
    }

    #[test]
    fn concurrent_first_use_shares_one_file_master() -> Result<(), Box<dyn std::error::Error>> {
        let directory = tempfile::tempdir()?;
        let first = open_file(directory.path(), None)?;
        let second = open_file(directory.path(), None)?;
        let start = std::sync::Barrier::new(2);
        std::thread::scope(|threads| -> Result<(), StoreError> {
            let store_first = threads.spawn(|| {
                let store = first;
                start.wait();
                store.lock_credentials()?.write_secret("first", b"one")
            });
            start.wait();
            second.lock_credentials()?.write_secret("second", b"two")?;
            store_first.join().unwrap()?;
            Ok(())
        })?;
        let store = open_file(directory.path(), None)?;
        let vault = store.lock_credentials()?;
        assert_eq!(&**vault.read_secret("first")?.unwrap(), b"one");
        assert_eq!(&**vault.read_secret("second")?.unwrap(), b"two");
        Ok(())
    }
}
