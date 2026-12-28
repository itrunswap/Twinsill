//! Versioned Protobuf messages for the authenticated native control channel.

use nexdesk_core::CONTROL_PACKET_LIMIT;
use prost::{Enumeration, Message, Oneof};
use serde::{Deserialize, Serialize};

const VERSION: u32 = 2;
pub const MAX_DESKTOP_DIMENSION: u32 = 16_384;
pub const LEGACY_DESKTOP_DIMENSION: u32 = 4096;
/// Stop sending or injecting input after four missed 750 ms heartbeats.
pub const INPUT_SILENCE: std::time::Duration = std::time::Duration::from_secs(3);
/// Keep the authenticated media transport alive through a transient interruption.
pub const RECOVERY_GRACE: std::time::Duration = std::time::Duration::from_secs(14);
/// Lifetime of a disconnected desktop's single-use resume token.
pub const RESUME_TIME: std::time::Duration = std::time::Duration::from_secs(20);

#[derive(Clone, Copy, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Grant {
    View,
    Control,
}

#[derive(Clone, PartialEq, Message)]
struct Packet {
    #[prost(uint32, tag = "1")]
    version: u32,
    #[prost(oneof = "ControlMessage", tags = "2, 3, 4")]
    message: Option<ControlMessage>,
}

#[derive(Clone, PartialEq, Oneof)]
pub enum ControlMessage {
    #[prost(message, tag = "2")]
    Action(Action),
    #[prost(message, tag = "3")]
    State(DesktopState),
    #[prost(enumeration = "EndReason", tag = "4")]
    End(i32),
}

#[derive(Clone, PartialEq, Message, Serialize, Deserialize)]
pub struct Action {
    #[prost(enumeration = "ActionKind", tag = "1")]
    pub kind: i32,
    #[prost(uint64, tag = "2")]
    pub generation: u64,
    #[prost(sint32, tag = "3")]
    pub x: i32,
    #[prost(sint32, tag = "4")]
    pub y: i32,
    #[prost(uint32, tag = "5")]
    pub code: u32,
    #[prost(bool, tag = "6")]
    pub down: bool,
    #[prost(string, tag = "7")]
    pub display: String,
    /// A heartbeat may request video for this session. Older peers omit or ignore it.
    #[prost(bool, optional, tag = "8")]
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub video_visible: Option<bool>,
    /// Present only between peers which negotiated the separate pointer stream.
    #[prost(message, optional, tag = "9")]
    #[serde(skip)]
    pub pointer: Option<PointerOrder>,
}

#[derive(Clone, Copy, PartialEq, Message)]
pub struct PointerOrder {
    #[prost(uint64, tag = "1")]
    pub sequence: u64,
    /// Sequence of the last action committed to the ordered stream.
    #[prost(uint64, tag = "2")]
    pub after: u64,
    /// Normalized x/y for a wheel event even if its preceding move was lost.
    #[prost(fixed32, optional, tag = "3")]
    pub wheel_position: Option<u32>,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq, Enumeration)]
#[repr(i32)]
pub enum ActionKind {
    Unspecified = 0,
    Move = 1,
    Button = 2,
    Wheel = 3,
    Key = 4,
    Release = 5,
    Select = 6,
    Close = 7,
    Heartbeat = 8,
}

