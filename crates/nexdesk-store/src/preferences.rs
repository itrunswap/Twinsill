use std::{net::SocketAddr, path::Path};

use nexdesk_core::{DEFAULT_LAN_PORT, LanEndpoint, TransportPreference, local_listener_ip};
use nexdesk_directory::ServerOrigin;
use nexdesk_session::preferences::{Capabilities, Codec, EncodingPreference, ResolutionLimit};
use rusqlite::{OptionalExtension, Transaction, TransactionBehavior, params};
use serde::{Deserialize, Serialize};

use crate::{FileAccessScope, HostPreferences, Store, StoreError};

#[derive(Clone, Copy, Debug, Default, Deserialize, Eq, PartialEq, Serialize)]
#[serde(rename_all = "snake_case")]
#[repr(u8)]
pub enum ApprovalPolicy {
    // Values 0 and 1 preserve the previous desktop_access_policy toggle.
    #[default]
    Manual = 0,
    TrustedDevices = 1,
    Password = 2,
    TrustedOnly = 3,
    // Kept distinct from v1 Password, which never granted files.
    PasswordAccess = 4,
}

fn read_approval_policy<'de, D: serde::Deserializer<'de>>(
    deserializer: D,
) -> Result<ApprovalPolicy, D::Error> {
    #[derive(Deserialize)]
    #[serde(untagged)]
    enum SavedPolicy {
        Policy(ApprovalPolicy),
        Unattended(bool),
    }
    Ok(match SavedPolicy::deserialize(deserializer)? {
        SavedPolicy::Policy(policy) => policy,
        SavedPolicy::Unattended(true) => ApprovalPolicy::TrustedDevices,
        SavedPolicy::Unattended(false) => ApprovalPolicy::Manual,
    })
}

#[derive(Clone, Copy, Debug, Deserialize, Eq, PartialEq, Serialize)]
#[serde(default, deny_unknown_fields)]
pub struct DesktopPermissions {
    pub request_control: bool,
    pub request_capabilities: Capabilities,
    pub device_authorization: bool,
    pub allow_control: bool,
    pub allow_file_changes: bool,
    pub allowed_capabilities: Capabilities,
}

impl Default for DesktopPermissions {
    fn default() -> Self {
        Self {
            request_control: true,
            request_capabilities: Capabilities::AUDIO
                .with(Capabilities::CLIPBOARD)
                .with(Capabilities::DISPLAY)
                .with(Capabilities::TEXT),
            device_authorization: true,
            allow_control: true,
            allow_file_changes: true,
            allowed_capabilities: Capabilities::ALL.without(Capabilities::SHELL),
        }
    }
}

#[derive(Clone, Debug, Deserialize, Eq, PartialEq, Serialize)]
#[serde(default, deny_unknown_fields)]
pub struct DesktopPreferences {
    pub use_self_hosted: bool,
    pub directory: String,
    pub lan_allowed: bool,
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub lan_discovery_disabled: bool,
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub id_receive_disabled: bool,
    pub force_relay: bool,
    pub transport_engine: TransportPreference,
    pub address: String,
    pub port: u16,
    pub source: String,
    pub share_root: String,
    // Missing legacy fields keep ShareRoot and manual approval. Only a fresh
    // installation or an explicit local change opts in to password access.
    #[serde(default, skip_serializing_if = "FileAccessScope::is_share_root")]
    pub file_access_scope: FileAccessScope,
    pub allow_shell: bool,
    /// Local opt-in only. Active controls never survive a session.
    pub privacy_allowed: u32,
    pub allow_virtual_display: bool,
    #[serde(
        default,
        alias = "unattended",
        deserialize_with = "read_approval_policy"
    )]
    pub approval_policy: ApprovalPolicy,
    pub download_root: String,
    pub quality: String,
    pub fps: u16,
    pub video: DesktopVideoPreferences,
    pub permissions: DesktopPermissions,
}

#[derive(Clone, Copy, Debug, Default, Deserialize, Eq, PartialEq, Serialize)]
#[serde(default, deny_unknown_fields)]
pub struct DesktopVideoPreferences {
    pub resolution: Option<ResolutionLimit>,
    pub max_mbps: Option<u16>,
    pub encoding: EncodingPreference,
}

impl Default for DesktopPreferences {
    fn default() -> Self {
        Self {
            use_self_hosted: false,
            directory: String::new(),
            lan_allowed: true,
            lan_discovery_disabled: false,
            id_receive_disabled: false,
            force_relay: false,
            transport_engine: TransportPreference::default(),
            address: String::new(),
            port: DEFAULT_LAN_PORT,
            source: String::new(),
            share_root: String::new(),
            file_access_scope: FileAccessScope::FullSystem,
            allow_shell: false,
            privacy_allowed: 0,
            allow_virtual_display: true,
            approval_policy: ApprovalPolicy::PasswordAccess,
            download_root: String::new(),
            quality: "auto".into(),
            fps: 30,
            video: DesktopVideoPreferences::default(),
            permissions: DesktopPermissions::default(),
        }
    }
}

impl DesktopPreferences {
    pub fn validated(mut self) -> Result<Self, StoreError> {
        if self.file_access_scope == FileAccessScope::AskEachTime {
            // A downgraded receiver sees full_system=0 and an empty root.
            self.share_root.clear();
        }
        if !self
            .permissions
            .allowed_capabilities
            .includes(Capabilities::FILE_WRITE)
        {
            self.permissions.allow_file_changes = false;
        }
        if self.approval_policy == ApprovalPolicy::TrustedOnly {
            self.allow_shell = false;
        }
        self.privacy_allowed &= 7;
        if !self.directory.trim().is_empty() {
            self.directory = self
                .directory
                .parse::<ServerOrigin>()
                .map_err(|_| StoreError::Invalid)?
                .to_string();
        } else if self.use_self_hosted {
            return Err(StoreError::Invalid);
        } else {
            self.directory.clear();
        }
        if self.port == 0
            || (!self.address.is_empty() && self.lan_endpoint(&self.address).is_err())
            || !(self.source.is_empty()
                || self.source == "picker"
                || self
                    .source
                    .strip_prefix("screen:")
                    .is_some_and(|id| id.len() <= 20 && id.parse::<u64>().is_ok()))
            || !valid_path(&self.share_root)
            || !valid_path(&self.download_root)
            || !matches!(self.quality.as_str(), "auto" | "clear" | "smooth")
            || !(self.fps == 0 || (10..=240).contains(&self.fps))
            || self
                .video
                .max_mbps
                .is_some_and(|rate| !(1..=80).contains(&rate))
            || self
                .permissions
                .request_capabilities
                .includes(Capabilities::FILE_DROP)
            || !Capabilities::ALL.without(Capabilities::SHELL).includes(
                self.permissions
                    .request_capabilities
                    .with(self.permissions.allowed_capabilities),
            )
        {
            return Err(StoreError::Invalid);
        }
        if !self.address.is_empty() {
            self.address = self.lan_endpoint(&self.address)?.ip().to_string();
        }
        Ok(self)
    }

