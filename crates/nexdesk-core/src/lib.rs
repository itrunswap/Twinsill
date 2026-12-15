#![forbid(unsafe_code)]

mod cursor;
mod target;
pub use cursor::CursorKind;

pub use target::{DEFAULT_LAN_PORT, DeviceId, LanEndpoint, TargetError, local_listener_ip};

#[derive(Clone, Copy, Debug, Eq, PartialEq, serde::Deserialize, serde::Serialize)]
#[serde(rename_all = "snake_case")]
pub enum TransportPreference {
    NativeUdp,
    #[serde(rename = "webrtc")]
    WebRtc,
}

/// Safe to expose inside an authenticated rejection. Never include display
/// names, host identities or OS error messages in a pre-approval response.
#[derive(Clone, Copy, Debug, Eq, PartialEq, serde::Deserialize, serde::Serialize)]
#[serde(rename_all = "snake_case")]
pub enum NativeVideoIssue {
    NoDisplay,
    ScreenRecordingDenied,
    SystemPicker,
    MacosVersion,
    SoftwareEncoding,
    Vp8,
    #[serde(other)]
    Unknown,
}

impl TransportPreference {
    pub const NATIVE_SUPPORTED: bool = cfg!(any(target_os = "windows", target_os = "macos"));
}

impl Default for TransportPreference {
    fn default() -> Self {
        if Self::NATIVE_SUPPORTED {
            Self::NativeUdp
        } else {
            Self::WebRtc
        }
    }
}

pub const CONTROL_PACKET_LIMIT: usize = 16 * 1024;

pub const PAIRING_HEADER: &str = "x-nexdesk-pairing";
pub const SCOPED_PAIRING_VERSION: u8 = 2;
