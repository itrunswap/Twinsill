use nexdesk_core::DeviceId;
use nexdesk_directory::ServerOrigin;
use nexdesk_session::pairing::{AccessCode, ConnectionSecret, HostIdentity};
use rusqlite::{OptionalExtension, Transaction, TransactionBehavior, params};
use serde::Serialize;

use super::{Store, StoreError, credential_write_token};

#[derive(Serialize)]
pub struct RecentDirectory {
    pub origin: String,
    pub device: String,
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

impl Store {
    pub fn directory_recent(&self) -> Result<Vec<RecentDirectory>, StoreError> {
        let mut statement = self.db.prepare(
            "SELECT r.origin, device, label, identity, remembered, connected_at, COALESCE(g.name,''), r.host_name, r.host_os, r.mac_address
             FROM id_recent r LEFT JOIN recent_group g ON g.origin=r.origin AND g.target=r.device
             ORDER BY connected_at DESC, r.origin, device LIMIT 32",
        )?;
        let rows = statement.query_map([], |row| {
            Ok(RecentDirectory {
                origin: row.get(0)?,
                device: row.get(1)?,
                label: row.get(2)?,
                identity: row.get(3)?,
                remembered: row.get(4)?,
                connected_at: row.get(5)?,
                group: row.get(6)?,
                host_name: row.get(7)?,
                host_os: row.get(8)?,
                mac_address: row.get(9)?,
            })
        })?;
        rows.collect::<Result<Vec<_>, _>>()
            .map_err(StoreError::from)
    }

    pub fn directory_pin(
        &self,
        origin: &ServerOrigin,
        device: &DeviceId,
    ) -> Result<Option<HostIdentity>, StoreError> {
        self.directory_row(origin, device)?
            .map(|(identity, _)| identity.parse().map_err(StoreError::from))
            .transpose()
    }

    pub fn directory_code(
        &self,
        origin: &ServerOrigin,
        device: &DeviceId,
    ) -> Result<Option<(HostIdentity, AccessCode)>, StoreError> {
        Ok(self
            .directory_secret(origin, device)?
            .and_then(|(pin, secret)| match secret {
                ConnectionSecret::Temporary(code) => Some((pin, code)),
                ConnectionSecret::Security(_) => None,
            }))
    }

    pub fn directory_secret(
        &self,
        origin: &ServerOrigin,
        device: &DeviceId,
    ) -> Result<Option<(HostIdentity, ConnectionSecret)>, StoreError> {
        let vault = self.lock_credentials()?;
        let Some((identity, true)) = self.directory_row(origin, device)? else {
            return Ok(None);
        };
        let pin = identity.parse()?;
        let secret = vault.read_secret(&account(origin, device, pin))?;
        secret
            .map(|code| Ok((pin, ConnectionSecret::from_keyring(&code)?)))
            .transpose()
    }

    pub fn directory_connected(
        &self,
        origin: &ServerOrigin,
        device: &DeviceId,
        pin: HostIdentity,
        remember: Option<&AccessCode>,
    ) -> Result<bool, StoreError> {
        self.record_directory_connection(
            origin,
            device,
            pin,
            remember.map(AccessCode::as_bytes),
            credential_write_token(),
        )
        .map(Option::unwrap_or_default)
    }

    pub fn directory_connected_secret(
        &self,
        origin: &ServerOrigin,
        device: &DeviceId,
        pin: HostIdentity,
        remember: Option<&ConnectionSecret>,
    ) -> Result<bool, StoreError> {
        self.directory_connected_secret_if_current(
            origin,
            device,
            pin,
            remember,
            credential_write_token(),
        )
        .map(Option::unwrap_or_default)
    }

    /// None means a later forget or saved credential superseded this write on this origin.
    pub fn directory_connected_secret_if_current(
        &self,
        origin: &ServerOrigin,
        device: &DeviceId,
        pin: HostIdentity,
        remember: Option<&ConnectionSecret>,
        token: u64,
    ) -> Result<Option<bool>, StoreError> {
        let encoded = remember.map(ConnectionSecret::keyring_bytes);
        self.record_directory_connection(
            origin,
            device,
            pin,
            encoded.as_ref().map(|bytes| bytes.as_slice()),
            token,
        )
    }