    pub fn active_origin(&self, default: &str) -> Result<Option<ServerOrigin>, StoreError> {
        let value = if self.use_self_hosted {
            &self.directory
        } else {
            default
        };
        if value.is_empty() {
            return Ok(None);
        }
        Ok(Some(value.parse().map_err(|_| StoreError::Invalid)?))
    }

    pub fn lan_endpoint(&self, address: &str) -> Result<SocketAddr, StoreError> {
        let endpoint = LanEndpoint::parse(address, &self.port.to_string())
            .map_err(|_| StoreError::Invalid)?
            .socket_addr();
        if !local_listener_ip(endpoint.ip()) {
            return Err(StoreError::Invalid);
        }
        Ok(endpoint)
    }
}

fn valid_path(path: &str) -> bool {
    path.is_empty() || (path.len() <= 2048 && !path.contains('\0') && Path::new(path).is_absolute())
}

pub(super) fn initialize_file_access(
    db: &rusqlite::Connection,
    fresh: bool,
) -> Result<(), StoreError> {
    if fresh {
        db.execute("INSERT OR IGNORE INTO desktop_first_run VALUES(1)", [])?;
        db.execute("INSERT OR IGNORE INTO desktop_access_review VALUES(1)", [])?;
        db.execute(
            "INSERT OR IGNORE INTO desktop_file_access (id,full_system,ask_version) VALUES (1,1,0)",
            [],
        )?;
        db.execute(
            "INSERT OR IGNORE INTO desktop_access_policy (id,unattended) VALUES (1,?1)",
            [ApprovalPolicy::PasswordAccess as u8],
        )?;
    }
    // File grants from before desktop_file_changes allowed uploads only.
    // Preserve that limit until the owner changes it and invalidates the grants.
    if db.query_row(
        "SELECT NOT EXISTS(SELECT 1 FROM desktop_file_changes)
            AND EXISTS(SELECT 1 FROM trusted_file_controller WHERE (capabilities & ?1)<>0)",
        [Capabilities::FILE_WRITE.bits()],
        |row| row.get::<_, bool>(0),
    )? {
        db.execute("INSERT OR IGNORE INTO desktop_file_changes VALUES(1,0)", [])?;
    }
    if !db.query_row(
        "SELECT EXISTS(SELECT 1 FROM desktop_file_access)",
        [],
        |row| row.get::<_, bool>(0),
    )? {
        db.execute(
            "INSERT OR IGNORE INTO desktop_file_access (id,full_system,ask_version)
             SELECT 1,0,NOT EXISTS(SELECT 1 FROM desktop_preferences)
                        AND NOT EXISTS(SELECT 1 FROM lan_listener)",
            [],
        )?;
    }
    Ok(())
}

impl Store {
    /// Reading or editing permissions must never dismiss the first-use review.
    pub fn access_review_pending(&self) -> Result<bool, StoreError> {
        Ok(self.db.query_row(
            "SELECT EXISTS(SELECT 1 FROM desktop_access_review WHERE id=1)",
            [],
            |row| row.get(0),
        )?)
    }

    pub fn acknowledge_access_review(&self) -> Result<(), StoreError> {
        self.db
            .execute("DELETE FROM desktop_access_review WHERE id=1", [])?;
        Ok(())
    }

    /// Claim the system prompt once per fresh installation, across receivers.
    pub fn claim_mac_permission_setup(&self) -> Result<bool, StoreError> {
        Ok(self
            .db
            .execute("DELETE FROM desktop_first_run WHERE id=1", [])?
            == 1)
    }

    pub fn desktop_preferences(&self) -> Result<DesktopPreferences, StoreError> {
        // All helpers use this connection. Their reads therefore share the
        // snapshot established by the first SELECT in the transaction.
        let snapshot = Transaction::new_unchecked(&self.db, TransactionBehavior::Deferred)?;
        let settings = self.read_desktop_preferences()?;
        snapshot.commit()?;
        Ok(settings)
    }

