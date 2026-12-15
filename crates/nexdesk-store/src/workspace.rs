use std::net::IpAddr;

use nexdesk_core::TransportPreference;
use nexdesk_directory::DirectoryProxy;
use nexdesk_session::{collaboration::Quality, pairing::HostIdentity};
use rusqlite::{OptionalExtension, Transaction, TransactionBehavior, params};
use serde::{Deserialize, Serialize, de::IgnoredAny};
use zeroize::Zeroizing;

use crate::{Store, StoreError, vault::LockedVault};

#[derive(Clone, Copy, Debug, Default, Deserialize, Eq, PartialEq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum WorkspaceThemeMode {
    Dark,
    Light,
    #[default]
    System,
}

#[derive(Clone, Copy, Debug, Default, Deserialize, Eq, PartialEq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum DeviceCoverStyle {
    #[default]
    Soft,
    Slate,
}

#[derive(Clone, Copy, Debug, Default, Deserialize, Eq, PartialEq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum AssistLayout {
    #[default]
    Stacked,
    Split,
}

#[derive(Clone, Copy, Debug, Default, Deserialize, Eq, PartialEq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum DevicesLayout {
    #[default]
    Split,
    List,
}

#[derive(Clone, Copy, Debug, Default, Deserialize, Eq, PartialEq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum SessionWindowChrome {
    #[default]
    Floating,
    TopBar,
}

#[derive(Clone, Copy, Debug, Default, Deserialize, Eq, PartialEq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum RemoteImeMode {
    #[default]
    Remote,
    Local,
}

#[derive(Clone, Debug, Deserialize, Serialize)]
#[serde(default, deny_unknown_fields)]
pub struct WorkspacePreferences {
    // Accept persisted settings and requests from clients that still send this key.
    #[serde(rename = "theme_preset", skip_serializing)]
    _legacy_theme_preset: IgnoredAny,
    pub theme_mode: WorkspaceThemeMode,
    pub device_cover_style: DeviceCoverStyle,
    pub assist_layout: AssistLayout,
    pub devices_layout: DevicesLayout,
    pub transport_engine: TransportPreference,
    pub session_window_chrome: SessionWindowChrome,
    pub multi_tab_window: bool,
    pub tab_show_device_code: bool,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub prevent_sleep: bool,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub auto_open_download_dir: bool,
    pub show_host_file_transfer_notice: bool,
    pub fullscreen: bool,
    pub remember_presets: bool,
    pub quality: Option<u8>,
    pub actual_pixels: bool,
    pub fps: Option<u16>,
    pub match_local_resolution: bool,
    pub low_latency: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub chroma_444: Option<bool>,
    pub play_sound: bool,
    pub clipboard: Option<bool>,
    pub scale_cursor: bool,
    pub fixed_fps: bool,
    pub vsync: bool,
    pub accelerated_rendering: bool,
    pub hardware_decode: bool,
    pub bandwidth: Option<u16>,
    pub sharpness: u16,
    pub forward_shortcuts: bool,
    pub map_modifiers: bool,
    pub mac_ctrl_key: String,
    pub mac_meta_key: String,
    pub mac_alt_key: String,
    pub unicode_input: bool,
    pub remote_ime_mode: RemoteImeMode,
    pub wheel_speed: u16,
    pub invert_wheel: bool,
    pub swap_buttons: bool,
    pub save_passwords: bool,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub lock_remote_on_disconnect: bool,
    pub keep_screen_awake_when_controlled: bool,
    pub shortcuts: [Option<WorkspaceShortcut>; 5],
    pub proxy: WorkspaceProxy,
}