    fn record_directory_connection(
        &self,
        origin: &ServerOrigin,
        device: &DeviceId,
        pin: HostIdentity,
        remember: Option<&[u8]>,
        token: u64,
    ) -> Result<Option<bool>, StoreError> {
        let vault = self.lock_credentials()?;
        let key = (origin.as_str().to_owned(), device.to_string());
        if !self.write_is_current(&key, token, remember.is_some()) {
            return Ok(None);
        }
        let transaction = Transaction::new_unchecked(&self.db, TransactionBehavior::Immediate)?;
        let remember = self.allowed_password(token, remember)?;
        let previous = self.directory_row(origin, device)?;
        if let Some((identity, _)) = &previous
            && identity.parse::<HostIdentity>()? != pin
        {
            return Err(StoreError::Invalid);
        }
        let had_password = previous.is_some_and(|(_, remembered)| remembered);
        let account = account(origin, device, pin);
        if let Some(code) = remember {
            vault.write_secret(&account, code)?;
        }
        let remembered = had_password || remember.is_some();
        transaction.execute(
            "INSERT INTO id_recent (origin, device, label, identity, remembered, connected_at)
             VALUES (?1, ?2, ?2, ?3, ?4, unixepoch())
             ON CONFLICT(origin, device) DO UPDATE SET remembered=excluded.remembered,
             connected_at=excluded.connected_at",
            params![
                origin.as_str(),
                device.to_string(),
                pin.to_string(),
                remembered
            ],
        )?;
        transaction.commit()?;
        self.note_connection(key, token, remember.is_some());
        Ok(Some(remembered))
    }

    pub fn update_directory_metadata(
        &self,
        origin: &ServerOrigin,
        device: &DeviceId,
        host_name: Option<&str>,
        host_os: Option<&str>,
    ) -> Result<(), StoreError> {
        self.write_recent_metadata(
            origin.as_str(),
            &device.to_string(),
            None,
            host_name,
            host_os,
            None,
        )
    }

    pub fn directory_rename(
        &self,
        origin: &ServerOrigin,
        device: &DeviceId,
        label: &str,
    ) -> Result<(), StoreError> {
        let label = label.trim();
        if label.is_empty() || label.chars().count() > 64 || label.chars().any(char::is_control) {
            return Err(StoreError::Invalid);
        }
        self.db.execute(
            "UPDATE id_recent SET label=?3 WHERE origin=?1 AND device=?2",
            params![origin.as_str(), device.to_string(), label],
        )?;
        Ok(())
    }

    pub fn directory_forget(
        &self,
        origin: &ServerOrigin,
        device: &DeviceId,
        remove: bool,
    ) -> Result<(), StoreError> {
        let vault = self.lock_credentials()?;
        let transaction = Transaction::new_unchecked(&self.db, TransactionBehavior::Immediate)?;
        let retired = if let Some((pin, true)) = self.directory_row(origin, device)? {
            let account = account(origin, device, pin.parse()?);
            vault.delete_secret(&account)?;
            Some(account)
        } else {
            None
        };
        transaction.execute(
            if remove {
                "DELETE FROM id_recent WHERE origin=?1 AND device=?2"
            } else {
                "UPDATE id_recent SET remembered=0 WHERE origin=?1 AND device=?2"
            },
            params![origin.as_str(), device.to_string()],
        )?;
        if remove {
            self.set_recent_group(origin.as_str(), &device.to_string(), "")?;
        }
        transaction.commit()?;
        self.note_forget(origin.as_str(), device.to_string());
        if let Some(account) = retired {
            vault.retire_legacy_secret(&account);
        }
        Ok(())
    }

    fn directory_row(
        &self,
        origin: &ServerOrigin,
        device: &DeviceId,
    ) -> Result<Option<(String, bool)>, StoreError> {
        Ok(self
            .db
            .query_row(
                "SELECT identity,remembered FROM id_recent WHERE origin=?1 AND device=?2",
                params![origin.as_str(), device.to_string()],
                |row| Ok((row.get(0)?, row.get(1)?)),
            )
            .optional()?)
    }
}

fn account(origin: &ServerOrigin, device: &DeviceId, pin: HostIdentity) -> String {
    format!("id-v1/{origin}/{device}/{pin}")
}