    pub(super) fn read_desktop_preferences(&self) -> Result<DesktopPreferences, StoreError> {
        let transport_engine = self.transport_engine()?;
        let (full_system, ask_version) = self
            .db
            .query_row(
                "SELECT full_system,ask_version FROM desktop_file_access WHERE id=1",
                [],
                |row| Ok((row.get::<_, u8>(0)?, row.get::<_, u8>(1)?)),
            )
            .optional()?
            .unwrap_or_default();
        let settings = self
            .db
            .query_row(
                "SELECT use_self_hosted,directory,lan_allowed,address,port,source,
                        share_root,allow_shell,download_root,quality,
                        COALESCE((SELECT fps FROM video_fps_overrides WHERE scope='desktop'),fps)
                 FROM desktop_preferences WHERE id=1",
                [],
                |row| {
                    Ok(DesktopPreferences {
                        use_self_hosted: row.get(0)?,
                        directory: row.get(1)?,
                        lan_allowed: row.get(2)?,
                        lan_discovery_disabled: false,
                        address: row.get(3)?,
                        port: row.get(4)?,
                        source: row.get(5)?,
                        share_root: row.get(6)?,
                        file_access_scope: FileAccessScope::ShareRoot,
                        allow_shell: row.get(7)?,
                        privacy_allowed: 0,
                        allow_virtual_display: true,
                        download_root: row.get(8)?,
                        quality: row.get(9)?,
                        fps: row.get(10)?,
                        approval_policy: ApprovalPolicy::Manual,
                        force_relay: false,
                        transport_engine,
                        id_receive_disabled: false,
                        video: DesktopVideoPreferences::default(),
                        permissions: DesktopPermissions::default(),
                    })
                },
            )
            .optional()?;
        if let Some(mut settings) = settings {
            settings.file_access_scope = match (full_system, ask_version) {
                (1, 0) => FileAccessScope::FullSystem,
                (0, 1) if settings.share_root.is_empty() => FileAccessScope::AskEachTime,
                _ => FileAccessScope::ShareRoot,
            };
            settings.allow_virtual_display = self
                .db
                .query_row(
                    "SELECT allowed FROM desktop_virtual_display WHERE id=1",
                    [],
                    |row| row.get(0),
                )
                .optional()?
                .unwrap_or(true);
            settings.privacy_allowed = self
                .db
                .query_row(
                    "SELECT allowed FROM desktop_privacy WHERE id=1",
                    [],
                    |row| row.get(0),
                )
                .optional()?
                .unwrap_or_default();
            settings.approval_policy = self.approval_policy()?;
            settings.permissions = self.desktop_permissions()?;
            // The legacy table is constrained to 0..63. Keep it backward-readable.
            // Never silently add unattended delivery to an upgraded installation.
            let previous = settings.permissions.allowed_capabilities;
            let allow_drop = self
                .db
                .query_row("SELECT enabled FROM desktop_inbox WHERE id=1", [], |row| {
                    row.get::<_, bool>(0)
                })
                .optional()?
                .unwrap_or_else(|| {
                    previous.includes(Capabilities::FILE_WRITE)
                        && matches!(
                            settings.approval_policy,
                            ApprovalPolicy::Manual | ApprovalPolicy::TrustedDevices
                        )
                });
            settings.permissions.allowed_capabilities = if allow_drop {
                previous.with(Capabilities::FILE_DROP)
            } else {
                previous.without(Capabilities::FILE_DROP)
            };
            settings.video = self.desktop_video_preferences()?;
            settings.lan_discovery_disabled = !self
                .db
                .query_row(
                    "SELECT enabled FROM desktop_lan_discovery WHERE id=1",
                    [],
                    |row| row.get::<_, bool>(0),
                )
                .optional()?
                .unwrap_or(true);
            settings.id_receive_disabled = !self
                .db
                .query_row(
                    "SELECT enabled FROM desktop_id_receiver WHERE id=1",
                    [],
                    |row| row.get::<_, bool>(0),
                )
                .optional()?
                .unwrap_or(true);
            settings.force_relay = self
                .db
                .query_row(
                    "SELECT force_relay FROM desktop_transport WHERE id=1",
                    [],
                    |row| row.get(0),
                )
                .optional()?
                .unwrap_or_default();
            return settings.validated();
        }

        let Some(HostPreferences {
            address,
            port,
            source,
            share_root,
            directory,
        }) = self.host_preferences()?
        else {
            return Ok(DesktopPreferences {
                transport_engine,
                approval_policy: self.approval_policy()?,
                file_access_scope: match (full_system, ask_version) {
                    (1, 0) => FileAccessScope::FullSystem,
                    (0, 1) => FileAccessScope::AskEachTime,
                    _ => FileAccessScope::ShareRoot,
                },
                ..DesktopPreferences::default()
            });
        };
        DesktopPreferences {
            use_self_hosted: !directory.is_empty(),
            directory,
            address,
            port,
            source,
            share_root,
            approval_policy: ApprovalPolicy::Manual,
            file_access_scope: FileAccessScope::ShareRoot,
            transport_engine,
            ..DesktopPreferences::default()
        }
        .validated()
    }

    fn approval_policy(&self) -> Result<ApprovalPolicy, StoreError> {
        let value: u8 = self
            .db
            .query_row(
                "SELECT unattended FROM desktop_access_policy WHERE id=1",
                [],
                |row| row.get(0),
            )
            .optional()?
            .unwrap_or_default();
        match value {
            0 => Ok(ApprovalPolicy::Manual),
            1 => Ok(ApprovalPolicy::TrustedDevices),
            2 => Ok(ApprovalPolicy::Password),
            3 => Ok(ApprovalPolicy::TrustedOnly),
            4 => Ok(ApprovalPolicy::PasswordAccess),
            _ => Err(StoreError::Invalid),
        }
    }

    fn desktop_permissions(&self) -> Result<DesktopPermissions, StoreError> {
        let saved = self
            .db
            .query_row(
                "SELECT request_control,request_capabilities,device_authorization,
                    allow_control,allowed_capabilities FROM desktop_permissions WHERE id=1",
                [],
                |row| {
                    Ok((
                        row.get(0)?,
                        row.get(1)?,
                        row.get(2)?,
                        row.get(3)?,
                        row.get(4)?,
                    ))
                },
            )
            .optional()?;
        let Some((request_control, request, device_authorization, allow_control, allowed)) = saved
        else {
            return Ok(DesktopPermissions::default());
        };
        Ok(DesktopPermissions {
            request_control,
            request_capabilities: Capabilities::from_bits(request).ok_or(StoreError::Invalid)?,
            device_authorization,
            allow_file_changes: self
                .db
                .query_row(
                    "SELECT enabled FROM desktop_file_changes WHERE id=1",
                    [],
                    |row| row.get(0),
                )
                .optional()?
                .unwrap_or_else(|| DesktopPermissions::default().allow_file_changes),
            allow_control,
            allowed_capabilities: Capabilities::from_bits(allowed).ok_or(StoreError::Invalid)?,
        })
    }

