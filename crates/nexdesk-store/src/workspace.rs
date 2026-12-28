use std::net::IpAddr;

use nexdesk_core::TransportPreference;
use nexdesk_directory::DirectoryProxy;
use nexdesk_session::{pairing::HostIdentity, preferences::Quality};
use rusqlite::{Connection, OptionalExtension, Transaction, TransactionBehavior, params};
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
    // v1.0.2 echoes the entire workspace snapshot on save. Build capabilities
    // come only from the loaded core and must never become stored preferences.
    #[serde(rename = "supports_webrtc", skip_serializing)]
    _reported_webrtc: bool,
    pub theme_mode: WorkspaceThemeMode,
    pub device_cover_style: DeviceCoverStyle,
    pub assist_layout: AssistLayout,
    pub devices_layout: DevicesLayout,
    pub transport_engine: TransportPreference,
    /// New workspaces start in automatic mode. A legacy JSON record that
    /// specifies an engine must keep that choice on upgrade.
    #[serde(default)]
    pub transport_auto: bool,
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
    // Older Mac clients persisted map_modifiers=false even though that
    // preference was only exposed to controllers running Windows or Linux.
    pub map_windows_modifiers: bool,
    pub windows_command_key: String,
    pub windows_control_key: String,
    pub windows_option_key: String,
    pub windows_backspace_key: String,
    pub ignored_shortcuts: Vec<WorkspaceShortcut>,
    pub unicode_input: bool,
    pub remote_ime_mode: RemoteImeMode,
    pub wheel_speed: u16,
    pub invert_wheel: bool,
    pub swap_buttons: bool,
    pub save_passwords: bool,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub lock_remote_on_disconnect: bool,
    pub auto_virtual_display: bool,
    pub keep_screen_awake_when_controlled: bool,
    pub shortcuts: [Option<WorkspaceShortcut>; 5],
    pub proxy: WorkspaceProxy,
}

impl Default for WorkspacePreferences {
    fn default() -> Self {
        Self {
            _legacy_theme_preset: IgnoredAny,
            _reported_webrtc: false,
            theme_mode: WorkspaceThemeMode::default(),
            device_cover_style: Default::default(),
            assist_layout: Default::default(),
            devices_layout: Default::default(),
            transport_engine: TransportPreference::default(),
            transport_auto: true,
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
            map_modifiers: true,
            mac_ctrl_key: "command".into(),
            mac_meta_key: "control".into(),
            mac_alt_key: "option".into(),
            map_windows_modifiers: true,
            windows_command_key: "ctrl".into(),
            windows_control_key: "win".into(),
            windows_option_key: "alt".into(),
            windows_backspace_key: "backspace".into(),
            ignored_shortcuts: Vec::new(),
            unicode_input: true,
            remote_ime_mode: RemoteImeMode::Remote,
            wheel_speed: 100,
            invert_wheel: false,
            swap_buttons: false,
            save_passwords: true,
            lock_remote_on_disconnect: false,
            auto_virtual_display: false,
            keep_screen_awake_when_controlled: true,
            shortcuts: [None; 5],
            proxy: WorkspaceProxy::default(),
        }
    }
}

#[derive(Clone, Copy, Debug, Deserialize, Eq, PartialEq, Serialize)]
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

// Stored inside the quality object, whose older readers ignore metadata.
// It must never change the media wire format or be inferred from an ACK.
#[derive(Clone, Copy, Debug, Deserialize, Eq, PartialEq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum SessionQualityPreset {
    Automatic,
    Smooth,
    High,
    Ultra,
    Original,
}

#[derive(Clone, Copy, Debug, Deserialize, Eq, PartialEq, Serialize)]
pub struct SavedQuality {
    #[serde(flatten)]
    pub quality: Quality,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub selected_preset: Option<SessionQualityPreset>,
}