impl Default for WorkspacePreferences {
    fn default() -> Self {
        Self {
            _legacy_theme_preset: IgnoredAny,
            theme_mode: WorkspaceThemeMode::default(),
            device_cover_style: Default::default(),
            assist_layout: Default::default(),
            devices_layout: Default::default(),
            transport_engine: TransportPreference::default(),
            session_window_chrome: SessionWindowChrome::default(),
            multi_tab_window: true,
            tab_show_device_code: false,
            prevent_sleep: false,
            auto_open_download_dir: false,
            show_host_file_transfer_notice: true,
            fullscreen: false,
            remember_presets: true,
            quality: None,
            actual_pixels: false,
            fps: None,
            match_local_resolution: false,
            low_latency: false,
            chroma_444: None,
            play_sound: true,
            clipboard: None,
            scale_cursor: true,
            fixed_fps: false,
            vsync: false,
            accelerated_rendering: true,
            hardware_decode: true,
            bandwidth: None,
            sharpness: 100,
            forward_shortcuts: true,
            map_modifiers: false,
            mac_ctrl_key: "command".into(),
            mac_meta_key: "control".into(),
            mac_alt_key: "option".into(),
            unicode_input: true,
            remote_ime_mode: RemoteImeMode::Remote,
            wheel_speed: 100,
            invert_wheel: false,
            swap_buttons: false,
            save_passwords: true,
            lock_remote_on_disconnect: false,
            keep_screen_awake_when_controlled: false,
            shortcuts: [None; 5],
            proxy: WorkspaceProxy::default(),
        }
    }
}

#[derive(Clone, Copy, Debug, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub struct WorkspaceShortcut {
    pub key: u64,
    pub modifiers: u8,
}

#[derive(Clone, Debug, Default, Deserialize, Serialize)]
#[serde(default, deny_unknown_fields)]
pub struct WorkspaceProxy {
    pub enabled: bool,
    pub socks5: bool,
    pub host: String,
    pub port: Option<u16>,
    pub username: String,
}

#[derive(Clone, Debug, Default, Deserialize, Serialize)]
#[serde(default, deny_unknown_fields)]
pub struct SessionPreset {
    pub fullscreen: Option<bool>,
    pub scale: Option<u8>,
    pub zoom_percent: Option<u16>,
    pub lift_shadows: Option<bool>,
    pub quality: Option<Quality>,
    pub volume: Option<u8>,
}

impl WorkspaceProxy {
    fn valid(&self) -> bool {
        self.host.len() <= 253
            && (self.host.is_empty() || valid_proxy_host(&self.host))
            && self.port != Some(0)
            && self.username.len() <= 128
            && !self.username.chars().any(char::is_control)
            && (!self.enabled || !self.host.is_empty() && self.port.is_some())
    }

    fn account(&self) -> String {
        // Tie the credential to its authority and account. It is never serialized.
        use sha2::{Digest, Sha256};
        let identity = format!(
            "{}\n{}\n{}\n{}",
            self.socks5,
            self.host.to_ascii_lowercase(),
            self.port.unwrap_or_default(),
            self.username,
        );
        format!("workspace-proxy-{:x}", Sha256::digest(identity.as_bytes()))
    }
}

fn valid_proxy_host(host: &str) -> bool {
    let address = host
        .strip_prefix('[')
        .and_then(|value| value.strip_suffix(']'))
        .unwrap_or(host);
    address.parse::<IpAddr>().is_ok()
        || host.trim_end_matches('.').split('.').all(|label| {
            !label.is_empty()
                && label.len() <= 63
                && !label.starts_with('-')
                && !label.ends_with('-')
                && label
                    .bytes()
                    .all(|byte| byte.is_ascii_alphanumeric() || byte == b'-')
        })
}

impl WorkspacePreferences {
    fn valid(&self) -> bool {
        self.quality.is_none_or(|value| value <= 4)
            && self
                .fps
                .is_none_or(|fps| matches!(fps, 30 | 60 | 144 | 160 | 240))
            && self
                .bandwidth
                .is_none_or(|rate| matches!(rate, 0 | 1 | 3 | 5 | 10 | 20 | 30 | 40 | 50))
            && self.sharpness <= 300
            && [&self.mac_ctrl_key, &self.mac_meta_key, &self.mac_alt_key]
                .iter()
                .all(|key| matches!(key.as_str(), "command" | "control" | "option"))
            && (50..=200).contains(&self.wheel_speed)
            && self
                .shortcuts
                .iter()
                .flatten()
                .all(|shortcut| shortcut.key != 0 && (1..=15).contains(&shortcut.modifiers))
            && self.proxy.valid()
    }
}