    pub fn save_desktop_preferences(
        &self,
        settings: DesktopPreferences,
    ) -> Result<DesktopPreferences, StoreError> {
        let mut settings = settings.validated()?;
        let transaction = Transaction::new_unchecked(&self.db, TransactionBehavior::Immediate)?;
        transaction.execute(
            "INSERT INTO desktop_privacy VALUES(1,?1) ON CONFLICT(id) DO UPDATE SET allowed=excluded.allowed",
            [settings.privacy_allowed],
        )?;
        transaction.execute(
            "INSERT INTO desktop_virtual_display VALUES(1,?1) ON CONFLICT(id) DO UPDATE SET allowed=excluded.allowed",
            [settings.allow_virtual_display],
        )?;
        let changes = settings.permissions.allow_file_changes;
        // A trust record created for new uploads cannot silently turn into
        // permission to delete existing files when the ceiling is raised.
        if changes != self.desktop_permissions()?.allow_file_changes {
            transaction.execute("DELETE FROM trusted_file_controller", [])?;
        }
        transaction.execute(
            "INSERT INTO desktop_file_changes VALUES(1,?1)
            ON CONFLICT(id) DO UPDATE SET enabled=excluded.enabled",
            [changes],
        )?;
        let inbox_changed: bool = transaction.query_row(
            "SELECT EXISTS(SELECT 1 FROM desktop_preferences p JOIN desktop_file_access f ON f.id=p.id
             WHERE p.id=1 AND (p.download_root<>?1 OR p.share_root<>?2 OR f.full_system<>?3 OR f.ask_version<>?4))",
            params![&settings.download_root,&settings.share_root,
                settings.file_access_scope==FileAccessScope::FullSystem,
                settings.file_access_scope==FileAccessScope::AskEachTime], |row| row.get(0))?;
        // Receiver settings may have been loaded before an engine change.
        // Persist the shared engine only through the workspace settings API.
        settings.transport_engine = self.transport_engine()?;
        // Keep legacy receiver rows in the historical 10..=60 range. This
        // preference is independent from the viewer's workspace default.
        let extended_fps = settings.fps == 0 || settings.fps > 60;
        transaction.execute(
            "INSERT INTO desktop_preferences VALUES (1,?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11)
             ON CONFLICT(id) DO UPDATE SET use_self_hosted=excluded.use_self_hosted,
                directory=excluded.directory,lan_allowed=excluded.lan_allowed,
                address=excluded.address,port=excluded.port,source=excluded.source,
                share_root=excluded.share_root,allow_shell=excluded.allow_shell,
                download_root=excluded.download_root,quality=excluded.quality,fps=excluded.fps",
            params![
                settings.use_self_hosted,
                settings.directory,
                settings.lan_allowed,
                settings.address,
                settings.port,
                settings.source,
                settings.share_root,
                settings.allow_shell,
                settings.download_root,
                settings.quality,
                if extended_fps { 30 } else { settings.fps },
            ],
        )?;
        if extended_fps {
            transaction.execute(
                "INSERT INTO video_fps_overrides VALUES ('desktop',?1)",
                [settings.fps],
            )?;
        }
        let files = Capabilities::FILE_READ.with(Capabilities::FILE_WRITE);
        let allowed = settings
            .permissions
            .allowed_capabilities
            .intersection(files);
        let full_system = settings.file_access_scope == FileAccessScope::FullSystem;
        let ask = settings.file_access_scope == FileAccessScope::AskEachTime;
        let trusted = matches!(
            settings.approval_policy,
            ApprovalPolicy::TrustedDevices | ApprovalPolicy::TrustedOnly
        );
        // Retiring a direction, changing the receive location or disabling
        // trust invalidates the old grant even if later switched back.
        let permitted = settings.permissions.allowed_capabilities;
        transaction.execute(
            "UPDATE trusted_controller SET capabilities=capabilities & ~?1
             WHERE ?2 OR (capabilities & ?3)<>0 AND ?4 OR
             ?5",
            params![
                crate::trusted::QUICK_CONSENT_MASK,
                !trusted
                    || !settings.permissions.allow_control
                    || !permitted.includes(Capabilities::FILE_DROP),
                2u32 << 27,
                !permitted.includes(Capabilities::CLIPBOARD),
                inbox_changed
            ],
        )?;
        // Invalidate the grant, not just its current lookup. Reopening a
        // previously disabled folder or raising the limit cannot resurrect it.
        transaction.execute(
            "DELETE FROM trusted_file_controller
             WHERE ?1 OR full_system<>?2 OR share_root<>?3 OR (capabilities & ?4)<>capabilities
                OR EXISTS(SELECT 1 FROM desktop_permissions
                           WHERE id=1 AND (allowed_capabilities & ?5)<>0)",
            params![
                ask || !trusted,
                full_system,
                if full_system {
                    ""
                } else {
                    &settings.share_root
                },
                allowed.bits(),
                files.without(allowed).bits(),
            ],
        )?;
        transaction.execute(
            "INSERT INTO desktop_file_access (id,full_system,ask_version) VALUES (1,?1,?2)
             ON CONFLICT(id) DO UPDATE SET full_system=excluded.full_system,
                ask_version=excluded.ask_version",
            [full_system, ask],
        )?;
        transaction.execute(
            "INSERT INTO desktop_access_policy (id,unattended) VALUES (1,?1)
             ON CONFLICT(id) DO UPDATE SET unattended=excluded.unattended",
            [settings.approval_policy as u8],
        )?;
        transaction.execute(
            "INSERT INTO desktop_transport (id,force_relay) VALUES (1,?1)
             ON CONFLICT(id) DO UPDATE SET force_relay=excluded.force_relay",
            [settings.force_relay],
        )?;
        transaction.execute(
            "INSERT INTO desktop_id_receiver VALUES (1,?1)
             ON CONFLICT(id) DO UPDATE SET enabled=excluded.enabled",
            [!settings.id_receive_disabled],
        )?;
        transaction.execute(
            "INSERT INTO desktop_lan_discovery VALUES (1,?1)
             ON CONFLICT(id) DO UPDATE SET enabled=excluded.enabled",
            [!settings.lan_discovery_disabled],
        )?;
        transaction.execute(
            "INSERT INTO desktop_video (id,resolution,max_mbps,codec,software)
             VALUES (1,?1,?2,?3,?4)
             ON CONFLICT(id) DO UPDATE SET resolution=excluded.resolution,
                max_mbps=excluded.max_mbps,codec=excluded.codec,software=excluded.software",
            params![
                settings.video.resolution.map(|value| value as u8),
                settings.video.max_mbps,
                settings.video.encoding.codec.map(|value| value as u8),
                settings.video.encoding.software,
            ],
        )?;
        let permissions = settings.permissions;
        transaction.execute(
            "INSERT INTO desktop_inbox VALUES (1,?1) ON CONFLICT(id) DO UPDATE SET enabled=excluded.enabled",
            [permissions.allowed_capabilities.includes(Capabilities::FILE_DROP)],
        )?;
        transaction.execute(
            "INSERT INTO desktop_permissions VALUES (1,?1,?2,?3,?4,?5)
             ON CONFLICT(id) DO UPDATE SET request_control=excluded.request_control,
                request_capabilities=excluded.request_capabilities,
                device_authorization=excluded.device_authorization,allow_control=excluded.allow_control,
                allowed_capabilities=excluded.allowed_capabilities",
            params![
                permissions.request_control,
                permissions.request_capabilities.bits(),
                permissions.device_authorization,
                permissions.allow_control,
                permissions.allowed_capabilities.without(Capabilities::FILE_DROP).bits(),
            ],
        )?;
        transaction.commit()?;
        Ok(settings)
    }

    fn desktop_video_preferences(&self) -> Result<DesktopVideoPreferences, StoreError> {
        let row = self
            .db
            .query_row(
                "SELECT resolution,max_mbps,codec,software FROM desktop_video WHERE id=1",
                [],
                |row| {
                    Ok((
                        row.get::<_, Option<u8>>(0)?,
                        row.get(1)?,
                        row.get::<_, Option<u8>>(2)?,
                        row.get(3)?,
                    ))
                },
            )
            .optional()?;
        let Some((resolution, max_mbps, codec, software)) = row else {
            return Ok(DesktopVideoPreferences::default());
        };
        Ok(DesktopVideoPreferences {
            resolution: resolution
                .map(|value| ResolutionLimit::from_value(value).ok_or(StoreError::Invalid))
                .transpose()?,
            max_mbps,
            encoding: EncodingPreference {
                codec: codec
                    .map(|value| Codec::from_value(value).ok_or(StoreError::Invalid))
                    .transpose()?,
                software,
            },
        })
    }
}