#[derive(Clone, Debug, Default, Deserialize, Serialize)]
#[serde(default, deny_unknown_fields)]
pub struct SessionPreset {
    pub fullscreen: Option<bool>,
    pub scale: Option<u8>,
    pub zoom_percent: Option<u16>,
    pub lift_shadows: Option<bool>,
    pub quality: Option<SavedQuality>,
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
                .is_none_or(|fps| matches!(fps, 0 | 30 | 60 | 120 | 144 | 160 | 240))
            && !(self.fps == Some(0) && self.fixed_fps)
            && self
                .bandwidth
                .is_none_or(|rate| matches!(rate, 0 | 1 | 3 | 5 | 10 | 20 | 30 | 40 | 50))
            && self.sharpness <= 300
            && [&self.mac_ctrl_key, &self.mac_meta_key, &self.mac_alt_key]
                .iter()
                .all(|key| matches!(key.as_str(), "command" | "control" | "option"))
            && [
                &self.windows_command_key,
                &self.windows_control_key,
                &self.windows_option_key,
            ]
            .iter()
            .all(|key| matches!(key.as_str(), "ctrl" | "win" | "alt"))
            && matches!(self.windows_backspace_key.as_str(), "backspace" | "delete")
            && (50..=200).contains(&self.wheel_speed)
            && self.ignored_shortcuts.len() <= 32
            && self
                .ignored_shortcuts
                .iter()
                .enumerate()
                .all(|(index, shortcut)| {
                    !self.ignored_shortcuts[..index].contains(shortcut)
                        && !self.shortcuts.contains(&Some(*shortcut))
                })
            && self
                .shortcuts
                .iter()
                .flatten()
                .chain(&self.ignored_shortcuts)
                .all(|shortcut| shortcut.key != 0 && (1..=15).contains(&shortcut.modifiers))
            && self.proxy.valid()
    }
}

// v1.0.2 rejects unknown fields in workspace_preferences. Keep the wire format
// flat, but commit these options separately so that a rollback can still read
// connection, authorization and proxy settings.
const KEYBOARD_FIELDS: [&str; 6] = [
    "map_windows_modifiers",
    "windows_command_key",
    "windows_control_key",
    "windows_option_key",
    "windows_backspace_key",
    "ignored_shortcuts",
];

fn write_workspace(
    write: &Transaction<'_>,
    settings: &WorkspacePreferences,
) -> Result<(), StoreError> {
    let mut main = serde_json::to_value(settings).map_err(|_| StoreError::Invalid)?;
    let fields = main.as_object_mut().ok_or(StoreError::Invalid)?;
    // The legacy reader denies unknown fields. A legacy client's write to
    // the main row also clears this sidecar, so a later manual choice wins.
    fields.remove("transport_auto");
    fields.remove("auto_virtual_display");
    // v1.0.2 rejects both auto and 120 FPS. Omitting the field gives that
    // client its 30 FPS default until a legacy save clears the override.
    let fps_override = settings.fps.filter(|fps| matches!(fps, 0 | 120));
    if fps_override.is_some() {
        fields.remove("fps");
    }
    let mut keyboard = serde_json::Map::new();
    for name in KEYBOARD_FIELDS {
        keyboard.insert(
            name.to_owned(),
            fields.remove(name).ok_or(StoreError::Invalid)?,
        );
    }
    write.execute(
        "INSERT INTO workspace_preferences VALUES (1,?1)
         ON CONFLICT(id) DO UPDATE SET json=excluded.json",
        [main.to_string()],
    )?;
    if settings.transport_auto {
        write.execute("INSERT INTO workspace_transport_policy VALUES (1)", [])?;
    }
    if settings.auto_virtual_display {
        write.execute("INSERT INTO workspace_auto_virtual_display VALUES (1)", [])?;
    }
    if let Some(fps) = fps_override {
        write.execute(
            "INSERT INTO video_fps_overrides VALUES ('workspace',?1)",
            [fps],
        )?;
    }
    write.execute(
        "INSERT INTO workspace_keyboard_preferences VALUES (1,?1)
         ON CONFLICT(id) DO UPDATE SET json=excluded.json",
        [serde_json::Value::Object(keyboard).to_string()],
    )?;
    Ok(())
}

// Early test builds wrote the extended JSON inline. Only migrate valid rows,
// and recheck after taking the write lock to avoid overwriting another save.
pub(super) fn split_inline_workspace_preferences(db: &Transaction<'_>) -> Result<(), StoreError> {
    let saved: Option<String> = db
        .query_row(
            "SELECT json FROM workspace_preferences WHERE id=1",
            [],
            |row| row.get(0),
        )
        .optional()?;
    let Some(saved) = saved else { return Ok(()) };
    let Ok(fields) = serde_json::from_str::<serde_json::Map<String, serde_json::Value>>(&saved)
    else {
        return Ok(());
    };
    if !KEYBOARD_FIELDS.iter().any(|key| fields.contains_key(*key))
        && !fields.contains_key("auto_virtual_display")
        && !fields.contains_key("transport_auto")
        && !matches!(
            fields.get("fps").and_then(serde_json::Value::as_u64),
            Some(0 | 120)
        )
    {
        return Ok(());
    }
    // Updating the main row clears its overrides. Merge existing sidecars
    // first, including the keyboard settings already split by previous builds.
    match Store::read_workspace(db) {
        Ok(settings) => write_workspace(db, &settings),
        Err(StoreError::Invalid) => Ok(()),
        Err(error) => Err(error),
    }
}