impl Store {
    // The viewer and receiver use the same persisted engine preference.
    pub fn transport_engine(&self) -> Result<TransportPreference, StoreError> {
        Ok(self.workspace_preferences()?.transport_engine)
    }

    pub fn workspace_preferences(&self) -> Result<WorkspacePreferences, StoreError> {
        let saved: Option<String> = self
            .db
            .query_row(
                "SELECT json FROM workspace_preferences WHERE id=1",
                [],
                |row| row.get(0),
            )
            .optional()?;
        let settings: WorkspacePreferences = saved
            .as_deref()
            .map(serde_json::from_str)
            .transpose()
            .map_err(|_| StoreError::Invalid)?
            .unwrap_or_default();
        settings
            .valid()
            .then_some(settings)
            .ok_or(StoreError::Invalid)
    }

    pub fn save_workspace_preferences(
        &self,
        settings: WorkspacePreferences,
    ) -> Result<WorkspacePreferences, StoreError> {
        self.save_workspace_with_proxy(settings, None)
    }

    pub fn save_workspace_with_proxy(
        &self,
        settings: WorkspacePreferences,
        password: Option<&str>,
    ) -> Result<WorkspacePreferences, StoreError> {
        if !settings.valid() {
            return Err(StoreError::Invalid);
        }
        let vault = self.lock_credentials()?;
        let value = serde_json::to_string(&settings).map_err(|_| StoreError::Invalid)?;
        if let Some(password) = password {
            settings.proxy.validate_password(password)?;
        }
        let previous = self.workspace_preferences()?;
        let saving_changed = previous.save_passwords != settings.save_passwords;
        let previous = previous.proxy;
        let next_account = settings.proxy.account();
        let old_account = previous.account();
        let retire = !previous.username.is_empty()
            && (old_account != next_account || previous.enabled && !settings.proxy.enabled);
        let password = password.filter(|_| settings.proxy.enabled || !retire);
        let write = Transaction::new_unchecked(&self.db, TransactionBehavior::Immediate)?;
        write.execute(
            "INSERT INTO workspace_preferences VALUES (1,?1)
             ON CONFLICT(id) DO UPDATE SET json=excluded.json",
            [value],
        )?;
        if retire {
            vault.delete_secret(&old_account)?;
        }
        if let Some(password) = password {
            write_proxy_password(&vault, &next_account, password)?;
        }
        write.commit()?;
        if saving_changed {
            self.credential_orders
                .lock()
                .unwrap_or_else(|error| error.into_inner())
                .save_after = super::credential_write_token();
        }
        if retire {
            vault.retire_legacy_secret(&old_account);
        }
        if password.is_some() {
            vault.retire_legacy_secret(&next_account);
        }
        Ok(settings)
    }

    pub fn directory_proxy(&self) -> Result<Option<DirectoryProxy>, StoreError> {
        let vault = self.lock_credentials()?;
        let proxy = self.workspace_preferences()?.proxy;
        if !proxy.enabled {
            return Ok(None);
        }
        let bytes = if proxy.username.is_empty() {
            None
        } else {
            vault.read_secret(&proxy.account())?
        };
        let password = Zeroizing::new(
            bytes
                .as_deref()
                .map(|value| std::str::from_utf8(value))
                .transpose()
                .map_err(|_| StoreError::Invalid)?
                .unwrap_or_default()
                .to_owned(),
        );
        DirectoryProxy::new(
            proxy.socks5,
            &proxy.host,
            proxy.port.ok_or(StoreError::Invalid)?,
            proxy.username,
            password,
        )
        .map(Some)
        .map_err(|_| StoreError::Invalid)
    }