#[cfg(test)]
mod file_scope_tests {
    use super::*;

    #[test]
    fn inbox_permission_survives_restart_without_changing_legacy_masks() -> Result<(), StoreError> {
        let dir = tempfile::tempdir().unwrap();
        for allowed in [
            Capabilities::FILE_DROP,
            Capabilities::FILE_READ.with(Capabilities::FILE_WRITE),
            Capabilities::FILE_READ.with(Capabilities::FILE_DROP),
            Capabilities::default(),
        ] {
            let store = Store::open_in(dir.path())?;
            let mut prefs = store.desktop_preferences()?;
            prefs.permissions.allowed_capabilities = allowed;
            prefs.permissions.allow_file_changes = allowed.includes(Capabilities::FILE_WRITE);
            prefs.download_root = dir.path().to_string_lossy().into_owned();
            store.save_desktop_preferences(prefs.clone())?;
            let (legacy, enabled): (u32, bool) = store.db.query_row(
                "SELECT allowed_capabilities,enabled FROM desktop_permissions
                 JOIN desktop_inbox USING(id) WHERE id=1",
                [],
                |row| Ok((row.get(0)?, row.get(1)?)),
            )?;
            assert_eq!(legacy, allowed.without(Capabilities::FILE_DROP).bits());
            assert_eq!(enabled, allowed.includes(Capabilities::FILE_DROP));
            drop(store);

            let restored = Store::open_in(dir.path())?.desktop_preferences()?;
            assert_eq!(restored, prefs);
            assert!(restored.share_root.is_empty());
            assert_eq!(restored.file_access_scope, FileAccessScope::FullSystem);
        }
        Ok(())
    }

    #[test]
    fn legacy_inbox_requires_prior_write_and_an_interactive_policy() -> Result<(), StoreError> {
        let store = Store::open_at(Path::new(":memory:"))?;
        for (policy, interactive) in [
            (ApprovalPolicy::Manual, true),
            (ApprovalPolicy::TrustedDevices, true),
            (ApprovalPolicy::Password, false),
            (ApprovalPolicy::TrustedOnly, false),
        ] {
            for (legacy, write) in [
                (Capabilities::default(), false),
                (Capabilities::FILE_READ, false),
                (Capabilities::FILE_WRITE, true),
                (Capabilities::FILE_READ.with(Capabilities::FILE_WRITE), true),
            ] {
                let mut prefs = DesktopPreferences {
                    approval_policy: policy,
                    file_access_scope: FileAccessScope::FullSystem,
                    share_root: std::env::temp_dir().to_string_lossy().into_owned(),
                    ..DesktopPreferences::default()
                };
                prefs.permissions.allowed_capabilities = legacy.with(Capabilities::AUDIO);
                prefs.permissions.allow_file_changes = write;
                store.save_desktop_preferences(prefs.clone())?;
                // Simulate the first open after upgrading a profile with no inbox preference.
                store
                    .db
                    .execute("DELETE FROM desktop_inbox WHERE id=1", [])?;
                if interactive && write {
                    prefs.permissions.allowed_capabilities = prefs
                        .permissions
                        .allowed_capabilities
                        .with(Capabilities::FILE_DROP);
                }
                let migrated = store.desktop_preferences()?;
                assert_eq!(migrated, prefs, "{policy:?} {legacy:?}");
                store.save_desktop_preferences(migrated)?;
                assert_eq!(store.desktop_preferences()?, prefs);
            }
        }
        Ok(())
    }

    #[test]
    fn enabling_inbox_never_extends_trusted_device_grants() -> Result<(), StoreError> {
        use nexdesk_session::controller::ControllerIdentity;

        let store = Store::open_at(Path::new(":memory:"))?;
        let prefs = DesktopPreferences {
            approval_policy: ApprovalPolicy::TrustedDevices,
            ..DesktopPreferences::default()
        };
        store.save_desktop_preferences(prefs.clone())?;
        let identity = ControllerIdentity::parse(&"A".repeat(43))?;
        let granted = Capabilities::CLIPBOARD;
        store.trust_controller_with_media("lan", &identity, true, granted, true)?;
        store
            .db
            .execute("DELETE FROM desktop_inbox WHERE id=1", [])?;
        let mut migrated = store.desktop_preferences()?;
        assert_eq!(migrated, prefs);
        migrated.approval_policy = ApprovalPolicy::TrustedOnly;
        store.save_desktop_preferences(migrated)?;
        assert_eq!(
            store.controller_grant_with_media("lan", &identity)?,
            Some((true, granted, true))
        );
        assert!(
            store
                .controller_grant("https://directory.example.test", &identity)?
                .is_none()
        );
        store.save_desktop_preferences(prefs)?;
        let invalid = granted.with(Capabilities::FILE_DROP);
        assert!(
            store
                .trust_controller("lan", &identity, true, invalid)
                .is_err()
        );
        // An unscoped grant, including an old manager bit, cannot approve files.
        store.db.execute(
            "UPDATE trusted_controller SET capabilities=capabilities | ?1",
            [Capabilities::FILE_DROP
                .with(Capabilities::FILE_WRITE)
                .bits()],
        )?;
        assert_eq!(
            store.controller_grant_with_media("lan", &identity)?,
            Some((true, granted, true))
        );
        let devices = store.trusted_devices()?;
        assert_eq!(devices.len(), 1);
        assert_eq!(devices[0].capabilities, granted.bits());
        assert!(devices[0].clipboard_media);
        Ok(())
    }

