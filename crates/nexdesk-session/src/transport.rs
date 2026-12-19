//! Transport capabilities carried inside the authenticated SDP.
//!
//! Older peers reject unknown fields in the enclosing offer/answer. Unknown
//! SDP attributes are ignored by the existing WebRTC engine.
use base64::{Engine as _, engine::general_purpose::URL_SAFE_NO_PAD};
use nexdesk_core::{NativeVideoIssue, TransportPreference};
use serde::{Deserialize, Serialize};
use zeroize::{Zeroize, Zeroizing};

const ATTRIBUTE: &str = "a=x-nexdesk-transport:";
const MAX_EXTENSION: usize = 8 * 1024;
pub const NATIVE_UDP_V1: &str = "native-udp-v1";
pub const WEBRTC: &str = "webrtc";

#[cfg(feature = "native")]
pub const NATIVE_DESCRIPTION: &str =
    "v=0\r\no=- 0 0 IN IP4 127.0.0.1\r\ns=-\r\nt=0 0\r\nm=video 0 UDP/TLS/RTP/SAVPF 96\r\n";

#[derive(Clone, Serialize, Deserialize)]
pub struct TransportCapabilities {
    pub transport_engines: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub native_transport: Option<NativeCandidates>,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub native_gather_failed: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub rejection: Option<TransportRejection>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub native_video_issue: Option<NativeVideoIssue>,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq, Deserialize, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum TransportRejection {
    EngineMismatch,
    Declined,
    ApprovalTimeout,
    WebRtcUnavailable,
    WebRtcStartupFailed,
    CaptureUnavailable,
    Native(NativeFallbackReason),
    Files(FileSessionIssue),
}

/// Closed, path-free reasons sent only to file clients which opted in via SDP.
/// Do not forward OS errors, usernames or the local directory through signaling.
#[derive(Clone, Copy, Debug, Eq, PartialEq, Deserialize, Serialize, thiserror::Error)]
#[serde(rename_all = "snake_case")]
pub enum FileSessionIssue {
    #[error("the shared file directory is unavailable")]
    ShareUnavailable,
    #[error("the file reception directory is unavailable")]
    ReceiveUnavailable,
    #[error("the host has disabled the requested file operation")]
    Disabled,
    #[error("the host requires a trusted device with file access")]
    TrustedOnly,
    #[error("the user declined this file request")]
    Declined,
    #[error("the file request expired while awaiting approval")]
    ApprovalTimeout,
    #[serde(other)]
    #[error("the host did not grant file access")]
    Unspecified,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq, Deserialize, Serialize, thiserror::Error)]
#[serde(rename_all = "snake_case")]
pub enum NativeFallbackReason {
    #[error("the remote does not support Native UDP for this session")]
    RemoteUnsupported,
    #[error("the remote cannot start native video ({0:?})")]
    RemoteVideo(NativeVideoIssue),
    #[error("invalid or incompatible Native UDP signaling response")]
    NegotiationFailed,
    #[error("UDP connectivity failed and Native UDP cannot use TURN over TCP or TLS")]
    UnsupportedTurnTransport,
    #[error("local UDP candidate gathering failed")]
    LocalGatherFailed,
    #[error("local UDP candidate gathering timed out")]
    LocalGatherTimeout,
    #[error("the remote could not gather UDP candidates")]
    RemoteGatherFailed,
    #[error("no usable remote UDP candidates")]
    NoRemoteCandidates,
    #[error("no common native codec")]
    NoCommonCodec,
    #[error("Native UDP ICE timed out")]
    IceTimeout,
    #[error("Native UDP ICE failed")]
    IceFailed,
    #[error("Native UDP first frame timed out")]
    FirstFrameTimeout,
    #[error("Native UDP media could not start")]
    NativeStartupFailed,
    #[error("the established Native UDP connection was lost")]
    NativeLinkLost,
}

