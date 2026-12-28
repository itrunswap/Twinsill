use nexdesk_directory::ServerOrigin;
use nexdesk_files::{FileAccessScope, Root};
use nexdesk_session::{
    controller::{ControllerIdentity, ControllerKey},
    preferences::{Capabilities, QuickFiles},
};
use rusqlite::{OptionalExtension, Transaction, TransactionBehavior, params};
use serde::Serialize;
use std::path::Path;

use crate::{ApprovalPolicy, Store, StoreError};

const CONTROLLER_ACCOUNT: &str = "desktop-controller-ed25519-v1";
const APPROVAL_DAYS: i64 = 30;
const MAX_DEVICES: i64 = 32;
// Local consent marker only. Never serialize it as a protocol capability.
// Grants written before image support have bit 2 for text and no marker.
const CLIPBOARD_MEDIA_CONSENT: u32 = 1 << 30;
pub(super) const QUICK_CONSENT_MASK: u32 = 3 << 27;
fn saved_quick_files(bits: u32, input: bool) -> QuickFiles {
    if !input {
        return QuickFiles::Off;
    }
    match (bits & QUICK_CONSENT_MASK) >> 27 {
        1 => QuickFiles::Receive,
        3 if bits & CLIPBOARD_MEDIA_CONSENT != 0 && bits & Capabilities::CLIPBOARD.bits() != 0 => {
            QuickFiles::Both
        }
        _ => QuickFiles::Off,
    }
}
const FILE_BITS: u32 = Capabilities::FILE_READ.bits()
    | Capabilities::FILE_WRITE.bits()
    | Capabilities::FILE_DROP.bits();
const DESKTOP_BITS: u32 = Capabilities::ALL.bits() & !(Capabilities::SHELL.bits() | FILE_BITS);

