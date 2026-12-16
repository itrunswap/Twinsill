use nexdesk_directory::ServerOrigin;
use nexdesk_session::{
    collaboration::Capabilities,
    controller::{ControllerIdentity, ControllerKey},
};
use rusqlite::{OptionalExtension, Transaction, TransactionBehavior, params};
use serde::Serialize;

use crate::{ApprovalPolicy, Store, StoreError};

const CONTROLLER_ACCOUNT: &str = "desktop-controller-ed25519-v1";
const APPROVAL_DAYS: i64 = 30;
const MAX_DEVICES: i64 = 32;
// Local consent marker only. Never serialize it as a protocol capability.
// Grants written before image support have bit 2 for text and no marker.
const CLIPBOARD_MEDIA_CONSENT: u32 = 1 << 30;

#[derive(Debug, Serialize)]
pub struct TrustedDevice {
    pub scope: String,
    pub identity: String,
    pub input: bool,
    pub capabilities: u32,
    pub clipboard_media: bool,
    pub expires_at: i64,
}

#[derive(Debug, Serialize)]
pub struct SessionEvent {
    pub time: i64,
    pub direction: String,
    pub mode: String,
    pub outcome: String,
}

pub fn controller_key() -> Result<ControllerKey, StoreError> {
    let store = Store::open()?;
    let vault = store.lock_credentials()?;
    if let Some(secret) = vault.read_secret(CONTROLLER_ACCOUNT)? {
        return Ok(ControllerKey::from_pkcs8(&secret)?);
    }
    let secret = ControllerKey::generate()?;
    vault.write_secret(CONTROLLER_ACCOUNT, &secret)?;
    Ok(ControllerKey::from_pkcs8(&secret)?)
}

fn valid_scope(scope: &str) -> bool {
    scope == "lan"
        || scope
            .parse::<ServerOrigin>()
            .is_ok_and(|origin| origin.as_str() == scope)
}

impl Store {
    pub fn trust_controller(
        &self,
        scope: &str,
        identity: &ControllerIdentity,
        input: bool,
        capabilities: Capabilities,
    ) -> Result<(), StoreError> {
        self.trust_controller_with_media(scope, identity, input, capabilities, false)
    }

    pub fn trust_controller_with_media(
        &self,
        scope: &str,
        identity: &ControllerIdentity,
        input: bool,
        capabilities: Capabilities,
        clipboard_media: bool,
    ) -> Result<(), StoreError> {
        if !valid_scope(scope)
            || capabilities.includes(Capabilities::SHELL)
            || capabilities.includes(Capabilities::FILE_DROP)
        {
            return Err(StoreError::Invalid);
        }
        let mut bits = capabilities.bits();
        if clipboard_media && capabilities.includes(Capabilities::CLIPBOARD) {
            bits |= CLIPBOARD_MEDIA_CONSENT;
        }
        let transaction = Transaction::new_unchecked(&self.db, TransactionBehavior::Immediate)?;
        transaction.execute(
            "DELETE FROM trusted_controller WHERE expires_at<=unixepoch()",
            [],
        )?;
        let applied = transaction.execute(
            "INSERT INTO trusted_controller (scope,identity,input,capabilities,expires_at)
             SELECT ?1,?2,?3,?4,unixepoch()+86400*?5
             WHERE EXISTS(SELECT 1 FROM desktop_access_policy WHERE id=1 AND unattended=?7)
                AND (EXISTS(SELECT 1 FROM trusted_controller WHERE scope=?1 AND identity=?2)
                    OR (SELECT count(*) FROM trusted_controller) < ?6)
             ON CONFLICT(scope,identity) DO UPDATE SET input=excluded.input,
                capabilities=excluded.capabilities,expires_at=excluded.expires_at",
            params![
                scope,
                identity.encoded(),
                input,
                bits,
                APPROVAL_DAYS,
                MAX_DEVICES,
                ApprovalPolicy::TrustedDevices as u8,
            ],
        )?;
        if applied != 1 {
            return Err(StoreError::Invalid);
        }
        transaction.commit()?;
        Ok(())
    }

    pub fn controller_grant(
        &self,
        scope: &str,
        identity: &ControllerIdentity,
    ) -> Result<Option<(bool, Capabilities)>, StoreError> {
        Ok(self
            .controller_grant_with_media(scope, identity)?
            .map(|(input, permissions, _)| (input, permissions)))
    }