#[derive(Clone, PartialEq, Message, Serialize)]
pub struct DesktopState {
    #[prost(uint64, tag = "1")]
    pub generation: u64,
    #[prost(bool, tag = "2")]
    pub can_input: bool,
    #[prost(string, tag = "3")]
    pub selected: String,
    #[prost(message, repeated, tag = "4")]
    pub displays: Vec<Display>,
    #[prost(uint32, tag = "5")]
    pub width: u32,
    #[prost(uint32, tag = "6")]
    pub height: u32,
    #[prost(string, tag = "7")]
    pub notice: String,
    #[prost(string, tag = "8")]
    pub os: String,
    #[prost(string, tag = "9")]
    pub app_version: String,
    /// Cursor overlay for opted-in controllers. Hidden suppresses a duplicate
    /// pointer in embedded video. TemporarilyHidden permits a local pointer on motion.
    #[prost(uint32, optional, tag = "10")]
    #[serde(skip_serializing_if = "Option::is_none")]
    pub cursor_kind: Option<u32>,
    /// Reported when the host can verify which encoding path produced video.
    #[prost(bool, optional, tag = "11")]
    #[serde(skip_serializing_if = "Option::is_none")]
    pub hardware_encoding: Option<bool>,
    #[prost(bool, optional, tag = "12")]
    #[serde(skip_serializing_if = "Option::is_none")]
    pub capture_zero_copy: Option<bool>,
    /// Parsed from the H.264 bitstream rather than the driver's requested profile.
    #[prost(uint32, optional, tag = "13")]
    #[serde(skip_serializing_if = "Option::is_none")]
    pub h264_profile_idc: Option<u32>,
    /// Present only on hosts that understand the session security RPCs.
    #[prost(message, optional, boxed, tag = "14")]
    #[serde(skip_serializing_if = "Option::is_none")]
    pub security: Option<Box<SessionSecurity>>,
    /// Display name for the host OS, independent of diagnostics and media.
    #[prost(string, optional, tag = "15")]
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub host_os: Option<String>,
    /// Host computer name for display in recent devices and active sessions.
    #[prost(string, optional, tag = "16")]
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub host_name: Option<String>,
    /// Hosts that track the active display report the effective capture cap
    /// separately from both the user's request and measured decode FPS.
    #[prost(message, optional, tag = "17")]
    #[serde(skip_serializing_if = "Option::is_none")]
    pub display_rate: Option<DisplayRate>,
}

#[derive(Clone, Copy, PartialEq, Message, Serialize)]
pub struct DisplayRate {
    #[prost(uint32, tag = "1")]
    pub requested: u32,
    #[prost(uint32, tag = "2")]
    pub effective: u32,
    #[prost(enumeration = "DisplayRateCapReason", optional, tag = "3")]
    #[serde(
        skip_serializing_if = "Option::is_none",
        serialize_with = "serialize_rate_cap"
    )]
    pub cap_reason: Option<i32>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Enumeration, Serialize)]
#[serde(rename_all = "snake_case")]
#[repr(i32)]
pub enum DisplayRateCapReason {
    None = 0,
    MonitorRefresh = 1,
    LowPowerMode = 2,
    BandwidthLimit = 3,
    PlatformLimit = 4,
    UnknownRefresh = 5,
}

fn serialize_rate_cap<S: serde::Serializer>(
    value: &Option<i32>,
    serializer: S,
) -> Result<S::Ok, S::Error> {
    value
        .and_then(|v| DisplayRateCapReason::try_from(v).ok())
        .serialize(serializer)
}