    pub fn set_workspace_proxy_password(
        &self,
        proxy: WorkspaceProxy,
        password: &str,
    ) -> Result<(), StoreError> {
        proxy.validate_password(password)?;
        let vault = self.lock_credentials()?;
        let account = proxy.account();
        write_proxy_password(&vault, &account, password)?;
        if !password.is_empty() {
            vault.retire_legacy_secret(&account);
        }
        Ok(())
    }

    pub fn session_preset(
        &self,
        mode: &str,
        identity: &str,
    ) -> Result<Option<SessionPreset>, StoreError> {
        check_preset_key(mode, identity)?;
        let value: Option<String> = self
            .db
            .query_row(
                "SELECT json FROM device_session_presets WHERE mode=?1 AND identity=?2",
                params![mode, identity],
                |row| row.get(0),
            )
            .optional()?;
        value
            .as_deref()
            .map(serde_json::from_str)
            .transpose()
            .map_err(|_| StoreError::Invalid)
    }

    pub fn save_session_preset(
        &self,
        mode: &str,
        identity: &str,
        preset: SessionPreset,
    ) -> Result<(), StoreError> {
        check_preset_key(mode, identity)?;
        if preset.scale.is_some_and(|scale| scale > 2)
            || preset
                .zoom_percent
                .is_some_and(|zoom| !(100..=400).contains(&zoom))
            || preset.volume.is_some_and(|volume| volume > 100)
            || preset.quality.is_some_and(|quality| !quality.valid())
        {
            return Err(StoreError::Invalid);
        }
        let write = self.db.unchecked_transaction()?;
        write.execute(
            "INSERT INTO device_session_presets VALUES (?1,?2,?3,unixepoch())
             ON CONFLICT(mode,identity) DO UPDATE SET json=excluded.json,updated_at=excluded.updated_at",
            params![mode, identity, serde_json::to_string(&preset).map_err(|_| StoreError::Invalid)?],
        )?;
        write.execute(
            "DELETE FROM device_session_presets WHERE rowid IN
             (SELECT rowid FROM device_session_presets ORDER BY updated_at DESC,rowid DESC LIMIT -1 OFFSET 128)",
            [],
        )?;
        write.commit()?;
        Ok(())
    }

    pub fn clear_session_presets(&self) -> Result<(), StoreError> {
        self.db.execute("DELETE FROM device_session_presets", [])?;
        Ok(())
    }
}

impl WorkspaceProxy {
    fn validate_password(&self, password: &str) -> Result<(), StoreError> {
        if !self.valid()
            || self.host.is_empty()
            || self.port.is_none()
            || password.len() > if self.socks5 { 255 } else { 512 }
            || password.chars().any(char::is_control)
            || !self.socks5 && self.username.contains(':')
            || self.username.is_empty() && !password.is_empty()
        {
            return Err(StoreError::Invalid);
        }
        Ok(())
    }
}

fn write_proxy_password(
    vault: &LockedVault<'_>,
    account: &str,
    password: &str,
) -> Result<(), StoreError> {
    if password.is_empty() {
        vault.delete_secret(account)
    } else {
        vault.write_secret(account, password.as_bytes())
    }
}

