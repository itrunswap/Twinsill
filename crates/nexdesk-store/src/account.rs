use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD};
use nexdesk_core::DeviceId;
use nexdesk_directory::{
    ServerOrigin,
    vault_crypto::{Avk, EncryptedPassword, encrypt_device_password},
};
use nexdesk_session::pairing::HostPairing;
use ring::{hmac, signature::Ed25519KeyPair};
use rusqlite::OptionalExtension;
use sha2::{Digest, Sha256};
use zeroize::Zeroizing;

use crate::{DIRECTORY_HOST_ACCOUNT, Store, StoreError, decode_host, vault::LockedVault};

/// Deliberately neither Debug nor Serialize. Only its public summary crosses FFI.
pub struct AccountSession {
    pub user_id: String,
    pub email: String,
    pub access_token: Zeroizing<String>,
    pub refresh_token: Zeroizing<String>,
    pub avk: Avk,
}

fn slot(origin: &ServerOrigin) -> String {
    format!(
        "account-v1:{}",
        URL_SAFE_NO_PAD.encode(Sha256::digest(origin.as_str()))
    )
}

/// Same origin-specific signing identity used by host registration and binding.
pub fn directory_key(
    host: &HostPairing,
    origin: &ServerOrigin,
) -> Result<Ed25519KeyPair, StoreError> {
    let setup = host.export_setup();
    let purpose = hmac::Key::new(hmac::HMAC_SHA256, &setup);
    let seed = hmac::sign(
        &purpose,
        format!("nexdesk/directory/identity/v1\n{origin}").as_bytes(),
    );
    Ed25519KeyPair::from_seed_unchecked(seed.as_ref()).map_err(|_| StoreError::Invalid)
}

fn directory_pairing(vault: &LockedVault<'_>) -> Result<HostPairing, StoreError> {
    let bytes = vault
        .read_secret(DIRECTORY_HOST_ACCOUNT)?
        .ok_or(StoreError::Invalid)?;
    Ok(decode_host(&bytes)?.1)
}

impl Store {
    /// Remember the CLI selection independently of the desktop host setting.
    pub fn cli_directory(&self) -> Result<Option<ServerOrigin>, StoreError> {
        self.db
            .query_row("SELECT origin FROM cli_preferences WHERE id=1", [], |row| {
                row.get::<_, String>(0)
            })
            .optional()?
            .map(|origin| origin.parse().map_err(|_| StoreError::Invalid))
            .transpose()
    }

    pub fn save_cli_directory(&self, origin: &ServerOrigin) -> Result<(), StoreError> {
        self.db.execute(
            "INSERT INTO cli_preferences(id,origin) VALUES(1,?1)
             ON CONFLICT(id) DO UPDATE SET origin=excluded.origin",
            [origin.as_str()],
        )?;
        Ok(())
    }

    pub fn read_account_session(
        &self,
        origin: &ServerOrigin,
    ) -> Result<Option<AccountSession>, StoreError> {
        Self::read_session(&self.lock_credentials()?, origin)
    }

    fn read_session(
        vault: &LockedVault<'_>,
        origin: &ServerOrigin,
    ) -> Result<Option<AccountSession>, StoreError> {
        let Some(bytes) = vault.read_encrypted(&slot(origin))? else {
            return Ok(None);
        };
        let (key, data) = bytes.split_at_checked(32).ok_or(StoreError::Invalid)?;
        let (user_id, email, access, refresh): (String, String, &str, &str) =
            serde_json::from_slice(data).map_err(|_| StoreError::Invalid)?;
        Ok(Some(AccountSession {
            user_id,
            email,
            access_token: Zeroizing::new(access.to_owned()),
            refresh_token: Zeroizing::new(refresh.to_owned()),
            avk: Zeroizing::new(key.try_into().map_err(|_| StoreError::Invalid)?),
        }))
    }