#[derive(Clone, PartialEq, Message, Serialize)]
pub struct SessionSecurity {
    /// None is an unset policy. Some(false) preserves an explicit opt-out
    /// across presentation changes in the same authenticated session.
    #[prost(bool, optional, tag = "1")]
    #[serde(skip_serializing_if = "Option::is_none")]
    pub lock_on_disconnect: Option<bool>,
    /// Opt-in before sending a power RPC. Older hosts reject unknown requests.
    #[prost(bool, optional, tag = "2")]
    #[serde(skip_serializing_if = "Option::is_none")]
    pub power_actions: Option<bool>,
    /// Absence requires the original one-shot clipboard requests. Unknown
    /// request kinds close the collaboration channel on older agents.
    #[prost(bool, optional, tag = "3")]
    #[serde(skip_serializing_if = "Option::is_none")]
    pub clipboard_sync: Option<bool>,
    /// Independent opt-in for format probes and bounded PNG transfers. A
    /// text-only agent closes the channel on an unrecognized request kind.
    #[prost(bool, optional, tag = "4")]
    #[serde(skip_serializing_if = "Option::is_none")]
    pub clipboard_media: Option<bool>,
    /// Allows an explicit, version-checked request for an image's plain text.
    #[prost(bool, optional, tag = "5")]
    #[serde(skip_serializing_if = "Option::is_none")]
    pub clipboard_text_variant: Option<bool>,
    /// V1, separate from directory management. 0 = available but not
    /// granted, 1 = inbox only, 3 = inbox and this session's copied items.
    #[prost(uint32, optional, tag = "6")]
    #[serde(skip_serializing_if = "Option::is_none")]
    pub quick_files: Option<u32>,
    /// An absent bit forbids sending the RPC, including to legacy peers.
    #[prost(uint32, optional, tag = "7")]
    #[serde(skip_serializing_if = "Option::is_none")]
    pub privacy_capabilities: Option<u32>,
    #[prost(uint32, optional, tag = "8")]
    #[serde(skip_serializing_if = "Option::is_none")]
    pub privacy_active: Option<u32>,
    #[prost(bool, optional, tag = "9")]
    #[serde(skip_serializing_if = "Option::is_none")]
    pub virtual_display_supported: Option<bool>,
    #[prost(string, optional, tag = "10")]
    #[serde(skip_serializing_if = "Option::is_none")]
    pub virtual_display_active: Option<String>,
    /// A stable driver label or failure reason, independent of the capability bit.
    #[prost(enumeration = "VirtualDisplayState", optional, tag = "11")]
    #[serde(
        skip_serializing_if = "Option::is_none",
        serialize_with = "serialize_display_state"
    )]
    pub virtual_display_status: Option<i32>,
    #[prost(bool, optional, tag = "12")]
    #[serde(skip_serializing_if = "Option::is_none")]
    pub wol_relay: Option<bool>,
    #[prost(string, optional, tag = "13")]
    #[serde(skip_serializing_if = "Option::is_none")]
    pub mac_address: Option<String>,
    /// Legacy hosts reject additional fields on the Modes request.
    #[prost(bool, optional, tag = "14")]
    #[serde(skip_serializing_if = "Option::is_none")]
    pub display_mode_hint: Option<bool>,
    /// Explanations only. The capability bits remain authoritative for RPCs.
    #[prost(enumeration = "PrivacyAvailabilityReason", optional, tag = "15")]
    #[serde(
        skip_serializing_if = "Option::is_none",
        serialize_with = "serialize_privacy_reason"
    )]
    pub privacy_screen_reason: Option<i32>,
    #[prost(enumeration = "PrivacyAvailabilityReason", optional, tag = "16")]
    #[serde(
        skip_serializing_if = "Option::is_none",
        serialize_with = "serialize_privacy_reason"
    )]
    pub local_mute_reason: Option<i32>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Enumeration, Serialize)]
#[serde(rename_all = "snake_case")]
#[repr(i32)]
pub enum PrivacyAvailabilityReason {
    Unsupported = 0,
    DeniedByHost = 1,
    EscapedLocally = 2,
    CaptureUnfiltered = 3,
    Available = 4,
}

fn serialize_privacy_reason<S: serde::Serializer>(
    value: &Option<i32>,
    serializer: S,
) -> Result<S::Ok, S::Error> {
    value
        .and_then(|v| PrivacyAvailabilityReason::try_from(v).ok())
        .serialize(serializer)
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Enumeration, Serialize)]
#[serde(rename_all = "snake_case")]
#[repr(i32)]
pub enum VirtualDisplayState {
    Unsupported = 0,
    Checking = 1,
    Denied = 2,
    MissingDriver = 3,
    #[serde(rename = "CGVirtualDisplay")]
    MacOs = 4,
    #[serde(rename = "VDD")]
    Vdd = 5,
    #[serde(rename = "Parsec VDD")]
    Parsec = 6,
}

fn serialize_display_state<S: serde::Serializer>(
    value: &Option<i32>,
    serializer: S,
) -> Result<S::Ok, S::Error> {
    value
        .and_then(|v| VirtualDisplayState::try_from(v).ok())
        .serialize(serializer)
}

#[derive(Clone, PartialEq, Message, Serialize)]
pub struct Display {
    #[prost(string, tag = "1")]
    pub id: String,
    #[prost(string, tag = "2")]
    pub label: String,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq, Enumeration)]
#[repr(i32)]
pub enum EndReason {
    Closed = 0,
    Revoked = 1,
    CaptureUnavailable = 2,
    Protocol = 3,
}

