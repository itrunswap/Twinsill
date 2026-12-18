//! Bounded, versioned requests for desktop collaboration and file data channels.

use base64::{Engine, engine::general_purpose::STANDARD};
use nexdesk_media::MediaStats;
use nexdesk_platform::{AudioStatus, ClipboardFormat, DisplayMode};
use serde::{Deserialize, Serialize};
use zeroize::Zeroizing;

pub use crate::envelope::{decode, encode};
pub use nexdesk_media::{Codec, EncodingPreference, Quality, ResolutionLimit};

pub const TEXT_LIMIT: usize = 4096;
/// Per authorized session. Each individual message still uses TEXT_LIMIT.
pub const CLIPBOARD_LIMIT: usize = 1024 * 1024;
pub const CLIPBOARD_PNG_LIMIT: usize = 8 * 1024 * 1024;
/// Raw byte counts. Five JSON envelopes of 12 KiB of base64 plus metadata
/// fit in the 64 KiB send window, each below the 16 KiB control packet cap.
pub const CLIPBOARD_PNG_CHUNK: usize = 9 * 1024;
pub const CLIPBOARD_PNG_WINDOW: usize = 5;

/// Session-scoped file consent is deliberately separate from Capabilities:
/// neither a video connection nor an inbox can grant directory management.
#[derive(Clone, Copy, Debug, Default, Eq, PartialEq, Deserialize, Serialize)]
#[serde(rename_all = "snake_case")]
#[repr(u32)]
pub enum QuickFiles {
    #[default]
    Off = 0,
    Receive = 1,
    Both = 3,
}

impl QuickFiles {
    pub fn limited(self, maximum: Self) -> Self {
        match (self, maximum) {
            (Self::Off, _) | (_, Self::Off) => Self::Off,
            (Self::Both, Self::Both) => Self::Both,
            _ => Self::Receive,
        }
    }
}

#[derive(Clone, Copy, Debug, Default, Eq, PartialEq, Serialize)]
#[serde(transparent)]
pub struct Capabilities(u32);

impl<'de> Deserialize<'de> for Capabilities {
    fn deserialize<D: serde::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        Self::from_bits(u32::deserialize(deserializer)?)
            .ok_or_else(|| serde::de::Error::custom("unknown desktop capability"))
    }
}

impl Capabilities {
    pub const fn bits(self) -> u32 {
        self.0
    }

    pub const AUDIO: Self = Self(1);
    pub const CLIPBOARD: Self = Self(2);
    pub const FILE_READ: Self = Self(4);
    pub const FILE_WRITE: Self = Self(8);
    pub const DISPLAY: Self = Self(16);
    pub const TEXT: Self = Self(32);
    pub const SHELL: Self = Self(64);
    /// Standalone, append-only delivery. Never combine with desktop or manager grants.
    pub const FILE_DROP: Self = Self(128);
    pub const ALL: Self = Self(255);

    pub fn is_file_request(self) -> bool {
        self == Self::FILE_DROP
            || (self.any_files() && Self::FILE_READ.with(Self::FILE_WRITE).includes(self))
    }

    pub fn from_bits(value: u32) -> Option<Self> {
        (value & !Self::ALL.0 == 0).then_some(Self(value))
    }

    pub fn intersection(self, other: Self) -> Self {
        Self(self.0 & other.0)
    }
    pub fn without(self, other: Self) -> Self {
        Self(self.0 & !other.0)
    }
    pub fn with(self, other: Self) -> Self {
        Self(self.0 | other.0)
    }
    pub fn includes(self, other: Self) -> bool {
        self.intersection(other) == other
    }
    pub fn any_files(self) -> bool {
        self.0 & (Self::FILE_READ.0 | Self::FILE_WRITE.0 | Self::FILE_DROP.0) != 0
    }
}

