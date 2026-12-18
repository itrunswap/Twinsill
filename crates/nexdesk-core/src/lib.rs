#![forbid(unsafe_code)]

use std::net::{IpAddr, Ipv6Addr};

mod cursor;
mod mac_address;
pub use mac_address::MacAddress;
mod target;
pub use cursor::CursorKind;

pub use target::{
    DEFAULT_LAN_PORT, DeviceId, LanEndpoint, TargetError, local_ipv4, local_listener_ip,
};

/// Quota key only. Authentication and route binding still use the full address.
pub fn rate_limit_key(ip: IpAddr) -> IpAddr {
    match ip.to_canonical() {
        IpAddr::V4(ip) => IpAddr::V4(ip),
        IpAddr::V6(ip) => IpAddr::V6(Ipv6Addr::from(u128::from(ip) & (u128::MAX << 64))),
    }
}

#[test]
fn quota_keys_normalize_mapped_ipv4_and_group_ipv6_by_subnet() {
    for (ip, key) in [
        ("::ffff:192.0.2.4", "192.0.2.4"),
        ("192.0.2.5", "192.0.2.5"),
        ("2001:db8:1:2:3:4:5:6", "2001:db8:1:2::"),
        ("2001:db8:1:3::1", "2001:db8:1:3::"),
    ] {
        assert_eq!(
            rate_limit_key(ip.parse().unwrap()),
            key.parse::<IpAddr>().unwrap()
        );
    }
}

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
/// Only the authenticated Native Files stream may opt into this record size.
pub const NATIVE_FILE_BLOCK: usize = 64 * 1024;
pub const NATIVE_FILE_PACKET_LIMIT: usize = NATIVE_FILE_BLOCK + 4096;

pub const PAIRING_HEADER: &str = "x-nexdesk-pairing";
pub const SCOPED_PAIRING_VERSION: u8 = 2;

/// Both sides expire an unfinished pairing step on the same schedule.
pub const PAIRING_WINDOW: std::time::Duration = std::time::Duration::from_secs(90);