    #[test]
    fn access_review_survives_restarts_until_explicitly_dismissed()
    -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempfile::tempdir()?;
        let store = Store::open_in(dir.path())?;
        let prefs = store.desktop_preferences()?;
        assert_eq!(prefs.approval_policy, ApprovalPolicy::PasswordAccess);
        assert_eq!(prefs.file_access_scope, FileAccessScope::FullSystem);
        assert!(!prefs.allow_shell);
        assert!(store.access_review_pending()?);
        assert!(store.claim_mac_permission_setup()?);
        store.save_desktop_preferences(prefs.clone())?;
        drop(store);
        let store = Store::open_in(dir.path())?;
        assert!(store.access_review_pending()?);
        store.acknowledge_access_review()?;
        store.acknowledge_access_review()?;
        drop(store);
        let store = Store::open_in(dir.path())?;
        assert!(!store.access_review_pending()?);
        assert_eq!(store.desktop_preferences()?, prefs);
        Ok(())
    }

    #[test]
    fn upgrading_keeps_permissions_and_trust_without_a_first_use_review()
    -> Result<(), Box<dyn std::error::Error>> {
        use nexdesk_session::controller::ControllerIdentity;
        let dir = tempfile::tempdir()?;
        let store = Store::open_in(dir.path())?;
        let mut prefs = store.desktop_preferences()?;
        prefs.approval_policy = ApprovalPolicy::TrustedDevices;
        prefs.file_access_scope = FileAccessScope::AskEachTime;
        store.save_desktop_preferences(prefs.clone())?;
        let identity = ControllerIdentity::parse(&"A".repeat(43))?;
        store.trust_controller("lan", &identity, true, Capabilities::CLIPBOARD)?;
        store
            .db
            .execute_batch("DROP TABLE desktop_access_review; PRAGMA user_version=4;")?;
        drop(store);
        let store = Store::open_in(dir.path())?;
        assert!(!store.access_review_pending()?);
        assert_eq!(store.desktop_preferences()?, prefs);
        assert_eq!(
            store.controller_grant("lan", &identity)?,
            Some((true, Capabilities::CLIPBOARD))
        );
        store.revoke_controller("lan", &identity)?;
        drop(store);
        let store = Store::open_in(dir.path())?;
        assert!(store.controller_grant("lan", &identity)?.is_none());
        assert!(!store.access_review_pending()?);
        Ok(())
    }

    #[test]
    fn fresh_profile_writes_password_access_marker_before_settings_are_saved()
    -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempfile::tempdir()?;
        for _ in 0..2 {
            let store = Store::open_in(dir.path())?;
            assert_eq!(
                store.db.query_row(
                    "SELECT full_system,ask_version,EXISTS(SELECT 1 FROM desktop_preferences)
                     FROM desktop_file_access WHERE id=1",
                    [],
                    |row| Ok((
                        row.get::<_, bool>(0)?,
                        row.get::<_, u8>(1)?,
                        row.get::<_, bool>(2)?
                    ))
                )?,
                (true, 0, false)
            );
            assert_eq!(
                store.desktop_preferences()?.file_access_scope,
                FileAccessScope::FullSystem
            );
        }
        Ok(())
    }

    #[test]
    fn existing_database_without_saved_settings_never_opts_in()
    -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempfile::tempdir()?;
        {
            let store = Store::open_in(dir.path())?;
            store.db.execute_batch(
                "DELETE FROM desktop_access_policy;
                UPDATE desktop_file_access SET full_system=0, ask_version=1;",
            )?;
        }
        let store = Store::open_in(dir.path())?;
        let prefs = store.desktop_preferences()?;
        assert_eq!(prefs.approval_policy, ApprovalPolicy::Manual);
        assert_eq!(prefs.file_access_scope, FileAccessScope::AskEachTime);
        Ok(())
    }

    #[test]
    fn migrating_old_scopes_never_enables_ask_or_expands_file_permissions()
    -> Result<(), Box<dyn std::error::Error>> {
        let folder = tempfile::tempdir()?;
        let root = folder.path().to_string_lossy().into_owned();
        for (scope, path, caps) in [
            (FileAccessScope::ShareRoot, "", Capabilities::default()),
            (FileAccessScope::ShareRoot, "", Capabilities::FILE_READ),
            (
                FileAccessScope::ShareRoot,
                root.as_str(),
                Capabilities::FILE_READ,
            ),
            (
                FileAccessScope::FullSystem,
                "",
                Capabilities::FILE_READ.with(Capabilities::FILE_WRITE),
            ),
        ] {
            let db_dir = tempfile::tempdir()?;
            let store = Store::open_in(db_dir.path())?;
            let mut prefs = DesktopPreferences {
                file_access_scope: scope,
                share_root: path.to_owned(),
                ..DesktopPreferences::default()
            };
            prefs.permissions.allowed_capabilities = caps;
            prefs.permissions.allow_file_changes = caps.includes(Capabilities::FILE_WRITE);
            store.save_desktop_preferences(prefs.clone())?;
            // Simulate the pre-ask schema, including profiles written before
            // desktop_file_access existed at all.
            store.db.execute_batch(
                "PRAGMA user_version=0; ALTER TABLE desktop_file_access DROP COLUMN ask_version",
            )?;
            if path.is_empty() && scope == FileAccessScope::ShareRoot {
                store.db.execute("DELETE FROM desktop_file_access", [])?;
            }
            drop(store);
            for _ in 0..2 {
                let store = Store::open_in(db_dir.path())?;
                assert_eq!(store.desktop_preferences()?, prefs);
                store.save_desktop_preferences(prefs.clone())?;
            }
        }
        Ok(())
    }

    #[test]
    fn missing_permissions_use_defaults_and_explicit_opt_outs_survive()
    -> Result<(), Box<dyn std::error::Error>> {
        let defaults: DesktopPermissions = serde_json::from_str("{}")?;
        assert!(defaults.device_authorization && defaults.allow_file_changes);
        let old: DesktopPreferences = serde_json::from_str(
            r#"{"permissions":{"device_authorization":false,"allow_file_changes":false}}"#,
        )?;
        let store = Store::open_at(Path::new(":memory:"))?;
        store.save_desktop_preferences(old)?;
        let saved = store.desktop_preferences()?.permissions;
        assert!(!saved.device_authorization && !saved.allow_file_changes);
        store.db.execute("DELETE FROM desktop_file_changes", [])?;
        let missing = store.desktop_preferences()?.permissions;
        assert!(!missing.device_authorization && missing.allow_file_changes);
        Ok(())
    }

    #[test]
    fn older_file_grants_do_not_inherit_permission_to_delete()
    -> Result<(), Box<dyn std::error::Error>> {
        use nexdesk_session::controller::ControllerIdentity;

        let dir = tempfile::tempdir()?;
        let store = Store::open_in(dir.path())?;
        let id = ControllerIdentity::parse(&"A".repeat(43))?;
        let scope = FileAccessScope::FullSystem;
        let files = Capabilities::FILE_READ.with(Capabilities::FILE_WRITE);
        store.save_desktop_preferences(DesktopPreferences {
            approval_policy: ApprovalPolicy::TrustedDevices,
            permissions: DesktopPermissions {
                allow_file_changes: false,
                ..Default::default()
            },
            ..Default::default()
        })?;
        store.trust_file_controller("lan", &id, scope, "", None, files)?;
        store
            .db
            .execute_batch("PRAGMA user_version=0; DELETE FROM desktop_file_changes")?;
        drop(store);

        let store = Store::open_in(dir.path())?;
        let mut prefs = store.desktop_preferences()?;
        assert!(!prefs.permissions.allow_file_changes);
        assert!(
            store
                .file_controller_grant("lan", &id, scope, "", None)?
                .is_some()
        );
        prefs.permissions.allow_file_changes = true;
        store.save_desktop_preferences(prefs)?;
        assert!(
            store
                .file_controller_grant("lan", &id, scope, "", None)?
                .is_none()
        );
        Ok(())
    }

    #[test]
    fn file_changes_require_a_writable_profile() -> Result<(), StoreError> {
        let store = Store::open_at(Path::new(":memory:"))?;
        let preferences = store.desktop_preferences()?;
        store.save_desktop_preferences(preferences)?;
        let mut saved = store.desktop_preferences()?;
        assert!(saved.permissions.allow_file_changes);
        saved.permissions.allowed_capabilities = Capabilities::FILE_READ;
        store.save_desktop_preferences(saved)?;
        assert!(!store.desktop_preferences()?.permissions.allow_file_changes);
        Ok(())
    }

    #[test]
    fn file_access_defaults_to_recommended_and_persists_explicit_changes() -> Result<(), StoreError>
    {
        let store = Store::open_at(Path::new(":memory:"))?;
        let mut preferences = store.desktop_preferences()?;
        assert_eq!(preferences.approval_policy, ApprovalPolicy::PasswordAccess);
        assert!(preferences.permissions.allow_file_changes);
        assert!(preferences.permissions.device_authorization);
        assert!(store.claim_mac_permission_setup()?);
        assert!(!store.claim_mac_permission_setup()?);
        assert_eq!(preferences.file_access_scope, FileAccessScope::FullSystem);
        assert_eq!(
            serde_json::to_value(&preferences).unwrap()["file_access_scope"],
            "full_system"
        );
        preferences.file_access_scope = FileAccessScope::FullSystem;
        preferences.share_root = std::env::temp_dir().to_string_lossy().into_owned();
        store.save_desktop_preferences(preferences.clone())?;
        assert_eq!(
            store.desktop_preferences()?.file_access_scope,
            FileAccessScope::FullSystem
        );
        preferences.file_access_scope = FileAccessScope::ShareRoot;
        store.save_desktop_preferences(preferences.clone())?;
        let restored = store.desktop_preferences()?;
        assert_eq!(restored.file_access_scope, FileAccessScope::ShareRoot);
        assert_eq!(restored.share_root, preferences.share_root);
        let legacy = serde_json::to_value(&restored).unwrap();
        assert!(legacy.get("file_access_scope").is_none());
        assert_eq!(
            serde_json::from_value::<DesktopPreferences>(legacy).unwrap(),
            restored
        );
        let legacy: DesktopPreferences = serde_json::from_str("{}").unwrap();
        assert_eq!(legacy.file_access_scope, FileAccessScope::ShareRoot);
        assert_eq!(legacy.approval_policy, ApprovalPolicy::Manual);
        preferences.file_access_scope = FileAccessScope::AskEachTime;
        store.save_desktop_preferences(preferences)?;
        assert!(store.desktop_preferences()?.share_root.is_empty());
        assert_eq!(
            store.db.query_row(
                "SELECT full_system,ask_version FROM desktop_file_access",
                [],
                |row| Ok((row.get::<_, bool>(0)?, row.get::<_, u8>(1)?))
            )?,
            (false, 1)
        );
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn new_desktop_requests_display_but_preserves_saved_permission_masks() -> Result<(), StoreError>
    {
        let store = Store::open_at(Path::new(":memory:"))?;
        let mut settings = store.desktop_preferences()?;
        assert_eq!(settings.permissions.request_capabilities.bits(), 51);
        assert_eq!(settings.permissions.allowed_capabilities.bits(), 191);
        settings.permissions.request_capabilities = Capabilities::from_bits(35).unwrap();
        store.save_desktop_preferences(settings)?;
        assert_eq!(
            store
                .desktop_preferences()?
                .permissions
                .request_capabilities
                .bits(),
            35
        );
        Ok(())
    }

    #[test]
    fn discovery_can_be_disabled_without_disabling_the_lan_listener() -> Result<(), StoreError> {
        let store = Store::open_at(Path::new(":memory:"))?;
        assert!(!store.desktop_preferences()?.lan_discovery_disabled);
        store.save_desktop_preferences(DesktopPreferences {
            lan_discovery_disabled: true,
            ..DesktopPreferences::default()
        })?;
        let settings = store.desktop_preferences()?;
        assert!(settings.lan_discovery_disabled);
        assert!(settings.lan_allowed);
        store.save_desktop_preferences(DesktopPreferences {
            lan_allowed: false,
            lan_discovery_disabled: false,
            ..settings
        })?;
        assert!(!store.desktop_preferences()?.lan_discovery_disabled);
        assert!(!store.desktop_preferences()?.lan_allowed);
        Ok(())
    }

    #[test]
    fn approval_policy_preserves_legacy_values_and_persists_password_mode() -> Result<(), StoreError>
    {
        let store = Store::open_at(Path::new(":memory:"))?;
        store.save_desktop_preferences(DesktopPreferences::default())?;
        for (value, expected) in [
            (false, ApprovalPolicy::Manual),
            (true, ApprovalPolicy::TrustedDevices),
        ] {
            let legacy = DesktopPreferences::deserialize(serde::de::value::MapDeserializer::<
                _,
                serde::de::value::Error,
            >::new(
                [("unattended", value)].into_iter()
            ))
            .unwrap();
            assert_eq!(legacy.approval_policy, expected);
            store
                .db
                .execute("UPDATE desktop_access_policy SET unattended=?1", [value])?;
            assert_eq!(store.desktop_preferences()?.approval_policy, expected);
        }
        store.save_desktop_preferences(DesktopPreferences {
            approval_policy: ApprovalPolicy::Password,
            ..DesktopPreferences::default()
        })?;
        assert_eq!(
            store.desktop_preferences()?.approval_policy,
            ApprovalPolicy::Password
        );
        Ok(())
    }

    #[test]
    fn preserves_legacy_profile_and_remembers_inactive_directory() -> Result<(), StoreError> {
        let store = Store::open_at(Path::new(":memory:"))?;
        assert_eq!(store.desktop_preferences()?, DesktopPreferences::default());
        store.save_host_preferences(&HostPreferences {
            address: "192.168.12.15".into(),
            port: 55000,
            source: "screen:4".into(),
            share_root: String::new(),
            directory: "https://PRIVATE.example.test:443/".into(),
        })?;
        let mut migrated = store.desktop_preferences()?;
        assert!(migrated.use_self_hosted);
        assert_eq!(migrated.file_access_scope, FileAccessScope::ShareRoot);
        assert_eq!(migrated.directory, "https://private.example.test");
        assert_eq!(migrated.port, 55000);
        assert_eq!(migrated.source, "screen:4");
        migrated.use_self_hosted = false;
        migrated.force_relay = true;
        migrated.video = DesktopVideoPreferences {
            resolution: Some(ResolutionLimit::Qhd),
            max_mbps: Some(16),
            encoding: EncodingPreference {
                codec: Some(Codec::Av1),
                software: true,
            },
        };
        migrated.permissions.device_authorization = true;
        migrated.permissions.allow_control = false;
        migrated.permissions.allowed_capabilities = Capabilities::AUDIO;
        migrated.permissions.allow_file_changes = false;
        assert_eq!(store.save_desktop_preferences(migrated.clone())?, migrated);
        assert_eq!(store.desktop_preferences()?, migrated);
        assert_eq!(
            migrated
                .active_origin("https://default.example.test")?
                .map(|origin| origin.to_string()),
            Some("https://default.example.test".into())
        );
        assert!(migrated.active_origin("")?.is_none());
        Ok(())
    }

    #[test]
    fn trusted_only_uses_existing_unexpired_grants_without_enrolling() -> Result<(), StoreError> {
        use nexdesk_session::controller::ControllerIdentity;

        let store = Store::open_at(Path::new(":memory:"))?;
        let mut settings = DesktopPreferences {
            approval_policy: ApprovalPolicy::TrustedDevices,
            ..DesktopPreferences::default()
        };
        store.save_desktop_preferences(settings.clone())?;
        let identity = ControllerIdentity::parse(&"A".repeat(43))?;
        let scope = "https://directory.example.test";
        store.trust_controller(scope, &identity, true, Capabilities::CLIPBOARD)?;
        settings.approval_policy = ApprovalPolicy::TrustedOnly;
        store.save_desktop_preferences(settings.clone())?;
        assert_eq!(store.desktop_preferences()?, settings);
        assert_eq!(
            store.controller_grant(scope, &identity)?,
            Some((true, Capabilities::CLIPBOARD)),
        );
        assert!(store.controller_grant("lan", &identity)?.is_none());
        assert!(
            store
                .trust_controller("lan", &identity, true, Capabilities::default())
                .is_err()
        );
        store
            .db
            .execute("UPDATE trusted_controller SET expires_at=unixepoch()", [])?;
        assert!(store.controller_grant(scope, &identity)?.is_none());
        Ok(())
    }

    #[test]
    fn trusted_only_clears_shell_on_save_and_when_reading_older_settings() -> Result<(), StoreError>
    {
        let store = Store::open_at(Path::new(":memory:"))?;
        let settings = DesktopPreferences {
            allow_shell: true,
            approval_policy: ApprovalPolicy::TrustedOnly,
            ..DesktopPreferences::default()
        };
        assert!(!store.save_desktop_preferences(settings)?.allow_shell);
        store
            .db
            .execute("UPDATE desktop_preferences SET allow_shell=1", [])?;
        assert!(!store.desktop_preferences()?.allow_shell);
        Ok(())
    }

    #[test]
    fn virtual_display_upgrade_defaults_on_but_remembers_refusal()
    -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempfile::tempdir()?;
        Store::open_in(dir.path())?
            .db
            .execute_batch("DROP TABLE desktop_virtual_display; PRAGMA user_version=2;")?;
        let store = Store::open_in(dir.path())?;
        let mut settings = store.desktop_preferences()?;
        assert!(settings.allow_virtual_display);
        settings.allow_virtual_display = false;
        store.save_desktop_preferences(settings)?;
        drop(store);
        assert!(
            !Store::open_in(dir.path())?
                .desktop_preferences()?
                .allow_virtual_display
        );
        Ok(())
    }

    #[test]
    fn privacy_permissions_are_local_opt_in_and_survive_reopen()
    -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempfile::tempdir()?;
        let store = Store::open_in(dir.path())?;
        store
            .db
            .execute_batch("DROP TABLE desktop_privacy; PRAGMA user_version=1;")?;
        drop(store);
        let store = Store::open_in(dir.path())?;
        let settings = store.desktop_preferences()?;
        assert_eq!(settings.privacy_allowed, 0);
        store.save_desktop_preferences(DesktopPreferences {
            privacy_allowed: 0x85,
            ..settings
        })?;
        drop(store);
        assert_eq!(
            Store::open_in(dir.path())?
                .desktop_preferences()?
                .privacy_allowed,
            5
        );
        Ok(())
    }

    #[test]
    fn rejects_unrestricted_listeners_and_invalid_settings() {
        for address in ["0.0.0.0", "::", "8.8.8.8", "ff02::1"] {
            assert!(
                DesktopPreferences {
                    address: address.into(),
                    ..DesktopPreferences::default()
                }
                .validated()
                .is_err()
            );
        }
        assert!(
            DesktopPreferences {
                use_self_hosted: true,
                directory: "http://192.168.1.10".into(),
                ..DesktopPreferences::default()
            }
            .validated()
            .is_err()
        );
        let mut settings = DesktopPreferences::default();
        settings.permissions.allowed_capabilities = Capabilities::SHELL;
        assert!(settings.validated().is_err());
        let mut settings = DesktopPreferences::default();
        settings.permissions.request_capabilities = Capabilities::FILE_DROP;
        assert!(settings.validated().is_err());
    }
}