impl Store {
    // The viewer and receiver use the same persisted engine preference.
    pub fn transport_engine(&self) -> Result<TransportPreference, StoreError> {
        Ok(self.workspace_preferences()?.transport_engine)
    }

    pub fn workspace_preferences(&self) -> Result<WorkspacePreferences, StoreError> {
        Self::read_workspace(&self.db)
    }

    fn read_workspace(db: &Connection) -> Result<WorkspacePreferences, StoreError> {
        let saved = db
            .query_row(
                "SELECT w.json, k.json, EXISTS(SELECT 1 FROM workspace_transport_policy WHERE id=w.id),
                        (SELECT fps FROM video_fps_overrides WHERE scope='workspace'),
                        EXISTS(SELECT 1 FROM workspace_auto_virtual_display WHERE id=w.id)
                 FROM workspace_preferences w
                 LEFT JOIN workspace_keyboard_preferences k ON k.id=w.id WHERE w.id=1",
                [],
                |row| Ok((row.get::<_,String>(0)?, row.get::<_,Option<String>>(1)?,
                    row.get::<_,bool>(2)?, row.get::<_,Option<u16>>(3)?, row.get::<_,bool>(4)?)),
            )
            .optional()?;
        let Some((main, keyboard, automatic, fps_override, auto_display)) = saved else {
            return Ok(WorkspacePreferences::default());
        };
        let mut settings: WorkspacePreferences =
            serde_json::from_str(&main).map_err(|_| StoreError::Invalid)?;
        settings.transport_auto |= automatic;
        settings.auto_virtual_display |= auto_display;
        if settings.fps.is_none() {
            settings.fps = fps_override;
        }
        if let Some(keyboard) = keyboard {
            let extra: WorkspacePreferences =
                serde_json::from_str(&keyboard).map_err(|_| StoreError::Invalid)?;
            settings.map_windows_modifiers = extra.map_windows_modifiers;
            settings.windows_command_key = extra.windows_command_key;
            settings.windows_control_key = extra.windows_control_key;
            settings.windows_option_key = extra.windows_option_key;
            settings.windows_backspace_key = extra.windows_backspace_key;
            settings.ignored_shortcuts = extra.ignored_shortcuts;
            // A rolled-back client can rebind an action to an ignored key.
            // Its explicit action wins over a stale local-only rule.
            settings
                .ignored_shortcuts
                .retain(|shortcut| !settings.shortcuts.contains(&Some(*shortcut)));
        }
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
        write_workspace(&write, &settings)?;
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
            || preset.quality.is_some_and(|saved| {
                !saved.quality.valid() || (saved.quality.fps == 0 && saved.quality.fixed_fps)
            })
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
    fn legacy_workspace_echo_does_not_persist_core_capabilities() {
        let echoed = r#"{"supports_webrtc":true,"save_passwords":false}"#;
        let prefs: WorkspacePreferences = serde_json::from_str(echoed).unwrap();
        assert!(!prefs.save_passwords);
        assert!(
            serde_json::to_value(prefs)
                .unwrap()
                .get("supports_webrtc")
                .is_none()
        );
        for invalid in [r#"{"supports_webrtc":"yes"}"#, r#"{"future_key":true}"#] {
            assert!(serde_json::from_str::<WorkspacePreferences>(invalid).is_err());
        }
    }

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
        assert!(!preferences.auto_virtual_display);
        preferences.auto_virtual_display = true;
        preferences.lock_remote_on_disconnect = true;
        store.save_workspace_preferences(preferences)?;
        assert!(store.workspace_preferences()?.lock_remote_on_disconnect);
        assert!(store.workspace_preferences()?.auto_virtual_display);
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
        next.map_windows_modifiers = false;
        assert!(
            store
                .save_workspace_with_proxy(next, Some("new fixture"))
                .is_err()
        );
        assert_eq!(store.workspace_preferences()?.proxy.host, "proxy.test");
        assert!(store.workspace_preferences()?.map_windows_modifiers);
        assert_eq!(
            &**store.lock_credentials()?.read_secret(&account)?.unwrap(),
            b"old fixture"
        );
        Ok(())
    }