    pub fn write_account_session(
        &self,
        origin: &ServerOrigin,
        session: &AccountSession,
    ) -> Result<(), StoreError> {
        Self::write_session(&self.lock_credentials()?, origin, session)
    }

    fn write_session(
        vault: &LockedVault<'_>,
        origin: &ServerOrigin,
        session: &AccountSession,
    ) -> Result<(), StoreError> {
        let mut data = Zeroizing::new(Vec::with_capacity(2048));
        data.extend_from_slice(session.avk.as_ref());
        serde_json::to_writer(
            &mut *data,
            &(
                &session.user_id,
                &session.email,
                session.access_token.as_str(),
                session.refresh_token.as_str(),
            ),
        )
        .map_err(|_| StoreError::Invalid)?;
        vault.write_secret(&slot(origin), &data)
    }

    /// A late refresh or logout must not overwrite a newer desktop/CLI login.
    /// Hold the profile lock only for this local compare-and-update.
    pub fn update_account_session_if_current(
        &self,
        origin: &ServerOrigin,
        expected_refresh: &str,
        replacement: Option<&AccountSession>,
    ) -> Result<bool, StoreError> {
        let vault = self.lock_credentials()?;
        if Self::read_session(&vault, origin)?
            .is_none_or(|s| s.refresh_token.as_str() != expected_refresh)
        {
            return Ok(false);
        }
        match replacement {
            Some(next) => Self::write_session(&vault, origin, next)?,
            None => vault.delete_secret(&slot(origin))?,
        }
        Ok(true)
    }

    pub fn clear_account_session(&self, origin: &ServerOrigin) -> Result<(), StoreError> {
        self.lock_credentials()?.delete_secret(&slot(origin))
    }

    pub fn sign_device_bind_proof(
        &self,
        origin: &ServerOrigin,
        user_id: &str,
        device_id: &DeviceId,
        nonce: &str,
    ) -> Result<String, StoreError> {
        if [user_id, nonce]
            .iter()
            .any(|s| s.is_empty() || s.chars().any(char::is_control))
        {
            return Err(StoreError::Invalid);
        }
        let pairing = directory_pairing(&self.lock_credentials()?)?;
        let key = directory_key(&pairing, origin)?;
        let message =
            format!("nexdesk/directory/bind/v1\n{origin}\n{user_id}\n{device_id}\n{nonce}");
        Ok(URL_SAFE_NO_PAD.encode(key.sign(message.as_bytes())))
    }

    /// Called only for an explicit sync. Never export a clear host credential.
    pub fn encrypt_current_host_password(
        &self,
        device: &DeviceId,
        key: &Avk,
    ) -> Result<Option<(String, EncryptedPassword)>, StoreError> {
        let vault = self.lock_credentials()?;
        let pairing = directory_pairing(&vault)?;
        let Some(bytes) = self.directory_password_for_sync(&vault, &pairing)? else {
            return Ok(None);
        };
        let password = std::str::from_utf8(&bytes).map_err(|_| StoreError::Invalid)?;
        let encrypted = encrypt_device_password(key, &device.to_string(), password)
            .map_err(|_| StoreError::Invalid)?;
        Ok(Some((pairing.identity().to_string(), encrypted)))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{PasswordMode, save_host_credential};
    use nexdesk_directory::vault_crypto::decrypt_device_password;
    use nexdesk_session::pairing::{AccessCode, ConnectionSecret, CredentialKind};
    use ring::signature::{ED25519, KeyPair, UnparsedPublicKey};

    #[test]
    fn cli_origin_upgrades_v6_and_survives_reopen() -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempfile::tempdir()?;
        let origin = "https://account.example.test".parse()?;
        let store = Store::open_in(dir.path())?;
        let desktop = store.desktop_preferences()?;
        store
            .db
            .execute_batch("DROP TABLE cli_preferences; PRAGMA user_version=6;")?;
        drop(store);
        let store = Store::open_in(dir.path())?;
        assert!(store.cli_directory()?.is_none());
        store.save_cli_directory(&origin)?;
        drop(store);
        let store = Store::open_in(dir.path())?;
        assert_eq!(store.cli_directory()?, Some(origin));
        assert_eq!(store.desktop_preferences()?, desktop);
        Ok(())
    }

