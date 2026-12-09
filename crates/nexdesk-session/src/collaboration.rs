//! Bounded, versioned requests for desktop collaboration and file data channels.

use nexdesk_media::MediaStats;
use nexdesk_platform::{AudioStatus, DisplayMode};
use serde::{Deserialize, Serialize};

pub use crate::envelope::{decode, encode};
pub use nexdesk_media::{Codec, EncodingPreference, Quality, ResolutionLimit};

pub const TEXT_LIMIT: usize = 4096;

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
    pub const ALL: Self = Self(127);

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
        self.0 & (Self::FILE_READ.0 | Self::FILE_WRITE.0) != 0
    }
}

#[derive(Clone, Debug, Deserialize, Serialize)]
#[serde(tag = "kind", rename_all = "snake_case", deny_unknown_fields)]
pub enum Request {
    Quality {
        quality: Quality,
    },
    Diagnostics {
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        include_devices: bool,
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
    LockOnDisconnect {
        enabled: bool,
    },
    Clipboard {
        text: String,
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
    Changed,
    Busy,
    Expired,
    Disconnected,
    Storage,
}

pub fn valid_text(text: &str) -> bool {
    text.len() <= TEXT_LIMIT
        && !text
            .chars()
            .any(|c| c.is_control() && !matches!(c, '\t' | '\r' | '\n'))
}

#[cfg(test)]
mod tests {
    use super::*;
    use nexdesk_platform::{RemoteDevices, SystemInfo};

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