fn check_preset_key(mode: &str, identity: &str) -> Result<(), StoreError> {
    if matches!(mode, "lan" | "id") && identity.parse::<HostIdentity>().is_ok() {
        Ok(())
    } else {
        Err(StoreError::Invalid)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::DesktopPreferences;
    use nexdesk_session::pairing::{AccessCode, HostPairing};

    #[test]
    fn general_settings_default_off_and_persist_in_workspace() -> Result<(), StoreError> {
        let store = Store::open_at(std::path::Path::new(":memory:"))?;
        store
            .db
            .execute("INSERT INTO workspace_preferences VALUES (1,'{}')", [])?;
        let mut preferences = store.workspace_preferences()?;
        assert!(!preferences.prevent_sleep);
        assert!(!preferences.auto_open_download_dir);
        preferences.prevent_sleep = true;
        preferences.auto_open_download_dir = true;
        preferences.session_window_chrome = SessionWindowChrome::TopBar;
        store.save_workspace_preferences(preferences)?;
        let saved = store.workspace_preferences()?;
        assert!(saved.prevent_sleep && saved.auto_open_download_dir);
        assert_eq!(saved.session_window_chrome, SessionWindowChrome::TopBar);
        Ok(())
    }

    #[test]
    fn host_file_transfer_notices_default_on_and_can_be_disabled() -> Result<(), StoreError> {
        let store = Store::open_at(std::path::Path::new(":memory:"))?;
        store
            .db
            .execute("INSERT INTO workspace_preferences VALUES (1,'{}')", [])?;
        let mut preferences = store.workspace_preferences()?;
        assert!(preferences.show_host_file_transfer_notice);
        preferences.show_host_file_transfer_notice = false;
        store.save_workspace_preferences(preferences)?;
        assert!(
            !store
                .workspace_preferences()?
                .show_host_file_transfer_notice
        );
        Ok(())
    }

    #[test]
    fn disconnect_lock_defaults_off_and_is_saved_in_workspace_preferences() -> Result<(), StoreError>
    {
        let store = Store::open_at(std::path::Path::new(":memory:"))?;
        store
            .db
            .execute("INSERT INTO workspace_preferences VALUES (1,'{}')", [])?;
        let mut preferences = store.workspace_preferences()?;
        assert!(!preferences.lock_remote_on_disconnect);
        preferences.lock_remote_on_disconnect = true;
        store.save_workspace_preferences(preferences)?;
        assert!(store.workspace_preferences()?.lock_remote_on_disconnect);
        Ok(())
    }

    #[test]
    fn a_failed_proxy_secret_update_rolls_back_the_configuration_and_password()
    -> Result<(), StoreError> {
        let store = Store::open_at(std::path::Path::new(":memory:"))?;
        let previous = WorkspacePreferences {
            proxy: WorkspaceProxy {
                enabled: true,
                host: "proxy.test".into(),
                port: Some(8080),
                username: "fixture".into(),
                ..WorkspaceProxy::default()
            },
            ..WorkspacePreferences::default()
        };
        let account = previous.proxy.account();
        store.save_workspace_with_proxy(previous.clone(), Some("old fixture"))?;
        store.db.execute_batch(
            "CREATE TEMP TRIGGER reject_new_secret BEFORE INSERT ON encrypted_secrets
             BEGIN SELECT RAISE(ABORT,'test write failure'); END;",
        )?;
        let mut next = previous;
        next.proxy.host = "replacement.test".into();
        assert!(
            store
                .save_workspace_with_proxy(next, Some("new fixture"))
                .is_err()
        );
        assert_eq!(store.workspace_preferences()?.proxy.host, "proxy.test");
        assert_eq!(
            &**store.lock_credentials()?.read_secret(&account)?.unwrap(),
            b"old fixture"
        );
        Ok(())
    }

    #[test]
    fn transport_engine_is_shared_by_viewer_and_receiver_and_defaults_for_legacy_settings()
    -> Result<(), Box<dyn std::error::Error>> {
        let scratch = tempfile::tempdir()?;
        let workspace = Store::open_in(scratch.path())?;
        let receiver = Store::open_in(scratch.path())?;
        workspace
            .db
            .execute("INSERT INTO workspace_preferences VALUES (1,'{}')", [])?;
        let old_receiver = receiver.desktop_preferences()?;
        assert_eq!(
            old_receiver.transport_engine,
            TransportPreference::default()
        );
        assert_eq!(
            workspace.transport_engine()?,
            TransportPreference::default()
        );

        for (engine, value) in [
            (TransportPreference::WebRtc, "webrtc"),
            (TransportPreference::NativeUdp, "native_udp"),
        ] {
            let saved = workspace.save_workspace_preferences(WorkspacePreferences {
                transport_engine: engine,
                ..WorkspacePreferences::default()
            })?;
            assert_eq!(serde_json::to_value(saved)?["transport_engine"], value);
            assert_eq!(receiver.desktop_preferences()?.transport_engine, engine);
            assert_eq!(
                receiver
                    .save_desktop_preferences(old_receiver.clone())?
                    .transport_engine,
                engine
            );
            assert_eq!(workspace.transport_engine()?, engine);
        }
        assert_eq!(
            Store::open_in(scratch.path())?.transport_engine()?,
            TransportPreference::NativeUdp
        );
        Ok(())
    }

    #[test]
    fn ime_mode_defaults_to_remote_and_roundtrips_independently_of_unicode_input()
    -> Result<(), Box<dyn std::error::Error>> {
        let legacy: WorkspacePreferences = serde_json::from_str(r#"{"unicode_input":false}"#)?;
        assert_eq!(legacy.remote_ime_mode, RemoteImeMode::Remote);
        assert_eq!(serde_json::to_value(&legacy)?["remote_ime_mode"], "remote");
        assert!(!legacy.unicode_input);
        let scratch = tempfile::tempdir()?;
        let path = scratch.path().join("workspace.sqlite3");
        Store::open_at(&path)?.save_workspace_preferences(WorkspacePreferences {
            remote_ime_mode: RemoteImeMode::Local,
            ..legacy
        })?;
        let restored = Store::open_at(&path)?.workspace_preferences()?;
        assert_eq!(restored.remote_ime_mode, RemoteImeMode::Local);
        assert_eq!(serde_json::to_value(&restored)?["remote_ime_mode"], "local");
        assert!(!restored.unicode_input);
        Ok(())
    }

    #[test]
    fn workspace_layout_preferences_upgrade_and_roundtrip() -> Result<(), Box<dyn std::error::Error>>
    {
        let legacy: WorkspacePreferences = serde_json::from_str(r#"{"theme_mode":"dark"}"#)?;
        for settings in [&WorkspacePreferences::default(), &legacy] {
            assert_eq!(settings.device_cover_style, DeviceCoverStyle::Soft);
            assert_eq!(settings.assist_layout, AssistLayout::Stacked);
            assert_eq!(settings.devices_layout, DevicesLayout::Split);
        }
        let scratch = tempfile::tempdir()?;
        let path = scratch.path().join("workspace.sqlite3");
        Store::open_at(&path)?.save_workspace_preferences(WorkspacePreferences {
            device_cover_style: DeviceCoverStyle::Slate,
            assist_layout: AssistLayout::Split,
            devices_layout: DevicesLayout::List,
            ..legacy
        })?;
        let restored = Store::open_at(&path)?.workspace_preferences()?;
        assert_eq!(restored.theme_mode, WorkspaceThemeMode::Dark);
        assert_eq!(restored.device_cover_style, DeviceCoverStyle::Slate);
        assert_eq!(restored.assist_layout, AssistLayout::Split);
        assert_eq!(restored.devices_layout, DevicesLayout::List);
        let json = serde_json::to_value(restored)?;
        assert_eq!(json["device_cover_style"], "slate");
        assert_eq!(json["assist_layout"], "split");
        assert_eq!(json["devices_layout"], "list");
        Ok(())
    }

    #[test]
    fn workspace_preferences_roundtrip_without_changing_existing_defaults()
    -> Result<(), Box<dyn std::error::Error>> {
        let scratch = tempfile::tempdir()?;
        let path = scratch.path().join("desktop.sqlite3");
        let store = Store::open_at(&path)?;
        assert!(!store.desktop_preferences()?.id_receive_disabled);
        store.save_desktop_preferences(DesktopPreferences {
            id_receive_disabled: true,
            ..DesktopPreferences::default()
        })?;
        let legacy = serde_json::from_str::<WorkspacePreferences>("{}")?;
        assert!(!legacy.vsync);
        assert!(legacy.hardware_decode && legacy.scale_cursor);
        assert_eq!(legacy.theme_mode, WorkspaceThemeMode::System);
        assert_eq!(legacy.session_window_chrome, SessionWindowChrome::Floating);
        assert!(legacy.multi_tab_window);
        assert!(!legacy.tab_show_device_code);
        assert!(!legacy.map_modifiers);
        assert_eq!(legacy.mac_ctrl_key, "command");
        assert_eq!(legacy.mac_meta_key, "control");
        assert_eq!(legacy.mac_alt_key, "option");
        assert!(!legacy.keep_screen_awake_when_controlled);
        let old_theme: WorkspacePreferences =
            serde_json::from_str(r#"{"theme_preset":"warm_paper","theme_mode":"dark"}"#)?;
        assert_eq!(old_theme.theme_mode, WorkspaceThemeMode::Dark);
        assert!(
            serde_json::to_value(&old_theme)?
                .get("theme_preset")
                .is_none()
        );
        let settings = WorkspacePreferences {
            theme_mode: WorkspaceThemeMode::System,
            session_window_chrome: SessionWindowChrome::TopBar,
            multi_tab_window: false,
            tab_show_device_code: true,
            map_modifiers: true,
            mac_ctrl_key: "option".into(),
            mac_meta_key: "command".into(),
            mac_alt_key: "control".into(),
            keep_screen_awake_when_controlled: true,
            vsync: true,
            hardware_decode: false,
            scale_cursor: false,
            fps: Some(240),
            save_passwords: false,
            wheel_speed: 140,
            proxy: WorkspaceProxy {
                enabled: true,
                socks5: true,
                host: "proxy.example.test".into(),
                port: Some(1080),
                username: "fixture".into(),
            },
            ..WorkspacePreferences::default()
        };
        store.save_workspace_preferences(settings)?;
        drop(store);
        let restored = Store::open_at(&path)?;
        let settings = restored.workspace_preferences()?;
        assert_eq!(settings.theme_mode, WorkspaceThemeMode::System);
        assert_eq!(settings.session_window_chrome, SessionWindowChrome::TopBar);
        assert_eq!(
            serde_json::to_value(&settings)?["session_window_chrome"],
            "top_bar"
        );
        assert!(settings.vsync);
        assert!(!settings.hardware_decode && !settings.scale_cursor);
        assert!(!settings.multi_tab_window);
        assert!(settings.tab_show_device_code);
        assert!(settings.map_modifiers);
        assert_eq!(settings.mac_ctrl_key, "option");
        assert_eq!(settings.mac_meta_key, "command");
        assert_eq!(settings.mac_alt_key, "control");
        assert!(settings.keep_screen_awake_when_controlled);
        assert_eq!(settings.fps, Some(240));
        assert_eq!(settings.wheel_speed, 140);
        assert!(!settings.save_passwords);
        assert!(restored.desktop_preferences()?.id_receive_disabled);
        assert!(restored.desktop_preferences()?.lan_allowed);
        assert_eq!(settings.proxy.host, "proxy.example.test");
        assert!(
            serde_json::to_value(settings)?["proxy"]
                .get("password")
                .is_none()
        );
        assert!(
            restored
                .save_workspace_preferences(WorkspacePreferences {
                    wheel_speed: 1000,
                    ..WorkspacePreferences::default()
                })
                .is_err()
        );
        Ok(())
    }

    #[test]
    fn session_presets_are_separate_for_each_transport() -> Result<(), StoreError> {
        let store = Store::open_at(std::path::Path::new(":memory:"))?;
        let identity = HostPairing::enroll(&AccessCode::parse(b"Yr6kN5")?)?
            .identity()
            .to_string();
        store.save_session_preset(
            "id",
            &identity,
            SessionPreset {
                scale: Some(2),
                ..SessionPreset::default()
            },
        )?;
        assert!(store.session_preset("lan", &identity)?.is_none());
        assert_eq!(
            store
                .session_preset("id", &identity)?
                .and_then(|preset| preset.scale),
            Some(2)
        );
        store.clear_session_presets()?;
        assert!(store.session_preset("id", &identity)?.is_none());
        Ok(())
    }
}