#[cfg(feature = "native")]
impl NativeFallbackReason {
    pub const fn code(self) -> &'static str {
        match self {
            Self::RemoteUnsupported => "remote_unsupported",
            Self::RemoteVideo(issue) => match issue {
                NativeVideoIssue::NoDisplay => "remote_no_display",
                NativeVideoIssue::ScreenRecordingDenied => "remote_screen_recording_denied",
                NativeVideoIssue::SystemPicker => "remote_system_picker",
                NativeVideoIssue::MacosVersion => "remote_macos_version",
                NativeVideoIssue::SoftwareEncoding => "remote_software_encoding",
                NativeVideoIssue::Vp8 => "remote_vp8",
                NativeVideoIssue::Unknown => "remote_unsupported",
            },
            Self::NegotiationFailed => "native_negotiation_failed",
            Self::UnsupportedTurnTransport => "unsupported_turn_transport",
            Self::LocalGatherFailed => "local_gather_failed",
            Self::LocalGatherTimeout => "local_gather_timeout",
            Self::RemoteGatherFailed => "remote_gather_failed",
            Self::NoRemoteCandidates => "no_remote_candidates",
            Self::NoCommonCodec => "no_common_codec",
            Self::IceTimeout => "ice_timeout",
            Self::IceFailed => "ice_failed",
            Self::FirstFrameTimeout => "first_frame_timeout",
            Self::NativeStartupFailed => "native_startup_failed",
            Self::NativeLinkLost => "native_link_lost",
        }
    }
}

#[derive(Clone, Serialize, Deserialize)]
pub struct NativeCandidates {
    #[serde(default)]
    pub codecs: Vec<String>,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub bt709_full: bool,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub chroma_444: bool,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub disable_444_on_start: bool,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub frame_drop_feedback: bool,
    pub username_fragment: String,
    pub password: String,
    pub candidates: Vec<String>,
}

impl TransportCapabilities {
    pub fn native(candidates: NativeCandidates) -> Self {
        Self {
            transport_engines: vec![NATIVE_UDP_V1.into()],
            native_transport: Some(candidates),
            native_gather_failed: false,
            rejection: None,
            native_video_issue: None,
        }
    }

    #[cfg(all(feature = "native", test))]
    pub fn web_rtc_after_native_gather_failure() -> Self {
        Self {
            transport_engines: vec![WEBRTC.into()],
            native_transport: None,
            native_gather_failed: true,
            rejection: None,
            native_video_issue: None,
        }
    }

    pub fn rejected(reason: TransportRejection) -> Self {
        // Old controllers understand the original rejection and ignore the
        // optional detail. Keep the outer answer and rejection enum compatible.
        let (reason, native_video_issue) = match reason {
            TransportRejection::Native(NativeFallbackReason::RemoteVideo(issue)) => {
                let legacy = if matches!(
                    issue,
                    NativeVideoIssue::NoDisplay | NativeVideoIssue::ScreenRecordingDenied
                ) {
                    TransportRejection::CaptureUnavailable
                } else {
                    TransportRejection::Native(NativeFallbackReason::RemoteUnsupported)
                };
                (legacy, Some(issue))
            }
            _ => (reason, None),
        };
        Self {
            transport_engines: Vec::new(),
            native_transport: None,
            native_gather_failed: false,
            rejection: Some(reason),
            native_video_issue,
        }
    }

    pub fn rejection_reason(&self) -> Option<TransportRejection> {
        use NativeFallbackReason::{RemoteUnsupported, RemoteVideo};
        use TransportRejection::{CaptureUnavailable, Native};
        match (self.rejection?, self.native_video_issue) {
            (
                CaptureUnavailable,
                Some(
                    issue @ (NativeVideoIssue::NoDisplay | NativeVideoIssue::ScreenRecordingDenied),
                ),
            ) => Some(Native(RemoteVideo(issue))),
            (Native(RemoteUnsupported), Some(issue)) if issue != NativeVideoIssue::Unknown => {
                Some(Native(RemoteVideo(issue)))
            }
            (reason, _) => Some(reason),
        }
    }