#[derive(Clone, Debug, Deserialize, Serialize)]
#[serde(tag = "kind", rename_all = "snake_case", deny_unknown_fields)]
pub enum Request {
    AskQuickFiles,
    WakeLan {
        mac: String,
    },
    Quality {
        quality: Quality,
    },
    Diagnostics {
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        include_devices: bool,
    },
    CreateVirtualDisplay {
        width: u32,
        height: u32,
        fps: u32,
        scale_percent: u32,
    },
    RemoveVirtualDisplay,
    SetPrivacyControl {
        feature: PrivacyFeature,
        enabled: bool,
    },
    SetLockOnDisconnect {
        enabled: bool,
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        only_if_unset: bool,
    },
    PowerAction {
        action: PowerAction,
    },
    ClipboardRead,
    ClipboardWrite {
        text: String,
    },
    /// Probe sends only a session-scoped revision and a byte count.
    ClipboardProbe,
    ClipboardFetch {
        version: u64,
        offset: usize,
    },
    ClipboardPush {
        version: u64,
        transfer: u64,
        offset: usize,
        text: String,
        finish: bool,
    },
    ClipboardMediaProbe,
    ClipboardTextProbe {
        version: u64,
    },
    ClipboardFiles {
        version: u64,
    },
    ClipboardPngFetch {
        version: u64,
        offset: usize,
    },
    ClipboardPngPush {
        version: u64,
        transfer: u64,
        offset: usize,
        data: String,
        finish: bool,
    },
    Text {
        generation: u64,
        text: String,
    },
    Modes {
        display: String,
    },
    Apply {
        display: String,
        mode: DisplayMode,
    },
    Confirm {
        token: u64,
    },
    Rollback {
        token: u64,
    },
}

impl Request {
    pub fn clipboard_png(&self) -> bool {
        matches!(
            self,
            Self::ClipboardPngFetch { .. } | Self::ClipboardPngPush { .. }
        )
    }

    pub fn clipboard_media(&self) -> bool {
        matches!(
            self,
            Self::ClipboardMediaProbe
                | Self::ClipboardTextProbe { .. }
                | Self::ClipboardFiles { .. }
        ) || self.clipboard_png()
    }
}

#[derive(Clone, Copy, Debug, Deserialize, Eq, PartialEq, Serialize)]
#[serde(rename_all = "snake_case")]
#[repr(u32)]
pub enum PrivacyFeature {
    PrivacyScreen = 1,
    BlockLocalInput = 2,
    LocalMute = 4,
}

#[derive(Clone, Copy, Debug, Deserialize, Eq, PartialEq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum PowerAction {
    Lock,
    Restart,
    Shutdown,
}

#[derive(Debug, Deserialize, Serialize)]
#[serde(tag = "kind", rename_all = "snake_case", deny_unknown_fields)]
pub enum Reply {
    Ok,
    Quality {
        quality: Quality,
    },
    Diagnostics {
        // Older controllers reject unknown fields on this tagged reply.
        // Extend the MediaStats object so they can still read the old fields.
        media: Box<MediaStats>,
        audio: AudioStatus,
    },
    PrivacyControl {
        active: u32,
    },
    LockOnDisconnect {
        enabled: bool,
    },
    Clipboard {
        text: String,
    },
    ClipboardState {
        version: u64,
        /// UTF-8 bytes, zero for no text, -1 for oversized or invalid text.
        size: i32,
    },
    ClipboardChunk {
        version: u64,
        text: String,
    },
    ClipboardMediaState {
        version: u64,
        format: ClipboardFormat,
        /// Text uses the existing UTF-8 count. PNG size is unknown (0)
        /// until explicitly read. Files and other formats never carry data.
        size: i32,
    },
    ClipboardPngChunk {
        version: u64,
        /// Total PNG byte count before base64 encoding.
        size: usize,
        data: String,
    },
    ClipboardFiles {
        version: u64,
        source: Vec<String>,
        items: Vec<String>,
    },
    Modes {
        display: String,
        current: DisplayMode,
        choices: Vec<DisplayMode>,
    },
    Preview {
        token: u64,
        display: String,
        mode: DisplayMode,
        expires_ms: u32,
    },
    Confirmed {
        display: String,
        mode: DisplayMode,
    },
    Restored {
        current: DisplayMode,
    },
}