impl ControlMessage {
    pub fn pack(self) -> Vec<u8> {
        Packet {
            version: VERSION,
            message: Some(self),
        }
        .encode_to_vec()
    }

    pub fn unpack(bytes: &[u8]) -> Option<Self> {
        if !(1..=CONTROL_PACKET_LIMIT).contains(&bytes.len()) {
            return None;
        }
        let packet = Packet::decode(bytes).ok()?;
        if packet.version != VERSION {
            return None;
        }
        let message = packet.message?;
        match &message {
            Self::Action(action) if action.valid() => Some(message),
            Self::State(state) if state.valid() => Some(message),
            Self::End(reason) if EndReason::try_from(*reason).is_ok() => Some(message),
            _ => None,
        }
    }
}

impl Action {
    pub fn simple(kind: ActionKind) -> Self {
        Self {
            kind: kind as i32,
            ..Self::default()
        }
    }

    pub fn heartbeat(video_visible: bool) -> Self {
        Self {
            video_visible: Some(video_visible),
            ..Self::simple(ActionKind::Heartbeat)
        }
    }

    pub fn valid(&self) -> bool {
        match self.kind() {
            ActionKind::Move => (0..=65535).contains(&self.x) && (0..=65535).contains(&self.y),
            ActionKind::Button => {
                (1..=5).contains(&self.code)
                    && (0..=65535).contains(&self.x)
                    && (0..=65535).contains(&self.y)
            }
            ActionKind::Wheel => {
                (-1200..=1200).contains(&self.x) && (-1200..=1200).contains(&self.y)
            }
            ActionKind::Key => (0x0007_0004..=0x0007_00e7).contains(&self.code),
            ActionKind::Select => !self.display.is_empty() && self.display.len() <= 64,
            ActionKind::Release | ActionKind::Close | ActionKind::Heartbeat => true,
            ActionKind::Unspecified => false,
        }
    }
}