    pub fn allows(offer: Option<&Self>, preference: TransportPreference) -> bool {
        if offer.is_some_and(|capabilities| capabilities.rejection.is_some()) {
            return false;
        }
        match preference {
            TransportPreference::NativeUdp => {
                offer.is_some_and(|offer| offer.native_candidates().is_some())
            }
            TransportPreference::WebRtc => offer.is_none_or(Self::web_rtc),
        }
    }

    /// Automatic mode accepts one concrete offer. An absent extension means
    /// legacy WebRTC. Never reinterpret malformed native signaling as WebRTC.
    pub fn offered_engine(sdp: &str, offer: Option<&Self>) -> Option<TransportPreference> {
        if sdp.lines().next() != Some("v=0")
            || !sdp
                .lines()
                .any(|line| line.starts_with("m=video ") || line.starts_with("m=application "))
            || sdp
                .lines()
                .filter(|line| line.starts_with(ATTRIBUTE))
                .count()
                > 1
        {
            return None;
        }
        let Some(offer) = offer else {
            return (!sdp.lines().any(|line| line.starts_with(ATTRIBUTE)))
                .then_some(TransportPreference::WebRtc);
        };
        if offer.rejection.is_some()
            || offer.native_video_issue.is_some()
            || offer.transport_engines.len() != 1
        {
            return None;
        }
        if offer.web_rtc() && offer.native_transport.is_none() {
            Some(TransportPreference::WebRtc)
        } else if offer.native_gather_failed {
            None
        } else {
            offer
                .native_candidates()
                .map(|_| TransportPreference::NativeUdp)
        }
    }

    pub fn web_rtc(&self) -> bool {
        self.transport_engines.iter().any(|engine| engine == WEBRTC)
    }

    pub fn native_candidates(&self) -> Option<&NativeCandidates> {
        self.transport_engines
            .iter()
            .any(|engine| engine == NATIVE_UDP_V1)
            .then_some(self.native_transport.as_ref())
            .flatten()
            .filter(|offer| offer.valid())
    }

    pub fn from_sdp(sdp: &str) -> Option<Self> {
        let mut lines = sdp
            .lines()
            .take_while(|line| !line.starts_with("m="))
            .filter_map(|line| line.strip_prefix(ATTRIBUTE));
        let attribute = lines.next()?;
        if attribute.len() > MAX_EXTENSION || lines.next().is_some() {
            return None;
        }
        let data = Zeroizing::new(URL_SAFE_NO_PAD.decode(attribute).ok()?);
        let capabilities: Self = serde_json::from_slice(&data).ok()?;
        (capabilities.transport_engines.len() <= 8
            && capabilities
                .transport_engines
                .iter()
                .all(|engine| engine.len() <= 32))
        .then_some(capabilities)
    }

    pub fn advertise(&self, sdp: &mut String) -> Option<()> {
        let at = sdp.find("\nm=")? + 1;
        let data = Zeroizing::new(serde_json::to_vec(self).ok()?);
        let text = Zeroizing::new(URL_SAFE_NO_PAD.encode(&*data));
        if text.len() > MAX_EXTENSION {
            return None;
        }
        sdp.insert_str(at, "\r\n");
        sdp.insert_str(at, &text);
        sdp.insert_str(at, ATTRIBUTE);
        Some(())
    }
}

impl NativeCandidates {
    #[cfg(feature = "native")]
    pub(crate) fn full_range_with(&self, peer: &Self) -> bool {
        self.bt709_full && peer.bt709_full
    }

    #[cfg(feature = "native")]
    pub(crate) fn chroma_444_with(&self, peer: &Self) -> bool {
        self.chroma_444 && peer.chroma_444 && self.full_range_with(peer)
    }