#[derive(Clone, Copy, Debug, Deserialize, Eq, PartialEq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum Problem {
    Denied,
    Unsupported,
    Unavailable,
    Invalid,
    /// Returned only to peers using the opt-in PNG protocol.
    ImageLimit,
    ClipboardScope,
    ClipboardLimit,
    Changed,
    Busy,
    Expired,
    Disconnected,
    Storage,
}

pub fn valid_text(text: &str) -> bool {
    text.len() <= TEXT_LIMIT && valid_clipboard_text(text)
}

pub fn encode_png_chunk(bytes: &[u8]) -> String {
    STANDARD.encode(bytes)
}

pub fn decode_png_chunk(data: &str) -> Result<Zeroizing<Vec<u8>>, Problem> {
    if data.is_empty() || data.len() > CLIPBOARD_PNG_CHUNK / 3 * 4 {
        return Err(Problem::Invalid);
    }
    STANDARD
        .decode(data)
        .map(Zeroizing::new)
        .map_err(|_| Problem::Invalid)
}

pub fn valid_clipboard_text(text: &str) -> bool {
    text.len() <= CLIPBOARD_LIMIT
        && !text
            .chars()
            .any(|c| c.is_control() && !matches!(c, '\t' | '\r' | '\n'))
}

#[cfg(test)]
mod tests {
    use super::*;
    use nexdesk_platform::{RemoteDevices, SystemInfo};

    #[test]
    fn clipboard_png_windows_fit_the_channel_and_preserve_byte_offsets() {
        let data = encode_png_chunk(&vec![255; CLIPBOARD_PNG_CHUNK]);
        assert_eq!(decode_png_chunk(&data).unwrap().len(), CLIPBOARD_PNG_CHUNK);
        for invalid in ["", "!", "YQ", "a=a=", &format!("{data}AAAA")] {
            assert_eq!(decode_png_chunk(invalid), Err(Problem::Invalid));
        }
        let offset = CLIPBOARD_PNG_LIMIT - CLIPBOARD_PNG_CHUNK;
        let request = Request::ClipboardPngPush {
            version: u64::MAX,
            transfer: u64::MAX,
            offset,
            data: data.clone(),
            finish: false,
        };
        let reply = Ok::<_, Problem>(Reply::ClipboardPngChunk {
            version: u64::MAX,
            size: CLIPBOARD_PNG_LIMIT,
            data,
        });
        let sent = encode(u64::MAX, &request, vec![]).unwrap();
        let received = encode(u64::MAX, &reply, vec![]).unwrap();
        for packet in [&sent, &received] {
            assert!(packet.len() * CLIPBOARD_PNG_WINDOW <= 64 * 1024);
        }
        assert!(matches!(decode::<Request>(&sent),
            Some((u64::MAX, Request::ClipboardPngPush { offset: o, .. }, body)) if o == offset && body.is_empty()));
        for (format, name) in [
            (ClipboardFormat::Text, "text"),
            (ClipboardFormat::Png, "png"),
            (ClipboardFormat::Files, "files"),
            (ClipboardFormat::Other, "other"),
        ] {
            let state = Reply::ClipboardMediaState {
                version: 1,
                format,
                size: 0,
            };
            assert_eq!(
                serde_json::to_value(state).unwrap(),
                serde_json::json!({"kind":"clipboard_media_state","version":1,"format":name,"size":0})
            );
        }
    }