#[derive(Debug, Serialize)]
pub struct TrustedDevice {
    pub scope: String,
    pub identity: String,
    pub desktop_trusted: bool,
    pub input: bool,
    pub capabilities: u32,
    pub clipboard_media: bool,
    pub quick_files: QuickFiles,
    pub expires_at: i64,
    pub file_capabilities: u32,
    pub file_expires_at: Option<i64>,
    pub file_access_scope: Option<FileAccessScope>,
    pub share_root: String,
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

// The caller passes the directory pinned before prompting. Reopening an
// arbitrary path after the prompt could bind consent to a replacement.
fn binding_identity(
    file_scope: FileAccessScope,
    share_root: &str,
    root: Option<&Root>,
) -> Option<String> {
    match (file_scope, root) {
        (FileAccessScope::ShareRoot, Some(root)) => {
            root.shared_identity(Path::new(share_root)).ok()
        }
        (FileAccessScope::FullSystem, None) if share_root.is_empty() => Some(String::new()),
        _ => None,
    }
}

impl Store {
    /// Both types of consent share a bounded device list, not a grant.
    fn enroll_controller(
        &self,
        scope: &str,
        identity: &ControllerIdentity,
    ) -> Result<Transaction<'_>, StoreError> {
        if !valid_scope(scope) {
            return Err(StoreError::Invalid);
        }
        let transaction = Transaction::new_unchecked(&self.db, TransactionBehavior::Immediate)?;
        transaction.execute(
            "DELETE FROM trusted_controller WHERE expires_at<=unixepoch()
             OR (input=0 AND (capabilities & ?1)<>0 AND (capabilities & ?2)=0)",
            params![FILE_BITS, DESKTOP_BITS],
        )?;
        transaction.execute(
            "DELETE FROM trusted_file_controller WHERE expires_at<=unixepoch()",
            [],
        )?;
        let allowed = transaction.query_row(
            "SELECT EXISTS(SELECT 1 FROM desktop_access_policy WHERE id=1 AND unattended=?1)
                AND (SELECT count(*) FROM (
                    SELECT scope,identity FROM trusted_controller
                    UNION SELECT scope,identity FROM trusted_file_controller
                ) WHERE scope<>?2 OR identity<>?3) < ?4",
            params![
                ApprovalPolicy::TrustedDevices as u8,
                scope,
                identity.encoded(),
                MAX_DEVICES
            ],
            |row| row.get::<_, bool>(0),
        )?;
        if !allowed {
            return Err(StoreError::Invalid);
        }
        Ok(transaction)
    }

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
        self.trust_session(
            scope,
            identity,
            input,
            capabilities,
            clipboard_media,
            QuickFiles::Off,
        )
    }

    pub fn trust_session(
        &self,
        scope: &str,
        identity: &ControllerIdentity,
        input: bool,
        capabilities: Capabilities,
        clipboard_media: bool,
        quick: QuickFiles,
    ) -> Result<(), StoreError> {
        self.trust_session_checked(
            scope,
            identity,
            input,
            capabilities,
            clipboard_media,
            |_| quick,
        )
    }

    /// Resolve the remembered file decision inside the same write transaction
    /// as enrollment. A settings save may have completed during the prompt,
    /// before the receiver has applied the new destination to its live state.
    pub fn trust_session_checked(
        &self,
        scope: &str,
        identity: &ControllerIdentity,
        input: bool,
        capabilities: Capabilities,
        clipboard_media: bool,
        decision: impl FnOnce(&crate::DesktopPreferences) -> QuickFiles,
    ) -> Result<(), StoreError> {
        let transaction = self.enroll_controller(scope, identity)?;
        let settings = self.read_desktop_preferences()?;
        let quick = decision(&settings);
        if !input && quick != QuickFiles::Off
            || quick == QuickFiles::Both
                && (!clipboard_media || !capabilities.includes(Capabilities::CLIPBOARD))
        {
            return Err(StoreError::Invalid);
        }
        if capabilities.includes(Capabilities::SHELL) || capabilities.any_files() {
            return Err(StoreError::Invalid);
        }
        let allowed = settings.permissions.allowed_capabilities;
        let quick = if !settings.permissions.allow_control
            || !allowed.includes(Capabilities::FILE_DROP)
            || (quick == QuickFiles::Both && !allowed.includes(Capabilities::CLIPBOARD))
        {
            QuickFiles::Off
        } else {
            quick
        };
        let mut bits = capabilities.bits() | ((quick as u32) << 27);
        if clipboard_media && capabilities.includes(Capabilities::CLIPBOARD) {
            bits |= CLIPBOARD_MEDIA_CONSENT;
        }
        transaction.execute(
            "INSERT INTO trusted_controller (scope,identity,input,capabilities,expires_at)
             VALUES (?1,?2,?3,?4,unixepoch()+86400*?5)
             ON CONFLICT(scope,identity) DO UPDATE SET input=excluded.input,
                capabilities=excluded.capabilities,expires_at=excluded.expires_at",
            params![scope, identity.encoded(), input, bits, APPROVAL_DAYS],
        )?;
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
        Ok(self
            .session_grant(scope, identity)?
            .map(|(input, caps, media, _)| (input, caps, media)))
    }

    pub fn session_grant(
        &self,
        scope: &str,
        identity: &ControllerIdentity,
    ) -> Result<Option<(bool, Capabilities, bool, QuickFiles)>, StoreError> {
        let raw: Option<(bool, u32)> = self.db.query_row(
            "SELECT input,capabilities FROM trusted_controller WHERE scope=?1 AND identity=?2
                AND expires_at>unixepoch() AND EXISTS(SELECT 1 FROM desktop_access_policy WHERE id=1 AND unattended IN (?3,?4))",
            params![scope, identity.encoded(), ApprovalPolicy::TrustedDevices as u8, ApprovalPolicy::TrustedOnly as u8],
            |row| Ok((row.get(0)?, row.get(1)?)),
        ).optional()?;
        Ok(raw.and_then(|(input, bits)| {
            let caps =
                Capabilities::from_bits(bits & !(CLIPBOARD_MEDIA_CONSENT | QUICK_CONSENT_MASK))?;
            let media =
                bits & CLIPBOARD_MEDIA_CONSENT != 0 && caps.includes(Capabilities::CLIPBOARD);
            // Old desktop grants lack a directory binding. Their file bits
            // cannot grant manager access or turn file-only trust into viewing.
            let reusable = Capabilities::from_bits(bits & DESKTOP_BITS)?;
            if !input && caps.any_files() && reusable == Capabilities::default() {
                return None;
            }
            Some((input, reusable, media, saved_quick_files(bits, input)))
        }))
    }

    // Called inside the same SQLite snapshot as enrollment or lookup.
    fn permits_file_grant(
        &self,
        file_scope: FileAccessScope,
        share_root: &str,
        capabilities: Capabilities,
    ) -> Result<bool, StoreError> {
        let settings = self.read_desktop_preferences()?;
        Ok(matches!(
            settings.approval_policy,
            ApprovalPolicy::TrustedDevices | ApprovalPolicy::TrustedOnly
        ) && settings.file_access_scope == file_scope
            && match file_scope {
                FileAccessScope::ShareRoot => {
                    !share_root.is_empty() && settings.share_root == share_root
                }
                FileAccessScope::FullSystem => share_root.is_empty(),
                FileAccessScope::AskEachTime => false,
            }
            && capabilities.includes(Capabilities::FILE_READ)
            && Capabilities::FILE_READ
                .with(Capabilities::FILE_WRITE)
                .includes(capabilities)
            && settings
                .permissions
                .allowed_capabilities
                .includes(capabilities))
    }

    /// Record an explicit file-only grant. Expiry uses Unix seconds.
    pub fn trust_file_controller(
        &self,
        scope: &str,
        identity: &ControllerIdentity,
        file_scope: FileAccessScope,
        share_root: &str,
        root: Option<&Root>,
        capabilities: Capabilities,
    ) -> Result<i64, StoreError> {
        let root_identity =
            binding_identity(file_scope, share_root, root).ok_or(StoreError::Invalid)?;
        let transaction = self.enroll_controller(scope, identity)?;
        if !self.permits_file_grant(file_scope, share_root, capabilities)? {
            return Err(StoreError::Invalid);
        }
        let expires_at = transaction.query_row(
            "INSERT INTO trusted_file_controller
                (scope,identity,full_system,share_root,root_identity,capabilities,expires_at)
             VALUES (?1,?2,?3,?4,?5,?6,unixepoch()+86400*?7)
             ON CONFLICT(scope,identity) DO UPDATE SET
                full_system=excluded.full_system,share_root=excluded.share_root,
                root_identity=excluded.root_identity,capabilities=excluded.capabilities,
                expires_at=excluded.expires_at RETURNING expires_at",
            params![
                scope,
                identity.encoded(),
                file_scope == FileAccessScope::FullSystem,
                share_root,
                root_identity,
                capabilities.bits(),
                APPROVAL_DAYS
            ],
            |row| row.get(0),
        )?;
        transaction.commit()?;
        Ok(expires_at)
    }

    pub fn file_controller_grant(
        &self,
        scope: &str,
        identity: &ControllerIdentity,
        file_scope: FileAccessScope,
        share_root: &str,
        root: Option<&Root>,
    ) -> Result<Option<(Capabilities, i64)>, StoreError> {
        if !valid_scope(scope) || file_scope == FileAccessScope::AskEachTime {
            return Ok(None);
        }
        let transaction = Transaction::new_unchecked(&self.db, TransactionBehavior::Deferred)?;
        let raw = transaction
            .query_row(
                "SELECT capabilities,expires_at,root_identity FROM trusted_file_controller
             WHERE scope=?1 AND identity=?2 AND full_system=?3 AND share_root=?4
                AND expires_at>unixepoch()",
                params![
                    scope,
                    identity.encoded(),
                    file_scope == FileAccessScope::FullSystem,
                    share_root
                ],
                |row| Ok((row.get::<_, u32>(0)?, row.get(1)?, row.get::<_, String>(2)?)),
            )
            .optional()?;
        let Some((bits, expires_at, root_identity)) = raw else {
            return Ok(None);
        };
        let Some(caps) = Capabilities::from_bits(bits) else {
            return Ok(None);
        };
        if !self.permits_file_grant(file_scope, share_root, caps)? {
            return Ok(None);
        }
        transaction.commit()?;
        Ok(
            (binding_identity(file_scope, share_root, root).as_ref() == Some(&root_identity))
                .then_some((caps, expires_at)),
        )
    }

    pub fn trusted_devices(&self) -> Result<Vec<TrustedDevice>, StoreError> {
        let mut statement = self.db.prepare(
            "WITH desktop AS (
                    SELECT * FROM trusted_controller WHERE expires_at>unixepoch()
                        AND (input<>0 OR (capabilities & ?2)=0 OR (capabilities & ?3)<>0)
                  ),
                  files AS (SELECT * FROM trusted_file_controller WHERE expires_at>unixepoch()),
                  devices AS (SELECT scope,identity FROM desktop UNION SELECT scope,identity FROM files)
             SELECT devices.scope,devices.identity,d.input,d.capabilities,d.expires_at,
                    f.capabilities,f.expires_at,f.full_system,f.share_root
             FROM devices LEFT JOIN desktop d USING(scope,identity)
                          LEFT JOIN files f USING(scope,identity)
             ORDER BY max(coalesce(d.expires_at,0),coalesce(f.expires_at,0)) DESC,
                      devices.scope,devices.identity LIMIT ?1",
        )?;
        let devices =
            statement.query_map(params![MAX_DEVICES, FILE_BITS, DESKTOP_BITS], |row| {
                let bits = row.get::<_, Option<u32>>(3)?.unwrap_or_default();
                let desktop_expires_at: Option<i64> = row.get(4)?;
                let file_expires_at: Option<i64> = row.get(6)?;
                Ok(TrustedDevice {
                    scope: row.get(0)?,
                    identity: row.get(1)?,
                    desktop_trusted: desktop_expires_at.is_some(),
                    input: row.get::<_, Option<bool>>(2)?.unwrap_or_default(),
                    capabilities: bits & DESKTOP_BITS,
                    quick_files: saved_quick_files(
                        bits,
                        row.get::<_, Option<bool>>(2)?.unwrap_or_default(),
                    ),
                    clipboard_media: bits & CLIPBOARD_MEDIA_CONSENT != 0
                        && bits & Capabilities::CLIPBOARD.bits() != 0,
                    expires_at: desktop_expires_at.or(file_expires_at).unwrap_or_default(),
                    file_capabilities: row.get::<_, Option<u32>>(5)?.unwrap_or_default(),
                    file_expires_at,
                    file_access_scope: row.get::<_, Option<bool>>(7)?.map(|full| {
                        if full {
                            FileAccessScope::FullSystem
                        } else {
                            FileAccessScope::ShareRoot
                        }
                    }),
                    share_root: row.get::<_, Option<String>>(8)?.unwrap_or_default(),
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
        let transaction = Transaction::new_unchecked(&self.db, TransactionBehavior::Immediate)?;
        transaction.execute(
            "DELETE FROM trusted_controller WHERE scope=?1 AND identity=?2",
            params![scope, identity.encoded()],
        )?;
        self.revoke_file_controller(scope, identity)?;
        transaction.commit()?;
        Ok(())
    }

    pub fn revoke_file_controller(
        &self,
        scope: &str,
        identity: &ControllerIdentity,
    ) -> Result<(), StoreError> {
        if !valid_scope(scope) {
            return Err(StoreError::Invalid);
        }
        self.db.execute(
            "DELETE FROM trusted_file_controller WHERE scope=?1 AND identity=?2",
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
                    | "approval_unknown"
                    | "approval_timeout"
                    | "unreachable"
                    | "credentials"
                    | "identity"
                    | "transport"
                    | "revoked"
                    | "busy"
                    | "device_offline"
                    | "directory_unavailable"
                    | "directory_limited"
                    | "directory_not_ready"
                    | "forward_unavailable"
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

#[cfg(test)]
mod tests {
    use super::*;
    use crate::DesktopPreferences;
    use FileAccessScope::{AskEachTime, FullSystem, ShareRoot};

    const READ: Capabilities = Capabilities::FILE_READ;
    const ID_SCOPE: &str = "https://directory.example.test";

    fn trusted_preferences() -> DesktopPreferences {
        DesktopPreferences {
            approval_policy: ApprovalPolicy::TrustedDevices,
            file_access_scope: FullSystem,
            ..DesktopPreferences::default()
        }
    }

    #[test]
    fn quick_grant_requires_explicit_consent_and_expires_on_scope_change() -> Result<(), StoreError>
    {
        let store = Store::open_in_memory()?;
        let mut prefs = trusted_preferences();
        store.save_desktop_preferences(prefs.clone())?;
        let id = ControllerIdentity::parse(&"A".repeat(43))?;
        let caps = Capabilities::CLIPBOARD;
        let quick = || store.session_grant("lan", &id).unwrap().unwrap().3;
        store.trust_controller_with_media("lan", &id, true, caps, true)?;
        assert_eq!(quick(), QuickFiles::Off);
        assert!(
            store
                .trust_session("lan", &id, false, caps, true, QuickFiles::Receive)
                .is_err()
        );
        assert!(
            store
                .trust_session("lan", &id, true, caps, false, QuickFiles::Both)
                .is_err()
        );
        store.trust_session("lan", &id, true, caps, true, QuickFiles::Both)?;
        store.save_desktop_preferences(prefs.clone())?;
        assert_eq!(quick(), QuickFiles::Both);
        assert!(
            store
                .file_controller_grant("lan", &id, FullSystem, "", None)?
                .is_none()
        );
        prefs.file_access_scope = AskEachTime;
        store.save_desktop_preferences(prefs)?;
        assert_eq!(quick(), QuickFiles::Off);
        Ok(())
    }

    #[test]
    fn desktop_and_file_consent_are_independent_and_expire_separately() -> Result<(), StoreError> {
        let store = Store::open_in_memory()?;
        let mut prefs = trusted_preferences();
        store.save_desktop_preferences(prefs.clone())?;
        let id = ControllerIdentity::parse(&"A".repeat(43))?;
        let other = ControllerIdentity::parse(&"E".repeat(43))?;
        let grant = || store.file_controller_grant("lan", &id, FullSystem, "", None);
        let enroll = |caps| store.trust_file_controller("lan", &id, FullSystem, "", None, caps);

        assert!(store.trust_controller("lan", &id, false, READ).is_err());
        for invalid in [
            Capabilities::default(),
            Capabilities::FILE_WRITE,
            Capabilities::FILE_DROP,
            READ.with(Capabilities::SHELL),
            READ.with(Capabilities::CLIPBOARD),
        ] {
            assert!(enroll(invalid).is_err());
        }
        let end = enroll(READ)?;
        assert_eq!(grant()?, Some((READ, end)));
        assert!(store.controller_grant("lan", &id)?.is_none());
        assert!(
            store
                .file_controller_grant(ID_SCOPE, &id, FullSystem, "", None)?
                .is_none()
        );
        assert!(
            store
                .file_controller_grant("lan", &other, FullSystem, "", None)?
                .is_none()
        );
        assert!(
            store
                .file_controller_grant("lan", &id, AskEachTime, "", None)?
                .is_none()
        );
        let devices = store.trusted_devices()?;
        assert_eq!(devices.len(), 1);
        assert!(!devices[0].desktop_trusted);
        assert_eq!(devices[0].file_capabilities, READ.bits());
        assert_eq!(devices[0].file_expires_at, Some(end));
        assert_eq!(devices[0].file_access_scope, Some(FullSystem));

        store.trust_controller("lan", &id, true, Capabilities::AUDIO)?;
        assert_eq!(store.trusted_devices()?.len(), 1);
        assert_eq!(grant()?, Some((READ, end)));
        store.revoke_file_controller("lan", &id)?;
        assert!(grant()?.is_none());
        assert_eq!(
            store.controller_grant("lan", &id)?,
            Some((true, Capabilities::AUDIO))
        );

        let end = enroll(READ)?;
        prefs.approval_policy = ApprovalPolicy::TrustedOnly;
        store.save_desktop_preferences(prefs)?;
        assert_eq!(grant()?, Some((READ, end)));
        assert!(enroll(READ.with(Capabilities::FILE_WRITE)).is_err());
        store.db.execute(
            "UPDATE trusted_file_controller SET expires_at=unixepoch()",
            [],
        )?;
        assert!(grant()?.is_none());
        let devices = store.trusted_devices()?;
        assert_eq!(devices.len(), 1);
        assert!(devices[0].desktop_trusted);
        assert!(devices[0].file_expires_at.is_none());
        Ok(())
    }

    #[test]
    fn old_unscoped_grants_cannot_authorize_a_manager_or_create_desktop_access()
    -> Result<(), StoreError> {
        let store = Store::open_in_memory()?;
        store.save_desktop_preferences(trusted_preferences())?;
        let id = ControllerIdentity::parse(&"A".repeat(43))?;
        store.db.execute(
            "INSERT INTO trusted_controller VALUES ('lan',?1,0,?2,unixepoch()+1000)",
            params![id.encoded(), READ.bits()],
        )?;
        assert!(store.controller_grant("lan", &id)?.is_none());
        assert!(store.trusted_devices()?.is_empty());
        assert!(
            store
                .file_controller_grant("lan", &id, FullSystem, "", None)?
                .is_none()
        );
        store.trust_file_controller("lan", &id, FullSystem, "", None, READ)?;
        store.revoke_controller("lan", &id)?;
        assert!(store.trusted_devices()?.is_empty());
        Ok(())
    }

    #[test]
    fn grants_bind_to_the_selected_directory_and_survive_only_for_that_directory()
    -> Result<(), Box<dyn std::error::Error>> {
        let base = tempfile::tempdir()?;
        let db = base.path().join("profile");
        let selected = base.path().join("selected");
        std::fs::create_dir(&selected)?;
        let path = selected.to_str().unwrap();
        let id = ControllerIdentity::parse(&"A".repeat(43))?;
        let prefs = DesktopPreferences {
            file_access_scope: ShareRoot,
            share_root: path.to_owned(),
            ..trusted_preferences()
        };
        let end = {
            let store = Store::open_in(&db)?;
            store.save_desktop_preferences(prefs.clone())?;
            let wrong = Root::open(base.path())?;
            assert!(
                store
                    .trust_file_controller(ID_SCOPE, &id, ShareRoot, path, Some(&wrong), READ)
                    .is_err()
            );
            assert!(
                store
                    .trust_file_controller(ID_SCOPE, &id, FullSystem, "", None, READ)
                    .is_err()
            );
            let root = Root::open(&selected)?;
            store.trust_file_controller(ID_SCOPE, &id, ShareRoot, path, Some(&root), READ)?
        };
        let store = Store::open_in(&db)?;
        let grant =
            |root: &Root| store.file_controller_grant(ID_SCOPE, &id, ShareRoot, path, Some(root));
        assert_eq!(grant(&Root::open(&selected)?)?, Some((READ, end)));
        assert!(
            store
                .file_controller_grant(ID_SCOPE, &id, FullSystem, "", None)?
                .is_none()
        );
        assert!(
            store
                .file_controller_grant(ID_SCOPE, &id, ShareRoot, path, None)?
                .is_none()
        );
        std::fs::rename(&selected, base.path().join("old"))?;
        std::fs::create_dir(&selected)?;
        let replacement = Root::open(&selected)?;
        assert!(grant(&replacement)?.is_none());
        store.trust_file_controller(ID_SCOPE, &id, ShareRoot, path, Some(&replacement), READ)?;
        store.save_desktop_preferences(DesktopPreferences {
            share_root: base.path().to_string_lossy().into_owned(),
            ..prefs.clone()
        })?;
        store.save_desktop_preferences(prefs)?;
        assert!(grant(&replacement)?.is_none());
        Ok(())
    }

    #[test]
    fn revocation_and_reconfiguration_do_not_resurrect_grants() -> Result<(), StoreError> {
        let store = Store::open_in_memory()?;
        let id = ControllerIdentity::parse(&"A".repeat(43))?;
        let initial = trusted_preferences();
        let grant = || store.file_controller_grant("lan", &id, FullSystem, "", None);
        let files = READ.with(Capabilities::FILE_WRITE);
        let enroll = || store.trust_file_controller("lan", &id, FullSystem, "", None, files);
        store.save_desktop_preferences(initial.clone())?;
        store.trust_controller("lan", &id, true, Capabilities::AUDIO)?;
        for (scope, policy, allowed) in [
            (AskEachTime, ApprovalPolicy::TrustedDevices, files),
            (ShareRoot, ApprovalPolicy::TrustedDevices, files),
            (FullSystem, ApprovalPolicy::TrustedDevices, READ),
            (
                FullSystem,
                ApprovalPolicy::TrustedDevices,
                Capabilities::default(),
            ),
            (FullSystem, ApprovalPolicy::Manual, files),
            (FullSystem, ApprovalPolicy::Password, files),
        ] {
            let end = enroll()?;
            store.save_desktop_preferences(initial.clone())?;
            assert_eq!(grant()?, Some((files, end)));
            let mut changed = initial.clone();
            changed.file_access_scope = scope;
            changed.approval_policy = policy;
            changed.permissions.allowed_capabilities = allowed;
            store.save_desktop_preferences(changed)?;
            assert!(grant()?.is_none());
            assert!(enroll().is_err());
            assert!(
                store
                    .trust_file_controller("lan", &id, scope, "", None, files)
                    .is_err()
            );
            store.save_desktop_preferences(initial.clone())?;
            assert!(grant()?.is_none());
            assert!(store.controller_grant("lan", &id)?.is_some());
        }
        enroll()?;
        store.revoke_controller("lan", &id)?;
        assert!(grant()?.is_none());
        assert!(store.controller_grant("lan", &id)?.is_none());
        assert!(store.trusted_devices()?.is_empty());
        Ok(())
    }
}