    #[test]
    fn automatic_transport_survives_restart_but_not_a_legacy_manual_save()
    -> Result<(), Box<dyn std::error::Error>> {
        let scratch = tempfile::tempdir()?;
        let store = Store::open_in(scratch.path())?;
        let mut saved = store.workspace_preferences()?;
        assert!(saved.transport_auto);
        store.save_workspace_preferences(saved.clone())?;
        let reopened = Store::open_in(scratch.path())?;
        assert!(reopened.workspace_preferences()?.transport_auto);
        let main: String = store.db.query_row(
            "SELECT json FROM workspace_preferences WHERE id=1",
            [],
            |row| row.get(0),
        )?;
        assert!(!main.contains("transport_auto"));
        let legacy: WorkspacePreferences = serde_json::from_str(&main)?;
        assert!(!legacy.transport_auto);
        store.db.execute(
            "UPDATE workspace_preferences SET json=?1",
            [r#"{"transport_engine":"webrtc"}"#],
        )?;
        let manual = reopened.workspace_preferences()?;
        assert!(!manual.transport_auto);
        assert_eq!(manual.transport_engine, TransportPreference::WebRtc);
        store.save_workspace_preferences(saved.clone())?;
        assert!(reopened.workspace_preferences()?.transport_auto);
        saved.transport_auto = false;
        store.save_workspace_preferences(saved)?;
        assert!(!reopened.workspace_preferences()?.transport_auto);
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
                transport_auto: false,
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
    fn keyboard_extension_roundtrips_without_breaking_v102_preferences()
    -> Result<(), Box<dyn std::error::Error>> {
        let scratch = tempfile::tempdir()?;
        let path = scratch.path().join("workspace.sqlite3");
        let store = Store::open_at(&path)?;
        let legacy = |store: &Store| -> Result<WorkspacePreferences, Box<dyn std::error::Error>> {
            let raw: String = store.db.query_row(
                "SELECT json FROM workspace_preferences WHERE id=1",
                [],
                |row| row.get(0),
            )?;
            let fields: serde_json::Value = serde_json::from_str(&raw)?;
            for field in KEYBOARD_FIELDS {
                assert!(
                    fields.get(field).is_none(),
                    "{field} leaked into the legacy row"
                );
            }
            Ok(serde_json::from_str(&raw)?)
        };
        let ignore = WorkspaceShortcut {
            key: 118,
            modifiers: 8,
        };
        let settings = WorkspacePreferences {
            map_modifiers: false,
            map_windows_modifiers: false,
            windows_command_key: "win".into(),
            windows_control_key: "alt".into(),
            windows_option_key: "ctrl".into(),
            windows_backspace_key: "delete".into(),
            ignored_shortcuts: vec![ignore],
            proxy: WorkspaceProxy {
                username: "windows_proxy".into(),
                ..Default::default()
            },
            ..Default::default()
        };
        let wire = serde_json::to_value(&settings)?;
        store.save_workspace_preferences(settings)?;
        let old = legacy(&store)?;
        assert!(!old.map_modifiers);
        assert_eq!(old.proxy.username, "windows_proxy");
        assert!(old.map_windows_modifiers && old.ignored_shortcuts.is_empty());
        drop(store);
        let reopened = Store::open_at(&path)?;
        assert_eq!(
            serde_json::to_value(reopened.workspace_preferences()?)?,
            wire
        );
        let side: String = reopened.db.query_row(
            "SELECT json FROM workspace_keyboard_preferences WHERE id=1",
            [],
            |row| row.get(0),
        )?;
        let side: serde_json::Value = serde_json::from_str(&side)?;
        assert_eq!(
            side.as_object().map(|obj| obj.len()),
            Some(KEYBOARD_FIELDS.len())
        );
        assert!(side.get("proxy").is_none());

        // An older binary only knows about the original row.
        let mut old_json = serde_json::to_value(&old)?;
        for key in KEYBOARD_FIELDS {
            if let Some(obj) = old_json.as_object_mut() {
                obj.remove(key);
            }
        }
        old_json["shortcuts"][0] = serde_json::to_value(ignore)?;
        reopened.db.execute(
            "UPDATE workspace_preferences SET json=?1",
            [old_json.to_string()],
        )?;
        let upgraded = reopened.workspace_preferences()?;
        assert_eq!(upgraded.shortcuts[0], Some(ignore));
        assert!(upgraded.ignored_shortcuts.is_empty());
        assert_eq!(upgraded.windows_backspace_key, "delete");

        reopened.save_workspace_preferences(WorkspacePreferences::default())?;
        legacy(&reopened)?;
        drop(reopened);
        let restored = Store::open_at(&path)?.workspace_preferences()?;
        assert_eq!(
            serde_json::to_value(restored)?,
            serde_json::to_value(WorkspacePreferences::default())?
        );
        Ok(())
    }

    #[test]
    fn inline_keyboard_settings_are_split_on_open_before_a_rollback()
    -> Result<(), Box<dyn std::error::Error>> {
        let scratch = tempfile::tempdir()?;
        let path = scratch.path().join("workspace.sqlite3");
        let store = Store::open_at(&path)?;
        store.db.execute_batch(
            r#"PRAGMA user_version=0;
               DROP TABLE workspace_keyboard_preferences;
               INSERT INTO workspace_preferences VALUES (1,
               '{"map_modifiers":false,"windows_command_key":"win","ignored_shortcuts":[{"key":86,"modifiers":8}]}');"#,
        )?;
        drop(store);
        let upgraded = Store::open_at(&path)?;
        let settings = upgraded.workspace_preferences()?;
        assert!(!settings.map_modifiers);
        assert_eq!(settings.windows_command_key, "win");
        assert_eq!(
            settings.ignored_shortcuts,
            [WorkspaceShortcut {
                key: 86,
                modifiers: 8
            }]
        );
        let raw: String = upgraded.db.query_row(
            "SELECT json FROM workspace_preferences WHERE id=1",
            [],
            |row| row.get(0),
        )?;
        assert!(!raw.contains("windows_command_key") && !raw.contains("ignored_shortcuts"));
        Ok(())
    }

    #[test]
    fn keyboard_settings_preserve_opt_out_and_reject_invalid_combinations()
    -> Result<(), Box<dyn std::error::Error>> {
        let mut settings: WorkspacePreferences =
            serde_json::from_str(r#"{"map_modifiers":false}"#)?;
        assert!(!settings.map_modifiers);
        assert!(settings.map_windows_modifiers);
        assert_eq!(settings.windows_command_key, "ctrl");
        assert_eq!(settings.windows_control_key, "win");
        assert_eq!(settings.windows_option_key, "alt");
        assert_eq!(settings.windows_backspace_key, "backspace");
        let ignore = WorkspaceShortcut {
            key: 118,
            modifiers: 8,
        };
        settings.ignored_shortcuts.push(ignore);
        settings.windows_backspace_key = "delete".into();
        settings.windows_control_key = "ctrl".into();
        let scratch = tempfile::tempdir()?;
        let path = scratch.path().join("workspace.sqlite3");
        Store::open_at(&path)?.save_workspace_preferences(settings)?;
        let mut restored = Store::open_at(&path)?.workspace_preferences()?;
        assert!(!restored.map_modifiers);
        assert_eq!(restored.windows_backspace_key, "delete");
        assert_eq!(restored.windows_control_key, "ctrl");
        assert_eq!(restored.ignored_shortcuts, [ignore]);
        restored.ignored_shortcuts.push(ignore);
        assert!(!restored.valid());
        restored.ignored_shortcuts.pop();
        restored.shortcuts[0] = Some(ignore);
        assert!(!restored.valid());
        restored.shortcuts[0] = None;
        restored.ignored_shortcuts[0].modifiers = 0;
        assert!(!restored.valid());
        restored.ignored_shortcuts.clear();
        restored.windows_backspace_key = "alt".into();
        assert!(!restored.valid());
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
        assert!(legacy.map_modifiers);
        assert_eq!(legacy.mac_ctrl_key, "command");
        assert_eq!(legacy.mac_meta_key, "control");
        assert_eq!(legacy.mac_alt_key, "option");
        assert!(legacy.keep_screen_awake_when_controlled);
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
            keep_screen_awake_when_controlled: false,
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
        assert!(!settings.keep_screen_awake_when_controlled);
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

    // Freeze the v1.0.2 field set independently of the current preferences.
    #[derive(Default, Deserialize)]
    #[serde(default, deny_unknown_fields)]
    struct V102Preferences {
        theme_preset: IgnoredAny,
        theme_mode: IgnoredAny,
        device_cover_style: IgnoredAny,
        assist_layout: IgnoredAny,
        devices_layout: IgnoredAny,
        transport_engine: IgnoredAny,
        session_window_chrome: IgnoredAny,
        multi_tab_window: IgnoredAny,
        tab_show_device_code: IgnoredAny,
        prevent_sleep: IgnoredAny,
        auto_open_download_dir: IgnoredAny,
        show_host_file_transfer_notice: IgnoredAny,
        fullscreen: IgnoredAny,
        remember_presets: IgnoredAny,
        quality: IgnoredAny,
        actual_pixels: IgnoredAny,
        fps: Option<u16>,
        match_local_resolution: IgnoredAny,
        low_latency: IgnoredAny,
        chroma_444: IgnoredAny,
        play_sound: IgnoredAny,
        clipboard: IgnoredAny,
        scale_cursor: IgnoredAny,
        fixed_fps: IgnoredAny,
        vsync: IgnoredAny,
        accelerated_rendering: IgnoredAny,
        hardware_decode: IgnoredAny,
        bandwidth: IgnoredAny,
        sharpness: IgnoredAny,
        forward_shortcuts: IgnoredAny,
        map_modifiers: IgnoredAny,
        mac_ctrl_key: IgnoredAny,
        mac_meta_key: IgnoredAny,
        mac_alt_key: IgnoredAny,
        unicode_input: IgnoredAny,
        remote_ime_mode: IgnoredAny,
        wheel_speed: IgnoredAny,
        invert_wheel: IgnoredAny,
        swap_buttons: IgnoredAny,
        save_passwords: IgnoredAny,
        lock_remote_on_disconnect: IgnoredAny,
        keep_screen_awake_when_controlled: IgnoredAny,
        shortcuts: IgnoredAny,
        proxy: IgnoredAny,
    }

    #[test]
    fn display_preferences_survive_reopen_and_yield_to_legacy_writes()
    -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempfile::tempdir()?;
        Store::open_in(dir.path())?.save_workspace_preferences(WorkspacePreferences {
            fps: Some(120),
            fixed_fps: true,
            auto_virtual_display: true,
            ..Default::default()
        })?;
        let store = Store::open_in(dir.path())?;
        let current = store.workspace_preferences()?;
        assert_eq!(current.fps, Some(120));
        assert!(current.auto_virtual_display && current.fixed_fps);
        let raw: String = store.db.query_row(
            "SELECT json FROM workspace_preferences WHERE id=1",
            [],
            |row| row.get(0),
        )?;
        let fields: serde_json::Value = serde_json::from_str(&raw)?;
        assert!(fields.get("auto_virtual_display").is_none());
        assert!(fields.get("fps").is_none());
        let legacy: V102Preferences = serde_json::from_str(&raw)?;
        assert_eq!(legacy.fps.unwrap_or(30), 30);
        store
            .db
            .execute(r#"UPDATE workspace_preferences SET json='{"fps":60}'"#, [])?;
        let restored = store.workspace_preferences()?;
        assert_eq!(restored.fps, Some(60));
        assert!(!restored.auto_virtual_display);
        Ok(())
    }

    #[test]
    fn inline_virtual_display_migration_preserves_existing_overrides()
    -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempfile::tempdir()?;
        let store = Store::open_in(dir.path())?;
        store.save_workspace_preferences(WorkspacePreferences {
            windows_command_key: "win".into(),
            ..Default::default()
        })?;
        store.save_desktop_preferences(DesktopPreferences::default())?;
        store.db.execute_batch(
            r#"PRAGMA user_version=5;
               UPDATE workspace_preferences SET json='{"auto_virtual_display":true}';
               DROP TRIGGER clear_workspace_display_on_update;
               DROP TRIGGER clear_workspace_display_on_insert;
               DROP TABLE workspace_auto_virtual_display;
               INSERT INTO workspace_transport_policy VALUES (1);
               DROP TABLE video_fps_overrides;
               CREATE TABLE video_fps_overrides (
                 scope TEXT PRIMARY KEY CHECK (scope IN ('desktop','workspace')),
                 fps INTEGER NOT NULL CHECK (fps=0 OR (scope='desktop' AND fps BETWEEN 61 AND 240))
               );
               INSERT INTO video_fps_overrides VALUES ('workspace',0),('desktop',160);"#,
        )?;
        drop(store);
        for fps in [0, 120] {
            let upgraded = Store::open_in(dir.path())?;
            let settings = upgraded.workspace_preferences()?;
            assert!(settings.auto_virtual_display && settings.transport_auto);
            assert_eq!(settings.windows_command_key, "win");
            assert_eq!(settings.fps, Some(fps));
            assert_eq!(upgraded.desktop_preferences()?.fps, 160);
            let raw: String = upgraded.db.query_row(
                "SELECT json FROM workspace_preferences WHERE id=1",
                [],
                |row| row.get(0),
            )?;
            assert!(serde_json::from_str::<V102Preferences>(&raw)?.fps.is_none());
            if fps == 0 {
                upgraded.save_workspace_preferences(WorkspacePreferences {
                    fps: Some(120),
                    ..settings
                })?;
                // Re-running the migration must preserve the new sidecars too.
                upgraded.db.pragma_update(None, "user_version", 5)?;
            }
        }
        Ok(())
    }

    #[test]
    fn auto_fps_is_separate_from_receiver_fps_and_safe_for_legacy_readers()
    -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempfile::tempdir()?;
        let store = Store::open_in(dir.path())?;
        for rate in [30, 60, 120, 144, 160, 240, 0] {
            store.save_workspace_preferences(WorkspacePreferences {
                fps: Some(rate),
                transport_auto: true,
                ..WorkspacePreferences::default()
            })?;
            let receiver_rate = if rate == 0 { 160 } else { 0 };
            store.save_desktop_preferences(DesktopPreferences {
                fps: receiver_rate,
                ..DesktopPreferences::default()
            })?;
            let reopened = Store::open_in(dir.path())?;
            let preferences = reopened.workspace_preferences()?;
            assert!(preferences.transport_auto);
            assert_eq!(preferences.fps, Some(rate));
            assert_eq!(reopened.desktop_preferences()?.fps, receiver_rate);
            let (json, receiver): (String, u16) = reopened.db.query_row(
                "SELECT w.json, d.fps FROM workspace_preferences w
                 JOIN desktop_preferences d USING (id)",
                [],
                |row| Ok((row.get(0)?, row.get(1)?)),
            )?;
            let old: V102Preferences = serde_json::from_str(&json)?;
            assert_eq!(old.fps, (!matches!(rate, 0 | 120)).then_some(rate));
            assert_eq!(receiver, 30);
        }
        for (fps, fixed_fps) in [(0, true), (360, false)] {
            assert!(
                store
                    .save_workspace_preferences(WorkspacePreferences {
                        fps: Some(fps),
                        fixed_fps,
                        ..WorkspacePreferences::default()
                    })
                    .is_err()
            );
        }
        store.db.execute(
            r#"UPDATE workspace_preferences SET json='{"fps":60,"fixed_fps":true}'"#,
            [],
        )?;
        store
            .db
            .execute("UPDATE desktop_preferences SET fps=24", [])?;
        let restored = store.workspace_preferences()?;
        assert_eq!(restored.fps, Some(60));
        assert!(restored.fixed_fps);
        assert_eq!(store.desktop_preferences()?.fps, 24);
        Ok(())
    }

    #[test]
    fn selected_quality_survives_override_and_is_ignored_by_legacy_media()
    -> Result<(), Box<dyn std::error::Error>> {
        let store = Store::open_at(std::path::Path::new(":memory:"))?;
        let id = HostPairing::enroll(&AccessCode::parse(b"Yr6kN5")?)?
            .identity()
            .to_string();
        let preset: SessionPreset = serde_json::from_str(
            r#"{"quality":{"selected_preset":"high","preset":"auto","resolution":"full_hd","fps":0,"max_mbps":20}}"#,
        )?;
        store.save_session_preset("lan", &id, preset)?;
        let saved = store.session_preset("lan", &id)?.unwrap().quality.unwrap();
        assert_eq!(saved.selected_preset, Some(SessionQualityPreset::High));
        let legacy: Quality = serde_json::from_value(serde_json::to_value(saved)?)?;
        assert_eq!(legacy.fps, 0);
        assert_eq!(legacy.max_mbps, Some(20));
        let migrated: SavedQuality = serde_json::from_value(serde_json::to_value(legacy)?)?;
        assert_eq!(migrated.selected_preset, None);
        assert_eq!(migrated.quality, legacy);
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