    #[test]
    fn power_actions_have_explicit_wire_values() {
        for (action, name) in [
            (PowerAction::Lock, "lock"),
            (PowerAction::Restart, "restart"),
            (PowerAction::Shutdown, "shutdown"),
        ] {
            let request = Request::PowerAction { action };
            assert_eq!(
                serde_json::to_value(&request).unwrap(),
                serde_json::json!({
                    "kind": "power_action", "action": name,
                })
            );
            let packet = encode(1, &request, Vec::new()).unwrap();
            assert!(matches!(decode::<Request>(&packet),
                Some((1, Request::PowerAction { action: sent }, body)) if sent == action && body.is_empty()));
        }
        assert!(
            serde_json::from_str::<Request>(r#"{"kind":"power_action","action":"other"}"#).is_err()
        );
    }

    #[test]
    fn plain_diagnostics_keep_the_legacy_request_shape() {
        #[derive(Deserialize)]
        #[serde(tag = "kind", rename_all = "snake_case", deny_unknown_fields)]
        enum LegacyRequest {
            Diagnostics,
        }

        let plain = Request::Diagnostics {
            include_devices: false,
        };
        let packet = encode(1, &plain, Vec::new()).unwrap();
        assert!(matches!(
            decode::<LegacyRequest>(&packet),
            Some((1, LegacyRequest::Diagnostics, _))
        ));
        let request: Request = serde_json::from_str(r#"{"kind":"diagnostics"}"#).unwrap();
        assert!(matches!(
            request,
            Request::Diagnostics {
                include_devices: false
            }
        ));
    }

    #[test]
    fn expanded_diagnostics_keep_the_reply_compatible_with_old_controllers() {
        #[derive(Deserialize)]
        #[serde(tag = "kind", rename_all = "snake_case", deny_unknown_fields)]
        enum LegacyReply {
            Diagnostics {
                media: LegacyStats,
                audio: AudioStatus,
            },
        }
        #[derive(Deserialize)]
        struct LegacyStats {
            video_frames: u32,
        }

        let reply = Reply::Diagnostics {
            media: Box::new(MediaStats {
                video_frames: 12,
                capture_backend: Some("DXGI Desktop Duplication".into()),
                hdr: Some(false),
                display_scale_percent: Some(125),
                system: Some(SystemInfo {
                    os: "Windows".into(),
                    ..SystemInfo::default()
                }),
                devices: Some(RemoteDevices {
                    speaker: Some("Speakers".into()),
                    ..RemoteDevices::default()
                }),
                ..MediaStats::default()
            }),
            audio: AudioStatus::default(),
        };
        let packet = encode(1, &reply, Vec::new()).unwrap();
        let (_, LegacyReply::Diagnostics { media, audio }, _) =
            decode::<LegacyReply>(&packet).unwrap();
        assert_eq!(media.video_frames, 12);
        assert!(!audio.available);

        let (_, Reply::Diagnostics { media, .. }, _) = decode::<Reply>(&packet).unwrap() else {
            panic!("expected a diagnostics reply");
        };
        assert_eq!(
            media.capture_backend.as_deref(),
            Some("DXGI Desktop Duplication")
        );
        assert_eq!(media.hdr, Some(false));
        assert_eq!(media.display_scale_percent, Some(125));
        assert_eq!(media.system.unwrap().os, "Windows");
        assert_eq!(media.devices.unwrap().speaker.as_deref(), Some("Speakers"));
    }

    #[test]
    fn legacy_diagnostics_leave_new_values_unknown() {
        let reply = serde_json::from_value::<Reply>(serde_json::json!({
            "kind": "diagnostics",
            "media": {"video_frames": 12},
            "audio": {"available": false, "frames": 0, "dropped": 0}
        }))
        .unwrap();
        let Reply::Diagnostics { media, .. } = reply else {
            panic!("expected a diagnostics reply");
        };
        assert!(media.system.is_none());
        assert!(media.devices.is_none());
        assert!(media.capture_backend.is_none());
        assert!(media.display_scale_percent.is_none());
        assert!(media.hdr.is_none());
        assert_eq!(media.video_frames, 12);
    }
}