impl DesktopState {
    fn valid(&self) -> bool {
        self.selected.len() <= 64
            && self
                .security
                .as_ref()
                .and_then(|s| s.virtual_display_active.as_ref())
                .is_none_or(|id| !id.is_empty() && id.len() <= 64)
            && self
                .security
                .as_ref()
                .and_then(|s| s.mac_address.as_ref())
                .is_none_or(|mac| mac.parse::<nexdesk_core::MacAddress>().is_ok())
            && self.notice.len() <= 96
            && self.os.len() <= 24
            && self.host_os.as_ref().is_none_or(|os| os.len() <= 24)
            && self.host_name.as_ref().is_none_or(|name| {
                name.chars().count() <= 64 && !name.chars().any(char::is_control)
            })
            && self.app_version.len() <= 48
            && self.displays.len() <= 32
            && self.width <= MAX_DESKTOP_DIMENSION
            && self.height <= MAX_DESKTOP_DIMENSION
            && self.displays.iter().all(|display| {
                !display.id.is_empty() && display.id.len() <= 64 && display.label.len() <= 100
            })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn cursor_is_optional_and_unknown_shapes_remain_compatible() {
        use nexdesk_core::CursorKind;
        #[derive(Clone, PartialEq, Message)]
        struct OldState {
            #[prost(uint64, tag = "1")]
            generation: u64,
        }
        let old = OldState { generation: 7 };
        let mut state = DesktopState::decode(old.encode_to_vec().as_slice()).unwrap();
        assert_eq!(state.cursor_kind, None);
        assert_eq!(state.hardware_encoding, None);
        assert_eq!(state.capture_zero_copy, None);
        assert_eq!(state.h264_profile_idc, None);
        assert_eq!(state.security, None);
        assert_eq!(state.display_rate, None);
        state.display_rate = Some(DisplayRate {
            requested: 120,
            effective: 60,
            cap_reason: Some(DisplayRateCapReason::LowPowerMode as i32),
        });
        for lock_on_disconnect in [None, Some(false), Some(true)] {
            state.security = Some(Box::new(SessionSecurity {
                lock_on_disconnect,
                privacy_capabilities: Some(7),
                privacy_active: Some(5),
                privacy_screen_reason: Some(PrivacyAvailabilityReason::Available as i32),
                local_mute_reason: Some(PrivacyAvailabilityReason::DeniedByHost as i32),
                clipboard_sync: Some(true),
                clipboard_media: Some(true),
                clipboard_text_variant: Some(true),
                display_mode_hint: Some(true),
                ..SessionSecurity::default()
            }));
            let packet = ControlMessage::State(state.clone());
            assert_eq!(ControlMessage::unpack(&packet.clone().pack()), Some(packet));
            assert_eq!(
                OldState::decode(state.encode_to_vec().as_slice()).unwrap(),
                old
            );
        }
        for encoding in [Some(true), Some(false)] {
            state.hardware_encoding = encoding;
            state.capture_zero_copy = encoding;
            state.h264_profile_idc = (encoding == Some(true)).then_some(100);
            let packet = ControlMessage::State(state.clone());
            assert_eq!(ControlMessage::unpack(&packet.clone().pack()), Some(packet));
            assert_eq!(
                OldState::decode(state.encode_to_vec().as_slice()).unwrap(),
                old
            );
        }
        assert_eq!(CursorKind::from_wire(11), CursorKind::Hidden);
        assert_eq!(CursorKind::from_wire(12), CursorKind::TemporarilyHidden);
        for value in 0..=12 {
            state.cursor_kind = Some(value);
            assert_eq!(CursorKind::from_wire(value) as u32, value);
            assert_eq!(
                OldState::decode(state.encode_to_vec().as_slice()).unwrap(),
                old
            );
            let packet = ControlMessage::State(state.clone());
            assert_eq!(ControlMessage::unpack(&packet.clone().pack()), Some(packet));
        }
        assert_eq!(CursorKind::from_wire(u32::MAX), CursorKind::Arrow);
    }

    #[test]
    fn wake_capability_and_address_are_optional_authenticated_fields() {
        let legacy = SessionSecurity::decode(&[0x30, 0x03][..]).unwrap();
        assert_eq!((legacy.wol_relay, legacy.mac_address), (None, None));
        assert_eq!(legacy.display_mode_hint, None);
        let security = SessionSecurity {
            wol_relay: Some(true),
            mac_address: Some("02:00:00:00:00:01".into()),
            ..Default::default()
        };
        assert_eq!(
            SessionSecurity::decode(security.encode_to_vec().as_slice()).unwrap(),
            security
        );
    }

    #[test]
    fn virtual_display_tags_round_trip_and_default_to_unavailable() {
        let old = SessionSecurity::decode(&[0x40, 0x01][..]).unwrap();
        assert_eq!(old.virtual_display_supported, None);
        assert_eq!(old.virtual_display_active, None);
        let state = SessionSecurity {
            virtual_display_supported: Some(true),
            virtual_display_active: Some("A".into()),
            ..Default::default()
        };
        let bytes = state.encode_to_vec();
        assert_eq!(bytes, [0x48, 1, 0x52, 1, b'A']);
        let missing = SessionSecurity {
            virtual_display_status: Some(VirtualDisplayState::MissingDriver as i32),
            ..Default::default()
        };
        assert_eq!(
            serde_json::to_value(missing).unwrap()["virtual_display_status"],
            "missing_driver"
        );
        assert_eq!(SessionSecurity::decode(bytes.as_slice()).unwrap(), state);
    }

    #[test]
    fn optional_reasons_keep_legacy_rates_and_security_wire_compatible() {
        #[derive(Clone, PartialEq, Message)]
        struct OldRate {
            #[prost(uint32, tag = "1")]
            requested: u32,
            #[prost(uint32, tag = "2")]
            effective: u32,
        }
        #[derive(Clone, PartialEq, Message)]
        struct OldSecurity {
            #[prost(bool, optional, tag = "14")]
            display_mode_hint: Option<bool>,
        }
        let old = OldRate {
            requested: 120,
            effective: 60,
        };
        let mut rate = DisplayRate::decode(old.encode_to_vec().as_slice()).unwrap();
        assert_eq!(rate.cap_reason, None);
        assert!(
            serde_json::to_value(rate)
                .unwrap()
                .get("cap_reason")
                .is_none()
        );
        for (id, name) in [
            "none",
            "monitor_refresh",
            "low_power_mode",
            "bandwidth_limit",
            "platform_limit",
            "unknown_refresh",
        ]
        .iter()
        .enumerate()
        {
            rate.cap_reason = Some(id as i32);
            let bytes = rate.encode_to_vec();
            assert_eq!(bytes, [8, 120, 16, 60, 24, id as u8]);
            assert_eq!(OldRate::decode(bytes.as_slice()).unwrap(), old);
            assert_eq!(DisplayRate::decode(bytes.as_slice()).unwrap(), rate);
            assert_eq!(serde_json::to_value(rate).unwrap()["cap_reason"], *name);
        }
        let legacy = OldSecurity {
            display_mode_hint: Some(true),
        };
        let mut security = SessionSecurity::decode(legacy.encode_to_vec().as_slice()).unwrap();
        assert_eq!(
            (security.privacy_screen_reason, security.local_mute_reason),
            (None, None)
        );
        for (id, name) in [
            "unsupported",
            "denied_by_host",
            "escaped_locally",
            "capture_unfiltered",
            "available",
        ]
        .iter()
        .enumerate()
        {
            security.privacy_screen_reason = Some(id as i32);
            security.local_mute_reason = Some(0);
            let bytes = security.encode_to_vec();
            assert_eq!(bytes, [0x70, 1, 0x78, id as u8, 0x80, 1, 0]);
            assert_eq!(OldSecurity::decode(bytes.as_slice()).unwrap(), legacy);
            assert_eq!(SessionSecurity::decode(bytes.as_slice()).unwrap(), security);
            let value = serde_json::to_value(&security).unwrap();
            assert_eq!(value["privacy_screen_reason"], *name);
            assert_eq!(value["local_mute_reason"], "unsupported");
        }
        security.local_mute_reason = Some(99);
        rate.cap_reason = Some(99);
        assert!(serde_json::to_value(security).unwrap()["local_mute_reason"].is_null());
        assert!(serde_json::to_value(rate).unwrap()["cap_reason"].is_null());
    }

    #[test]
    fn privacy_masks_are_optional_and_use_independent_wire_tags() {
        // A tag 6-only payload is a valid pre-privacy SessionSecurity.
        let legacy = SessionSecurity::decode(&[0x30, 0x03][..]).unwrap();
        assert_eq!(legacy.quick_files, Some(3));
        assert_eq!(
            (legacy.privacy_capabilities, legacy.privacy_active),
            (None, None)
        );
        let current = SessionSecurity {
            privacy_capabilities: Some(5),
            privacy_active: Some(0),
            ..legacy.clone()
        };
        // An explicit zero means inactive. Absence means unknown.
        assert_eq!(current.encode_to_vec(), [0x30, 3, 0x38, 5, 0x40, 0]);
        assert_eq!(
            SessionSecurity::decode(current.encode_to_vec().as_slice()).unwrap(),
            current
        );
        let json = serde_json::to_value(current).unwrap();
        assert_eq!(json["privacy_capabilities"], 5);
        assert_eq!(json["privacy_active"], 0);
        assert!(
            serde_json::to_value(legacy)
                .unwrap()
                .get("privacy_active")
                .is_none()
        );
    }

    #[test]
    fn power_opt_in_is_compatible_with_old_session_security() {
        #[derive(Clone, PartialEq, Message)]
        struct LegacySecurity {
            #[prost(bool, optional, tag = "1")]
            lock_on_disconnect: Option<bool>,
        }
        let old = LegacySecurity {
            lock_on_disconnect: Some(false),
        };
        let mut security = SessionSecurity::decode(old.encode_to_vec().as_slice()).unwrap();
        assert_eq!(security.power_actions, None);
        assert_eq!(security.clipboard_sync, None);
        assert_eq!(security.clipboard_media, None);
        security.power_actions = Some(true);
        security.clipboard_sync = Some(true);
        assert!(
            serde_json::to_value(&security)
                .unwrap()
                .get("clipboard_media")
                .is_none()
        );
        security.clipboard_media = Some(true);
        assert_eq!(
            serde_json::to_value(&security).unwrap()["clipboard_media"],
            true
        );
        assert_eq!(
            LegacySecurity::decode(security.encode_to_vec().as_slice()).unwrap(),
            old
        );
        assert_eq!(
            SessionSecurity::decode(security.encode_to_vec().as_slice()).unwrap(),
            security
        );
    }

    #[test]
    fn host_identity_travels_in_control_state_and_is_optional_for_old_peers() {
        #[derive(Clone, PartialEq, Message)]
        struct LegacyState {
            #[prost(string, tag = "8")]
            os: String,
        }
        let old = LegacyState { os: "macos".into() };
        let mut state = DesktopState::decode(old.encode_to_vec().as_slice()).unwrap();
        assert_eq!(state.host_os, None);
        assert_eq!(state.host_name, None);
        assert!(
            serde_json::to_value(&state)
                .unwrap()
                .get("host_name")
                .is_none()
        );
        assert!(
            serde_json::to_value(&state)
                .unwrap()
                .get("host_os")
                .is_none()
        );

        state.host_os = Some("macOS".into());
        state.host_name = Some("机".repeat(64));
        let packet = ControlMessage::State(state.clone());
        assert_eq!(ControlMessage::unpack(&packet.clone().pack()), Some(packet));
        assert_eq!(serde_json::to_value(&state).unwrap()["host_os"], "macOS");
        assert_eq!(
            serde_json::to_value(&state).unwrap()["host_name"],
            "机".repeat(64)
        );
        assert_eq!(
            LegacyState::decode(state.encode_to_vec().as_slice()).unwrap(),
            old
        );
        for invalid in ["机".repeat(65), "work\nstation".to_owned()] {
            state.host_name = Some(invalid);
            assert!(ControlMessage::unpack(&ControlMessage::State(state.clone()).pack()).is_none());
        }
    }

    #[test]
    fn accepts_large_desktop_dimensions_within_the_protocol_limit() {
        for (width, height) in [
            (5120, 2880),
            (6016, 3384),
            (7680, 4320),
            (MAX_DESKTOP_DIMENSION, 1440),
        ] {
            let state = ControlMessage::State(DesktopState {
                width,
                height,
                ..Default::default()
            });
            assert_eq!(ControlMessage::unpack(&state.clone().pack()), Some(state));
        }
        for (width, height) in [
            (MAX_DESKTOP_DIMENSION + 1, 1),
            (1, MAX_DESKTOP_DIMENSION + 1),
        ] {
            let state = ControlMessage::State(DesktopState {
                width,
                height,
                ..Default::default()
            });
            assert!(ControlMessage::unpack(&state.pack()).is_none());
        }
    }

    #[test]
    fn visibility_is_optional_on_heartbeats() {
        let old_heartbeat = [0x08, 0x02, 0x12, 0x02, 0x08, 0x08];
        assert_eq!(
            ControlMessage::unpack(&old_heartbeat),
            Some(ControlMessage::Action(Action::simple(
                ActionKind::Heartbeat
            )))
        );
        for visible in [false, true] {
            let message = ControlMessage::Action(Action::heartbeat(visible));
            assert_eq!(
                ControlMessage::unpack(&message.clone().pack()),
                Some(message)
            );
        }
    }

    #[test]
    fn rejects_out_of_range_coordinates_and_unversioned_messages() {
        let invalid = Action {
            kind: ActionKind::Button as i32,
            x: 65_536,
            y: 10,
            code: 1,
            ..Action::default()
        };
        assert!(ControlMessage::unpack(&ControlMessage::Action(invalid).pack()).is_none());
        let release = ControlMessage::Action(Action::simple(ActionKind::Release));
        assert_eq!(
            ControlMessage::unpack(&release.clone().pack()),
            Some(release.clone())
        );
        let legacy = Packet {
            version: 1,
            message: Some(release),
        }
        .encode_to_vec();
        assert!(ControlMessage::unpack(&legacy).is_none());
    }
}