    /// The host orders the codecs it can encode. The controller lists codecs
    /// it can decode. Both directions retain H.264 for older Native UDP peers.
    #[cfg(feature = "native")]
    pub fn select_codec(&self, receiver: &Self) -> Option<nexdesk_media::Codec> {
        use nexdesk_media::Codec;
        self.codecs.iter().find_map(|codec| {
            if !receiver.codecs.contains(codec) {
                return None;
            }
            match codec.as_str() {
                "h264" => Some(Codec::H264),
                "hevc" => Some(Codec::Hevc),
                "av1" => Some(Codec::Av1),
                _ => None,
            }
        })
    }

    fn valid(&self) -> bool {
        self.codecs.len() <= 8
            && self.codecs.iter().any(|codec| codec == "h264")
            && (4..=256).contains(&self.username_fragment.len())
            && (22..=256).contains(&self.password.len())
            && (1..=16).contains(&self.candidates.len())
            && self
                .candidates
                .iter()
                .all(|candidate| (1..=512).contains(&candidate.len()))
    }
}

impl Drop for NativeCandidates {
    fn drop(&mut self) {
        self.password.zeroize();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const SDP: &str = "v=0\r\ns=-\r\nt=0 0\r\nm=video 9 UDP/TLS/RTP/SAVPF 96\r\n";

    #[test]
    fn automatic_mode_never_interprets_an_invalid_extension_as_webrtc() {
        use TransportCapabilities as Caps;
        assert_eq!(Caps::offered_engine("", None), None);
        assert_eq!(Caps::offered_engine("v=0\r\na=test\r\n", None), None);
        assert_eq!(
            Caps::offered_engine(
                "v=0\r\nm=application 9 UDP/DTLS/SCTP webrtc-datachannel\r\n",
                None
            ),
            Some(TransportPreference::WebRtc)
        );
        assert_eq!(
            Caps::offered_engine(SDP, None),
            Some(TransportPreference::WebRtc)
        );
        assert_eq!(
            Caps::offered_engine("v=0\r\na=x-nexdesk-transport:?\r\nm=video\r\n", None),
            None
        );
        let mut ext = Caps::native(serde_json::from_str(
            r#"{"codecs":["h264"],"username_fragment":"abcd","password":"abcdefghijklmnopqrstuv","candidates":["test"]}"#
        ).unwrap());
        assert_eq!(
            Caps::offered_engine(SDP, Some(&ext)),
            Some(TransportPreference::NativeUdp)
        );
        ext.native_gather_failed = true;
        assert_eq!(Caps::offered_engine(SDP, Some(&ext)), None);
        ext.native_gather_failed = false;
        ext.transport_engines.push(WEBRTC.to_owned());
        assert_eq!(Caps::offered_engine(SDP, Some(&ext)), None);
        ext.transport_engines.remove(0);
        assert_eq!(Caps::offered_engine(SDP, Some(&ext)), None);
        ext.native_transport = None;
        assert_eq!(
            Caps::offered_engine(SDP, Some(&ext)),
            Some(TransportPreference::WebRtc)
        );
        ext.rejection = Some(TransportRejection::Declined);
        assert_eq!(Caps::offered_engine(SDP, Some(&ext)), None);
    }

    #[test]
    fn file_rejections_round_trip_inside_the_protected_description() {
        for issue in [
            FileSessionIssue::ShareUnavailable,
            FileSessionIssue::ReceiveUnavailable,
            FileSessionIssue::Disabled,
            FileSessionIssue::TrustedOnly,
            FileSessionIssue::Declined,
            FileSessionIssue::ApprovalTimeout,
        ] {
            let mut sdp = SDP.to_owned();
            let rejection = TransportRejection::Files(issue);
            TransportCapabilities::rejected(rejection)
                .advertise(&mut sdp)
                .expect("advertise rejection");
            let parsed = TransportCapabilities::from_sdp(&sdp).expect("decode rejection");
            assert_eq!(parsed.rejection_reason(), Some(rejection));
            assert!(parsed.native_transport.is_none());
            assert!(parsed.transport_engines.is_empty());
        }
        let unknown: TransportRejection =
            serde_json::from_str(r#"{"files":"future_reason"}"#).unwrap();
        assert_eq!(
            unknown,
            TransportRejection::Files(FileSessionIssue::Unspecified)
        );
    }

    #[test]
    fn video_rejections_preserve_the_v1_reason_and_round_trip_detail() {
        use NativeFallbackReason::{RemoteUnsupported, RemoteVideo};
        use TransportRejection::{CaptureUnavailable, Native};
        for issue in [
            NativeVideoIssue::NoDisplay,
            NativeVideoIssue::ScreenRecordingDenied,
            NativeVideoIssue::SystemPicker,
            NativeVideoIssue::MacosVersion,
            NativeVideoIssue::SoftwareEncoding,
            NativeVideoIssue::Vp8,
        ] {
            let mut sdp = SDP.to_owned();
            let rejection = Native(RemoteVideo(issue));
            TransportCapabilities::rejected(rejection)
                .advertise(&mut sdp)
                .expect("advertise rejection");
            let parsed = TransportCapabilities::from_sdp(&sdp).expect("decode rejection");
            assert_eq!(parsed.rejection_reason(), Some(rejection));
            let legacy = if matches!(
                issue,
                NativeVideoIssue::NoDisplay | NativeVideoIssue::ScreenRecordingDenied
            ) {
                CaptureUnavailable
            } else {
                Native(RemoteUnsupported)
            };
            assert_eq!(parsed.rejection, Some(legacy));
            assert_eq!(
                TransportCapabilities::rejected(legacy).rejection_reason(),
                Some(legacy)
            );
        }
        let future: TransportCapabilities = serde_json::from_str(
            r#"{"transport_engines":[],"rejection":{"native":"remote_unsupported"},"native_video_issue":"future"}"#
        ).expect("unknown detail");
        assert_eq!(future.rejection_reason(), Some(Native(RemoteUnsupported)));
    }

    #[test]
    fn native_requires_both_an_engine_and_candidates() {
        let mut sdp = SDP.to_owned();
        assert!(TransportCapabilities::from_sdp(&sdp).is_none());

        let browser = TransportCapabilities {
            transport_engines: vec![WEBRTC.into()],
            native_transport: None,
            native_gather_failed: false,
            rejection: None,
            native_video_issue: None,
        };
        browser.advertise(&mut sdp).unwrap();
        assert!(
            TransportCapabilities::from_sdp(&sdp)
                .unwrap()
                .native_candidates()
                .is_none()
        );

        let native = TransportCapabilities::native(NativeCandidates {
            codecs: vec!["h264".into()],
            bt709_full: false,
            chroma_444: false,
            disable_444_on_start: false,
            frame_drop_feedback: false,
            username_fragment: "abcd".into(),
            password: "abcdefghijklmnopqrstuv".into(),
            candidates: vec!["1 1 udp 1 127.0.0.1 9000 typ host".into()],
        });
        let mut sdp = SDP.to_owned();
        native.advertise(&mut sdp).unwrap();
        let extension = TransportCapabilities::from_sdp(&sdp).unwrap();
        assert!(!extension.web_rtc());
        assert!(!extension.native_gather_failed);
        assert_eq!(extension.transport_engines, [NATIVE_UDP_V1]);
        assert!(extension.native_candidates().is_some());
        assert!(TransportCapabilities::allows(
            Some(&extension),
            TransportPreference::NativeUdp
        ));
        assert!(!TransportCapabilities::allows(
            Some(&extension),
            TransportPreference::WebRtc
        ));
        assert!(TransportCapabilities::allows(
            Some(&browser),
            TransportPreference::WebRtc
        ));
        assert!(!TransportCapabilities::allows(
            Some(&browser),
            TransportPreference::NativeUdp
        ));
        assert!(TransportCapabilities::allows(
            None,
            TransportPreference::WebRtc
        ));
        assert!(!TransportCapabilities::allows(
            None,
            TransportPreference::NativeUdp
        ));
        native.advertise(&mut sdp).unwrap();
        assert!(TransportCapabilities::from_sdp(&sdp).is_none());
    }

    #[cfg(feature = "native")]
    #[test]
    fn gather_failure_is_optional_and_keeps_the_webrtc_answer_compatible() {
        #[derive(Deserialize)]
        struct LegacyCapabilities {
            transport_engines: Vec<String>,
        }

        let legacy =
            serde_json::from_str::<TransportCapabilities>(r#"{"transport_engines":["webrtc"]}"#)
                .unwrap();
        assert!(!legacy.native_gather_failed);
        let mut sdp = SDP.to_owned();
        TransportCapabilities::web_rtc_after_native_gather_failure()
            .advertise(&mut sdp)
            .unwrap();
        let extension = TransportCapabilities::from_sdp(&sdp).unwrap();
        assert!(extension.web_rtc());
        assert!(extension.native_candidates().is_none());
        assert!(extension.native_gather_failed);
        let legacy_peer: LegacyCapabilities =
            serde_json::from_value(serde_json::to_value(extension).unwrap()).unwrap();
        assert_eq!(legacy_peer.transport_engines, [WEBRTC]);
    }

    #[cfg(feature = "native")]
    #[test]
    fn full_range_requires_both_peers_and_legacy_offers_default_to_studio_range() {
        let legacy: NativeCandidates = serde_json::from_str(
            r#"{"codecs":["h264"],"username_fragment":"abcd","password":"abcdefghijklmnopqrstuv","candidates":["1 1 udp 1 127.0.0.1 9000 typ host"]}"#,
        )
        .unwrap();
        assert!(!legacy.bt709_full);
        assert!(!legacy.chroma_444);
        let mut full = legacy.clone();
        full.bt709_full = true;
        full.chroma_444 = true;
        assert!(!legacy.full_range_with(&full));
        assert!(!full.full_range_with(&legacy));
        assert!(full.full_range_with(&full));
        assert!(!legacy.chroma_444_with(&full));
        assert!(full.chroma_444_with(&full));

        let mut sdp = SDP.to_owned();
        TransportCapabilities::native(full)
            .advertise(&mut sdp)
            .unwrap();
        assert!(
            TransportCapabilities::from_sdp(&sdp)
                .unwrap()
                .native_candidates()
                .unwrap()
                .bt709_full
        );
    }

    #[cfg(feature = "native")]
    #[test]
    fn native_codec_selection_intersects_hardware_capabilities_in_host_order() {
        use nexdesk_media::Codec;
        let candidates = |codecs: &[&str]| NativeCandidates {
            codecs: codecs.iter().map(|codec| (*codec).into()).collect(),
            bt709_full: false,
            chroma_444: false,
            disable_444_on_start: false,
            frame_drop_feedback: false,
            username_fragment: "abcd".into(),
            password: "abcdefghijklmnopqrstuv".into(),
            candidates: vec!["1 1 udp 1 127.0.0.1 9000 typ host".into()],
        };
        let host = candidates(&["future", "av1", "hevc", "h264"]);
        assert_eq!(host.select_codec(&candidates(&["h264"])), Some(Codec::H264));
        assert_eq!(
            host.select_codec(&candidates(&["hevc", "h264"])),
            Some(Codec::Hevc)
        );
        assert_eq!(
            host.select_codec(&candidates(&["h264", "hevc", "av1"])),
            Some(Codec::Av1)
        );
        assert_eq!(host.select_codec(&candidates(&["future"])), None);
    }
}