    #[test]
    fn session_is_encrypted_and_scoped_by_origin() -> Result<(), Box<dyn std::error::Error>> {
        let store = Store::open_in_memory()?;
        let a = "https://one.test".parse()?;
        let b = "https://two.test".parse()?;
        let session = AccountSession {
            user_id: "user".into(),
            email: "alice@test.example".into(),
            access_token: Zeroizing::new("secret-access".into()),
            refresh_token: Zeroizing::new("secret-refresh".into()),
            avk: Zeroizing::new([42; 32]),
        };
        assert!(store.read_account_session(&a)?.is_none());
        store.write_account_session(&a, &session)?;
        assert!(store.read_account_session(&b)?.is_none());
        let saved = store.read_account_session(&a)?.unwrap();
        assert_eq!(saved.email, session.email);
        assert_eq!(saved.access_token, session.access_token);
        assert_eq!(saved.refresh_token, session.refresh_token);
        assert!(!store.update_account_session_if_current(&a, "stale", None)?);
        assert!(!store.update_account_session_if_current(&a, "stale", Some(&session))?);
        assert!(store.update_account_session_if_current(
            &a,
            &saved.refresh_token,
            Some(&session)
        )?);
        assert_eq!(saved.avk, session.avk);
        let data: Vec<u8> =
            store
                .db
                .query_row("SELECT ciphertext FROM encrypted_secrets", [], |r| r.get(0))?;
        assert!(
            !data
                .windows(6)
                .any(|w| w == b"secret" || w == b"alice@" || w == [42; 6])
        );
        store.write_account_session(&b, &session)?;
        store.clear_account_session(&a)?;
        assert!(store.read_account_session(&a)?.is_none());
        assert!(store.read_account_session(&b)?.is_some());
        Ok(())
    }

    #[test]
    fn binding_and_encrypted_sync_use_the_directory_identity()
    -> Result<(), Box<dyn std::error::Error>> {
        let store = Store::open_in_memory()?;
        let origin = "https://one.test".parse()?;
        let device = "123456789".parse()?;
        let code = AccessCode::generate()?;
        let pairing = HostPairing::enroll(&code)?;
        save_host_credential(
            &store.lock_credentials()?,
            DIRECTORY_HOST_ACCOUNT,
            &code,
            &pairing,
        )?;
        let sig = URL_SAFE_NO_PAD
            .decode(store.sign_device_bind_proof(&origin, "user", &device, "nonce")?)?;
        let key = directory_key(&pairing, &origin)?;
        let public = UnparsedPublicKey::new(&ED25519, key.public_key());
        let msg = b"nexdesk/directory/bind/v1\nhttps://one.test\nuser\n123456789\nnonce";
        assert!(public.verify(msg, &sig).is_ok());
        assert!(public.verify(&msg[1..], &sig).is_err());
        let avk = Zeroizing::new([3; 32]);
        assert!(
            store
                .encrypt_current_host_password(&device, &avk)?
                .is_none()
        );
        let secret = ConnectionSecret::parse(b"desk-Password", CredentialKind::Security)?;
        store.save_host_authentication(
            true,
            &pairing,
            PasswordMode::TempAndSecurity,
            Some(&secret),
        )?;
        let (fingerprint, item) = store.encrypt_current_host_password(&device, &avk)?.unwrap();
        assert_eq!(fingerprint, pairing.identity().to_string());
        assert_eq!(
            &*decrypt_device_password(&avk, "123456789", &item)?,
            "desk-Password"
        );
        store.save_host_authentication(true, &pairing, PasswordMode::TempOnly, None)?;
        assert!(
            store
                .encrypt_current_host_password(&device, &avk)?
                .is_none()
        );
        Ok(())
    }
}