    pub fn controller_grant_with_media(
        &self,
        scope: &str,
        identity: &ControllerIdentity,
    ) -> Result<Option<(bool, Capabilities, bool)>, StoreError> {
        let raw: Option<(bool, u32)> = self.db.query_row(
            "SELECT input,capabilities FROM trusted_controller WHERE scope=?1 AND identity=?2
                AND expires_at>unixepoch() AND EXISTS(SELECT 1 FROM desktop_access_policy WHERE id=1 AND unattended IN (?3,?4))",
            params![scope, identity.encoded(), ApprovalPolicy::TrustedDevices as u8, ApprovalPolicy::TrustedOnly as u8],
            |row| Ok((row.get(0)?, row.get(1)?)),
        ).optional()?;
        Ok(raw.and_then(|(input, bits)| {
            let caps = Capabilities::from_bits(bits & !CLIPBOARD_MEDIA_CONSENT)?;
            let media =
                bits & CLIPBOARD_MEDIA_CONSENT != 0 && caps.includes(Capabilities::CLIPBOARD);
            // Batch delivery consent cannot be inferred from a stored device grant.
            let reusable = caps
                .without(Capabilities::SHELL)
                .without(Capabilities::FILE_DROP);
            Some((input, reusable, media))
        }))
    }

    pub fn trusted_devices(&self) -> Result<Vec<TrustedDevice>, StoreError> {
        let mut statement = self.db.prepare(
            "SELECT scope,identity,input,capabilities,expires_at FROM trusted_controller
             WHERE expires_at>unixepoch()
             ORDER BY expires_at DESC LIMIT 32",
        )?;
        let devices = statement.query_map([], |row| {
            let bits: u32 = row.get(3)?;
            Ok(TrustedDevice {
                scope: row.get(0)?,
                identity: row.get(1)?,
                input: row.get(2)?,
                capabilities: bits
                    & !(CLIPBOARD_MEDIA_CONSENT
                        | Capabilities::SHELL.bits()
                        | Capabilities::FILE_DROP.bits()),
                clipboard_media: bits & CLIPBOARD_MEDIA_CONSENT != 0
                    && bits & Capabilities::CLIPBOARD.bits() != 0,
                expires_at: row.get(4)?,
            })
        })?;
        devices
            .collect::<Result<Vec<_>, _>>()
            .map_err(StoreError::from)
    }

    pub fn revoke_controller(
        &self,
        scope: &str,
        identity: &ControllerIdentity,
    ) -> Result<(), StoreError> {
        if !valid_scope(scope) {
            return Err(StoreError::Invalid);
        }
        self.db.execute(
            "DELETE FROM trusted_controller WHERE scope=?1 AND identity=?2",
            params![scope, identity.encoded()],
        )?;
        Ok(())
    }

    pub fn record_session(
        &self,
        direction: &str,
        mode: &str,
        outcome: &str,
    ) -> Result<(), StoreError> {
        if !matches!(direction, "incoming" | "outgoing")
            || !matches!(mode, "lan" | "id")
            || !matches!(
                outcome,
                "connected"
                    | "ended"
                    | "declined"
                    | "unreachable"
                    | "credentials"
                    | "identity"
                    | "transport"
                    | "revoked"
                    | "busy"
                    | "device_offline"
                    | "directory_unavailable"
                    | "relay_unavailable"
                    | "protocol_upgrade"
                    | "device_authorization_unavailable"
            )
        {
            return Err(StoreError::Invalid);
        }
        let transaction = Transaction::new_unchecked(&self.db, TransactionBehavior::Immediate)?;
        transaction.execute(
            "INSERT INTO session_event (time,direction,mode,outcome) VALUES (unixepoch(),?1,?2,?3)",
            params![direction, mode, outcome],
        )?;
        transaction.execute(
            "DELETE FROM session_event WHERE id <= (SELECT max(id)-128 FROM session_event)",
            [],
        )?;
        transaction.commit()?;
        Ok(())
    }

    pub fn session_history(&self) -> Result<Vec<SessionEvent>, StoreError> {
        let mut statement = self.db.prepare(
            "SELECT time,direction,mode,outcome FROM session_event ORDER BY id DESC LIMIT 128",
        )?;
        let events = statement.query_map([], |row| {
            Ok(SessionEvent {
                time: row.get(0)?,
                direction: row.get(1)?,
                mode: row.get(2)?,
                outcome: row.get(3)?,
            })
        })?;
        events
            .collect::<Result<Vec<_>, _>>()
            .map_err(StoreError::from)
    }

    pub fn clear_session_history(&self) -> Result<(), StoreError> {
        self.db.execute("DELETE FROM session_event", [])?;
        Ok(())
    }
}
