use std::{net::SocketAddr, time::Duration};

use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD};
use nexdesk_core::{DeviceId, PAIRING_HEADER, SCOPED_PAIRING_VERSION, TransportPreference};
use nexdesk_directory::{
    DirectoryClient, DirectoryError, IceConfiguration, PairStep, RemoteIdentity, ServerOrigin,
};
#[cfg(feature = "webrtc")]
use nexdesk_media::ControllerOffer;
use nexdesk_media::{DesktopView, IceOptions, IceServer, MediaError};
use serde::{Deserialize, Serialize, de::DeserializeOwned};
use zeroize::Zeroizing;

use crate::{
    collaboration::Capabilities,
    control::Grant,
    controller::{ControllerKey, ControllerProof},
    native_ice::{NativeDiagnostics, PendingNative},
    pairing::{
        AccessCode, ClientConfirmation, ClientPairing, ConnectionSecret, CredentialKind,
        HTTP_BODY_LIMIT, HostIdentity, LoginChallenge, LoginConfirmation, NativeSessionKey,
        PairingError, PairingScope, ProtectedAnswer, SignalKey,
    },
    transport::{
        FileSessionIssue, NATIVE_DESCRIPTION, NativeFallbackReason, TransportCapabilities,
        TransportRejection,
    },
};

#[derive(Debug, thiserror::Error)]
pub enum SessionError {
    #[error("refused LAN pairing downgrade: this host previously authenticated with v2")]
    PairingDowngrade,
    #[error("cannot verify or persist the LAN pairing version")]
    PairingStorage,
    #[error("pairing rejected")]
    Rejected,
    #[error("the host declined the desktop request")]
    Declined,
    #[error("the user declined the desktop request")]
    UserDeclined,
    #[error("the desktop request expired while awaiting approval")]
    ApprovalTimeout,
    #[error(transparent)]
    Files(#[from] FileSessionIssue),
    #[error("the host did not confirm support for receive-only file transfers")]
    FileDropUnconfirmed,
    #[error("the host no longer permits this session to resume")]
    ResumeExpired,
    #[error("the host does not expose the desktop LAN protocol")]
    Unsupported,
    #[error("the controller did not confirm the host identity")]
    Unconfirmed,
    #[error("the host has reached its pairing or session limit")]
    Busy,
    #[error("unable to reach the LAN host")]
    Unreachable,
    #[error("the remote device is offline at this ID service")]
    DeviceOffline,
    #[error("the ID service or its signaling connection did not respond")]
    DirectoryUnavailable,
    #[error("the ID service is limiting connection requests; wait before retrying")]
    DirectoryLimited,
    #[error("the device registry is not ready")]
    DirectoryNotReady,
    #[error("the ID service could not forward the request or the host is unavailable")]
    ForwardUnavailable,
    #[error("this ID session requires an available TURN relay")]
    RelayUnavailable,
    #[error(
        "this ID service requires both devices to support authenticated TURN; update NexDesk on both devices"
    )]
    ProtocolUpgrade,
    #[error(
        "the two devices selected different transport engines. Select the same engine in Settings → Network & Proxy"
    )]
    TransportMismatch,
    #[error("WebRTC is unavailable in this build or on the remote device")]
    WebRtcUnavailable,
    #[error(
        "Native UDP is unavailable on this platform. Select WebRTC in Settings → Network & Proxy"
    )]
    NativeUnavailable,
    #[error(
        "Native UDP connection failed ({0}). You can select WebRTC manually in Settings → Network & Proxy"
    )]
    Native(#[from] NativeFallbackReason),
    #[error("the LAN host returned an invalid response")]
    InvalidResponse,
    #[error(transparent)]
    Pairing(#[from] PairingError),
    #[error(transparent)]
    Media(#[from] MediaError),
}

/// A legacy caller without history can still negotiate with a first-time host.
#[derive(Clone, Copy)]
pub struct LanTrust {
    pub identity: Option<HostIdentity>,
    pub min_pairing_version: u8,
}

impl From<Option<HostIdentity>> for LanTrust {
    fn from(identity: Option<HostIdentity>) -> Self {
        Self {
            identity,
            min_pairing_version: 1,
        }
    }
}

impl LanTrust {
    fn check_version(self, version: Option<u8>) -> Result<u8, SessionError> {
        let version = version.unwrap_or(1);
        if version < self.min_pairing_version {
            return Err(SessionError::PairingDowngrade);
        }
        Ok(version)
    }
}

pub struct ConnectedViewer {
    pub pairing_version: u8,
    pub identity: HostIdentity,
    pub view: DesktopView,
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct DesktopOffer {
    /// Top-level display names and sizes (None for a directory). Included in the signed offer.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub delivery: Vec<(String, Option<u64>)>,
    pub sdp: String,
    pub request_input: bool,
    pub resume: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub capabilities: Option<Capabilities>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub remote: Option<RemoteIdentity>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub controller_proof: Option<ControllerProof>,
    #[serde(
        default = "default_video_enabled",
        skip_serializing_if = "video_enabled"
    )]
    pub video_enabled: bool,
}

impl DesktopOffer {
    // Old controllers don't understand the new rejection enum. Keep 403 for
    // them. Both native and WebRTC peers sign this attribute with the offer.
    // Included before signing. Old peers ignore this extension, and neither
    // end treats its presence as consent to use the file pipe.
    const QUICK_FILES: &str = "a=x-nexdesk-quick-files:1";

    pub fn requests_quick_files(&self) -> bool {
        self.video_enabled
            && self.request_input
            && self
                .capabilities
                .is_some_and(|caps| !caps.any_files() && !caps.includes(Capabilities::SHELL))
            && self
                .sdp
                .lines()
                .take_while(|line| !line.starts_with("m="))
                .any(|line| line == Self::QUICK_FILES)
    }

    fn advertise_quick_files(&mut self) {
        if self.video_enabled
            && self.request_input
            && self.capabilities.is_some()
            && let Some(at) = self.sdp.find("\nm=")
        {
            self.sdp
                .insert_str(at + 1, &format!("{}\r\n", Self::QUICK_FILES));
        }
    }

    const CHANGES: &str = "a=x-nexdesk-file-changes:1";
    const PARENT: &str = "a=x-nexdesk-file-parent:";

    // Advertise only inside the authenticated offer. Old controllers cannot
    // distinguish create-only from destructive writes, so grant them the former.
    fn advertise_file_policy(&mut self, parent: Option<u64>) {
        if let Some(at) = self.sdp.find("\nm=") {
            let mut attributes = format!("{}\r\n", Self::CHANGES);
            if let Some(parent) = parent {
                attributes.push_str(&format!("{}{parent:016x}\r\n", Self::PARENT));
            }
            self.sdp.insert_str(at + 1, &attributes);
        }
    }

    pub fn supports_file_changes(&self) -> bool {
        session_lines(&self.sdp).any(|line| line == Self::CHANGES)
    }

    pub fn file_parent(&self) -> Result<Option<u64>, &'static str> {
        let mut values =
            session_lines(&self.sdp).filter_map(|line| line.strip_prefix(Self::PARENT));
        let Some(value) = values.next() else {
            return Ok(None);
        };
        if self.video_enabled || value.len() != 16 || values.next().is_some() {
            return Err("invalid file parent");
        }
        u64::from_str_radix(value, 16)
            .map(Some)
            .map_err(|_| "invalid file parent")
    }

    const FILE_ERRORS: &str = "a=x-nexdesk-file-errors:1";
    const APPROVAL_ERRORS: &str = "a=x-nexdesk-approval-errors:1";

    fn advertise_approval_errors(&mut self) {
        if self.video_enabled
            && let Some(at) = self.sdp.find("\nm=")
        {
            self.sdp
                .insert_str(at + 1, &format!("{}\r\n", Self::APPROVAL_ERRORS));
        }
    }

    pub fn supports_approval_errors(&self) -> bool {
        (self.video_enabled || self.capabilities == Some(Capabilities::SHELL))
            && self
                .sdp
                .lines()
                .take_while(|line| !line.starts_with("m="))
                .any(|line| line == Self::APPROVAL_ERRORS)
    }

    fn advertise_file_errors(&mut self) {
        if !self.video_enabled
            && let Some(at) = self.sdp.find("\nm=")
        {
            self.sdp
                .insert_str(at + 1, &format!("{}\r\n", Self::FILE_ERRORS));
        }
    }

    pub fn supports_file_errors(&self) -> bool {
        !self.video_enabled
            && self
                .sdp
                .lines()
                .take_while(|line| !line.starts_with("m="))
                .any(|line| line == Self::FILE_ERRORS)
    }
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct DesktopAnswer {
    pub sdp: String,
    pub grant: Grant,
    pub resume: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub capabilities: Option<Capabilities>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub remote: Option<RemoteIdentity>,
    #[serde(
        default = "default_video_enabled",
        skip_serializing_if = "video_enabled"
    )]
    pub video_enabled: bool,
}

// SDP extensions are covered by the pairing proof and ignored by legacy peers.
// V1 couples the 64 KiB record with streaming SHA-256 (Commit payload / FinalBlock).
const FILE_STREAM: &str = "a=x-nexdesk-file-stream:1 block_size=65536 sha256=commit";

fn advertise_stream(sdp: &mut String) {
    if let Some(at) = sdp.find("\nm=") {
        sdp.insert_str(at + 1, &format!("{FILE_STREAM}\r\n"));
    }
}

fn file_block_size(sdp: &str, engine: TransportPreference) -> usize {
    if engine == TransportPreference::NativeUdp
        && session_lines(sdp).any(|line| line == FILE_STREAM)
    {
        nexdesk_core::NATIVE_FILE_BLOCK
    } else {
        12 * 1024
    }
}

fn session_lines(sdp: &str) -> impl Iterator<Item = &str> {
    sdp.lines().take_while(|line| !line.starts_with("m="))
}

impl DesktopAnswer {
    const MANAGER: &str = "a=x-nexdesk-manager:";

    pub fn advertise_file_policy(&mut self, changes: bool, manager: Option<(u64, Capabilities)>) {
        if let Some(at) = self.sdp.find("\nm=") {
            if !self.video_enabled
                && changes
                && self
                    .capabilities
                    .is_some_and(|c| c.includes(Capabilities::FILE_WRITE))
            {
                self.sdp
                    .insert_str(at + 1, &format!("{}\r\n", DesktopOffer::CHANGES));
            } else if self.video_enabled
                && self.grant == Grant::Control
                && let Some((id, caps)) = manager
            {
                self.sdp.insert_str(
                    at + 1,
                    &format!("{}{id:016x}:{}\r\n", Self::MANAGER, caps.bits()),
                );
            }
        }
    }

    fn manager(&self) -> Option<(u64, Capabilities)> {
        if !self.video_enabled || self.grant != Grant::Control {
            return None;
        }
        let mut entries =
            session_lines(&self.sdp).filter_map(|line| line.strip_prefix(Self::MANAGER));
        let (key, bits) = entries.next()?.split_once(':')?;
        let caps = Capabilities::from_bits(bits.parse().ok()?)?;
        if entries.next().is_some()
            || key.len() != 16
            || !caps.any_files()
            || !Capabilities::FILE_READ
                .with(Capabilities::FILE_WRITE)
                .includes(caps)
        {
            return None;
        }
        Some((u64::from_str_radix(key, 16).ok()?, caps))
    }

    // A rejection must not simultaneously contain a grant or a proposed
    // transport. In particular an ambiguous reply cannot start a new offer.
    fn rejection_only(&self, ext: &TransportCapabilities) -> bool {
        self.resume.is_empty()
            && self.capabilities.is_none()
            && self.grant == Grant::View
            && ext.rejection.is_some()
            && ext.transport_engines.is_empty()
            && ext.native_transport.is_none()
            && !ext.native_gather_failed
            && (ext.rejection != Some(TransportRejection::EngineMismatch)
                || ext.native_video_issue.is_none())
    }

    // Legacy hosts close the file pipe on unknown request kinds. Advertise
    // extensions inside the authenticated SDP, keeping the strict JSON stable.
    const FILE_OPS_V2: &str = "a=x-nexdesk-file-ops:2";
    // Early V2 hosts also acknowledged cancellation of already published files.
    const CANCEL_RESULT: &str = "a=x-nexdesk-cancel-result:1";

    pub fn negotiate_file_stream(
        &mut self,
        offer: &DesktopOffer,
        engine: TransportPreference,
    ) -> usize {
        let size = file_block_size(&offer.sdp, engine);
        if size == nexdesk_core::NATIVE_FILE_BLOCK {
            advertise_stream(&mut self.sdp);
        }
        file_block_size(&self.sdp, engine)
    }

    pub fn advertise_file_ops(&mut self) {
        if self.capabilities.is_some_and(|caps| caps.any_files())
            && let Some(at) = self.sdp.find("\nm=")
        {
            self.sdp.insert_str(
                at + 1,
                &format!("{}\r\n{}\r\n", Self::FILE_OPS_V2, Self::CANCEL_RESULT),
            );
        }
    }

    fn advertises(&self, attribute: &str) -> bool {
        self.sdp
            .lines()
            .take_while(|line| !line.starts_with("m="))
            .any(|line| line == attribute)
    }
}

/// Display metadata carried inside the protected offer. Older hosts ignore
/// the SDP extension, and the label and code are never used for authorization.
#[derive(Clone, Debug, Deserialize, Eq, PartialEq, Serialize)]
pub struct FileTransferPeer {
    pub label: String,
    pub code: String,
}

impl FileTransferPeer {
    const ATTRIBUTE: &str = "a=x-nexdesk-file-peer:";

    pub fn new(label: &str, code: &str) -> Self {
        let label = label
            .trim()
            .chars()
            .filter(|c| !c.is_control())
            .take(64)
            .collect();
        let code = code
            .parse::<DeviceId>()
            .map(|id| id.to_string())
            .unwrap_or_default();
        Self { label, code }
    }

    fn advertise(&self, sdp: &mut String) {
        if self.label.is_empty() && self.code.is_empty() {
            return;
        }
        if let Some(at) = sdp.find("\nm=")
            && let Ok(data) = serde_json::to_vec(self)
        {
            let encoded = URL_SAFE_NO_PAD.encode(data);
            if encoded.len() <= 512 {
                sdp.insert_str(at + 1, &format!("{}{encoded}\r\n", Self::ATTRIBUTE));
            }
        }
    }

    pub fn from_sdp(sdp: &str) -> Option<Self> {
        let mut entries = sdp
            .lines()
            .take_while(|line| !line.starts_with("m="))
            .filter_map(|line| line.strip_prefix(Self::ATTRIBUTE));
        let text = entries.next()?;
        if text.len() > 512 || entries.next().is_some() {
            return None;
        }
        let data = URL_SAFE_NO_PAD.decode(text).ok()?;
        let peer: Self = serde_json::from_slice(&data).ok()?;
        Some(Self::new(&peer.label, &peer.code))
    }
}

fn default_video_enabled() -> bool {
    true
}

#[cfg(test)]
mod file_profile_tests {
    use super::*;

    #[test]
    fn an_engine_mismatch_must_not_include_a_grant_or_an_engine() {
        let mut answer = DesktopAnswer {
            sdp: NATIVE_DESCRIPTION.into(),
            grant: Grant::View,
            resume: String::new(),
            capabilities: None,
            remote: None,
            video_enabled: true,
        };
        let mut ext = TransportCapabilities::rejected(TransportRejection::EngineMismatch);
        assert!(answer.rejection_only(&ext));
        answer.grant = Grant::Control;
        assert!(!answer.rejection_only(&ext));
        answer.grant = Grant::View;
        answer.resume = "x".repeat(43);
        assert!(!answer.rejection_only(&ext));
        answer.resume.clear();
        answer.capabilities = Some(Capabilities::CLIPBOARD);
        assert!(!answer.rejection_only(&ext));
        answer.capabilities = None;
        ext.transport_engines.push("webrtc".into());
        assert!(!answer.rejection_only(&ext));
    }

    #[test]
    fn desktop_approval_errors_apply_to_video_and_standalone_shell() {
        let mut offer: DesktopOffer = serde_json::from_str(
            r#"{"sdp":"v=0\r\nm=video\r\n","request_input":false,"resume":null}"#,
        )
        .unwrap();
        assert!(!offer.supports_approval_errors());
        offer.advertise_approval_errors();
        assert!(offer.supports_approval_errors());
        assert!(!offer.supports_file_errors());
        offer.video_enabled = false;
        assert!(!offer.supports_approval_errors());
        offer.capabilities = Some(Capabilities::SHELL);
        assert!(offer.supports_approval_errors());
        offer.capabilities = Some(Capabilities::SHELL.with(Capabilities::FILE_READ));
        assert!(!offer.supports_approval_errors());
    }

    #[test]
    fn desktop_manager_requires_unambiguous_session_attributes() {
        let mut offer: DesktopOffer = serde_json::from_str(
            r#"{"sdp":"v=0\r\nm=application\r\n","request_input":false,"resume":null}"#,
        )
        .unwrap();
        offer.video_enabled = false;
        assert_eq!(offer.file_parent(), Ok(None));
        assert!(!offer.supports_file_changes());
        offer.advertise_file_policy(Some(123));
        assert!(offer.supports_file_changes());
        assert_eq!(offer.file_parent(), Ok(Some(123)));
        offer.video_enabled = true;
        assert!(offer.file_parent().is_err());
        offer.video_enabled = false;
        offer.advertise_file_policy(Some(123));
        assert!(offer.file_parent().is_err());
        let mut answer = DesktopAnswer {
            sdp: "v=0\r\nm=application\r\n".into(),
            grant: Grant::Control,
            video_enabled: true,
            resume: String::new(),
            capabilities: None,
            remote: None,
        };
        let hint = Some((123, Capabilities::FILE_READ));
        answer.advertise_file_policy(false, hint);
        assert_eq!(answer.manager(), hint);
        answer.grant = Grant::View;
        assert_eq!(answer.manager(), None);
        answer.grant = Grant::Control;
        answer.advertise_file_policy(false, hint);
        assert_eq!(answer.manager(), None);
    }

    #[test]
    fn quick_files_is_scoped_to_a_control_offer() {
        let mut offer:DesktopOffer=serde_json::from_str(
            r#"{"sdp":"v=0\r\nm=application\r\n","request_input":true,"resume":null,"capabilities":51}"#
        ).unwrap();
        assert!(!offer.requests_quick_files());
        offer.advertise_quick_files();
        assert!(offer.requests_quick_files());
        offer.request_input = false;
        assert!(!offer.requests_quick_files());
        offer.request_input = true;
        offer.capabilities = Some(Capabilities::FILE_READ);
        assert!(!offer.requests_quick_files());
        offer.capabilities = Some(Capabilities::CLIPBOARD);
        offer.video_enabled = false;
        assert!(!offer.requests_quick_files());
    }

    #[test]
    fn file_errors_are_opt_in_and_only_for_file_offers() {
        let mut offer: DesktopOffer = serde_json::from_str(
            r#"{"sdp":"v=0\r\nm=application\r\n","request_input":false,"resume":null}"#,
        )
        .unwrap();
        offer.advertise_file_errors();
        assert_eq!(offer.sdp, "v=0\r\nm=application\r\n");
        offer.video_enabled = false;
        assert!(!offer.supports_file_errors());
        offer.advertise_file_errors();
        assert!(offer.supports_file_errors());
        offer.video_enabled = true;
        assert!(!offer.supports_file_errors());
        offer.video_enabled = false;
        offer.sdp = "v=0\r\nm=application\r\na=x-nexdesk-file-errors:1\r\n".into();
        assert!(!offer.supports_file_errors());
    }

    #[test]
    fn file_operations_are_opt_in_and_do_not_change_the_answer_schema()
    -> Result<(), serde_json::Error> {
        let mut answer = DesktopAnswer {
            sdp: "v=0\r\nm=application\r\n".into(),
            grant: Grant::View,
            resume: String::new(),
            capabilities: None,
            remote: None,
            video_enabled: true,
        };
        answer.advertise_file_ops();
        assert!(!answer.advertises(DesktopAnswer::FILE_OPS_V2));
        assert!(!answer.advertises(DesktopAnswer::CANCEL_RESULT));
        answer.capabilities = Some(Capabilities::FILE_READ);
        assert!(!answer.advertises(DesktopAnswer::FILE_OPS_V2));
        answer.advertise_file_ops();
        let parsed: DesktopAnswer = serde_json::from_slice(&serde_json::to_vec(&answer)?)?;
        assert!(parsed.advertises(DesktopAnswer::FILE_OPS_V2));
        assert!(parsed.advertises(DesktopAnswer::CANCEL_RESULT));
        answer.sdp = "v=0\r\na=x-nexdesk-file-ops:2\r\nm=application\r\n".into();
        assert!(answer.advertises(DesktopAnswer::FILE_OPS_V2));
        assert!(!answer.advertises(DesktopAnswer::CANCEL_RESULT));
        Ok(())
    }

    #[test]
    fn legacy_offers_and_answers_enable_video_and_only_file_mode_emits_the_flag() {
        let offer_json = r#"{"sdp":"fixture","request_input":false,"resume":null}"#;
        let mut offer: DesktopOffer = serde_json::from_str(offer_json).unwrap();
        assert!(offer.video_enabled);
        assert_eq!(serde_json::to_string(&offer).unwrap(), offer_json);
        offer.video_enabled = false;
        let encoded = serde_json::to_value(offer).unwrap();
        assert_eq!(encoded["video_enabled"], false);
        assert!(
            !serde_json::from_value::<DesktopOffer>(encoded)
                .unwrap()
                .video_enabled
        );
        let answer_json = r#"{"sdp":"fixture","grant":"view","resume":"token"}"#;
        let answer: DesktopAnswer = serde_json::from_str(answer_json).unwrap();
        assert!(answer.video_enabled);
        assert_eq!(serde_json::to_string(&answer).unwrap(), answer_json);
    }
}

fn video_enabled(value: &bool) -> bool {
    *value
}

pub struct ConnectedDesktop {
    pub pairing_version: u8,
    pub credential: CredentialKind,
    pub connection: DesktopConnection,
    pub grant: Grant,
    pub resume: Zeroizing<String>,
    pub capabilities: Option<Capabilities>,
    pub file_ops_v2: bool,
    pub file_block_size: usize,
    pub file_changes: bool,
    pub manager: Option<(u64, Capabilities)>,
    pub cancel_reports_commit: bool,
}

pub struct DesktopConnection {
    pub identity: HostIdentity,
    pub view: DesktopView,
    pub webrtc_fallback: bool,
    pub native_fallback_reason: Option<NativeFallbackReason>,
    pub video_enabled: bool,
}

#[derive(Clone, Copy)]
pub struct DesktopRequest<'a> {
    pub file_parent: Option<u64>,
    pub delivery: &'a [(String, Option<u64>)],
    pub input: bool,
    pub resume: Option<&'a str>,
    pub capabilities: Option<Capabilities>,
    pub controller: Option<&'a ControllerKey>,
    pub force_relay: bool,
    pub system_cursor: bool,
    pub transport_engine: TransportPreference,
    pub prefer_hardware_decode: bool,
    pub start_chroma_444: bool,
    pub native_diagnostics: Option<&'a NativeDiagnostics>,
    pub file_transfer_peer: Option<&'a FileTransferPeer>,
    pub video_enabled: bool,
}

enum PreparedTransport {
    Native(PendingNative),
    #[cfg(feature = "webrtc")]
    WebRtc(Box<ControllerOffer>),
}

impl PreparedTransport {
    fn native_key(
        &self,
        pairing: &ClientConfirmation,
    ) -> Result<Option<NativeSessionKey>, SessionError> {
        match self {
            Self::Native(_) => pairing
                .native_session_key()
                .map(Some)
                .ok_or(SessionError::Native(
                    NativeFallbackReason::NegotiationFailed,
                )),
            #[cfg(feature = "webrtc")]
            Self::WebRtc(_) => Ok(None),
        }
    }

    fn offer_error(&self, error: SessionError, options: DesktopRequest<'_>) -> SessionError {
        // Legacy hosts reject unknown file-only capabilities as a malformed
        // offer (400). Neither transport can prove the peer's version from
        // that response. Report the unconfirmed mode and never retry as write.
        if !options.video_enabled
            && options.capabilities == Some(Capabilities::FILE_DROP)
            && matches!(error, SessionError::InvalidResponse)
        {
            return SessionError::FileDropUnconfirmed;
        }
        if matches!(self, Self::Native(_))
            && matches!(
                error,
                SessionError::Unsupported | SessionError::InvalidResponse
            )
        {
            return NativeFallbackReason::NegotiationFailed.into();
        }
        error
    }
}

fn check_transport(engine: TransportPreference) -> Result<(), SessionError> {
    match engine {
        TransportPreference::NativeUdp if !TransportPreference::NATIVE_SUPPORTED => {
            Err(SessionError::NativeUnavailable)
        }
        TransportPreference::WebRtc if !cfg!(feature = "webrtc") => {
            Err(SessionError::WebRtcUnavailable)
        }
        _ => Ok(()),
    }
}

async fn prepare_transport(
    options: DesktopRequest<'_>,
    route: Option<(IceOptions, bool)>,
    loopback: bool,
) -> Result<PreparedTransport, SessionError> {
    match options.transport_engine {
        TransportPreference::NativeUdp => Ok(PreparedTransport::Native(
            gather_native(
                async {
                    if options.video_enabled {
                        nexdesk_media::native_decode_capabilities_for(
                            options.prefer_hardware_decode,
                        )
                        .await
                    } else {
                        // Native ICE requires a codec identifier even on data-only links.
                        (vec![nexdesk_media::Codec::H264], false)
                    }
                },
                route.map_or(IceOptions::Lan, |(ice, _)| ice),
                loopback,
                options.start_chroma_444,
                options.native_diagnostics,
            )
            .await?,
        )),
        #[cfg(feature = "webrtc")]
        TransportPreference::WebRtc => {
            let relay_only = route.as_ref().is_some_and(|(ice, _)| {
                matches!(
                    ice,
                    IceOptions::Routed {
                        relay_only: true,
                        ..
                    }
                )
            });
            let (ice, extended, shell) = route.map_or(
                (IceOptions::Lan, options.capabilities.is_some(), false),
                |(ice, shell)| (ice, true, shell),
            );
            let offer = if options.video_enabled {
                ControllerOffer::remote_desktop(
                    ice,
                    extended,
                    shell,
                    options.prefer_hardware_decode,
                )
                .await
            } else {
                ControllerOffer::file_transfer(ice).await
            }
            .map_err(|error| match error {
                MediaError::IceTimeout if relay_only => SessionError::RelayUnavailable,
                error => error.into(),
            })?;
            Ok(PreparedTransport::WebRtc(Box::new(
                offer.with_system_cursor(options.system_cursor),
            )))
        }
        #[cfg(not(feature = "webrtc"))]
        TransportPreference::WebRtc => Err(SessionError::WebRtcUnavailable),
    }
}

async fn gather_native(
    decoder: impl Future<Output = (Vec<nexdesk_media::Codec>, bool)>,
    ice: IceOptions,
    loopback: bool,
    start_chroma_444: bool,
    diagnostics: Option<&NativeDiagnostics>,
) -> Result<PendingNative, NativeFallbackReason> {
    let diagnostics = diagnostics.cloned().unwrap_or_default();
    let capabilities = async {
        let (codecs, chroma_444) = decoder.await;
        if codecs.is_empty() {
            let reason = NativeFallbackReason::NoCommonCodec;
            diagnostics.fail_if_empty(reason.code(), "No local Native UDP decoder is available.");
            return Err(reason);
        }
        Ok((codecs, chroma_444))
    };
    let (capabilities, pending) = tokio::join!(
        capabilities,
        PendingNative::gather_with_diagnostics(ice, loopback, diagnostics.clone()),
    );
    let (codecs, chroma_444) = match capabilities {
        Ok(value) => value,
        Err(reason) => {
            if let Ok(pending) = pending {
                pending.close().await;
            }
            return Err(reason);
        }
    };
    let mut pending = pending?;
    pending.set_codecs(codecs);
    pending.candidates.chroma_444 = chroma_444;
    pending.candidates.disable_444_on_start = chroma_444 && !start_chroma_444;
    Ok(pending)
}

fn desktop_sdp(
    transport: &PreparedTransport,
    options: DesktopRequest<'_>,
) -> Result<Zeroizing<String>, SessionError> {
    match transport {
        PreparedTransport::Native(pending) => {
            let mut sdp = Zeroizing::new(NATIVE_DESCRIPTION.to_owned());
            advertise_stream(&mut sdp);
            nexdesk_media::advertise_native_media(
                &mut sdp,
                options.video_enabled && options.system_cursor,
                options.video_enabled && options.capabilities.is_some(),
            );
            TransportCapabilities::native(pending.candidates.clone())
                .advertise(&mut sdp)
                .ok_or(SessionError::Native(
                    NativeFallbackReason::NativeStartupFailed,
                ))?;
            Ok(sdp)
        }
        #[cfg(feature = "webrtc")]
        PreparedTransport::WebRtc(offer) => Ok(Zeroizing::new(offer.sdp().to_owned())),
    }
}

pub async fn connect_desktop<F: Future<Output = bool>>(
    address: SocketAddr,
    code: impl Into<ConnectionSecret>,
    trusted_host: impl Into<LanTrust>,
    options: DesktopRequest<'_>,
    confirm_identity: impl FnOnce(HostIdentity) -> F,
    waiting_for_consent: impl FnOnce(),
) -> Result<ConnectedDesktop, SessionError> {
    check_transport(options.transport_engine)?;
    let http = client()?;
    let trust = trusted_host.into();
    let base = format!("http://{address}");
    let capabilities = options.capabilities;
    let (path, scope) = if capabilities.is_some() {
        ("m3", PairingScope::Collaboration)
    } else {
        ("m2", PairingScope::Desktop)
    };
    let code = code.into();
    let pair = async {
        let url = format!("{base}/{path}/pair/start");
        let (client, request) = ClientPairing::start_automatic(code.clone(), scope)?;
        let (client, challenge): (_, LoginChallenge) = match post(&http, &url, &request, None).await
        {
            // Old axum hosts reject unknown JSON fields before admission.
            // Never try a second credential after receiving a challenge or a 401.
            Err(SessionError::ProtocolUpgrade) => {
                // Check before constructing a request that reveals the credential kind.
                trust.check_version(None)?;
                let (legacy, request) = ClientPairing::start_in(code, scope)?;
                (legacy, post(&http, &url, &request, None).await?)
            }
            result => (client, result?),
        };
        let version = trust.check_version(challenge.proof_version)?;
        let pairing = confirm_peer(client, challenge, trust.identity).await?;
        if !confirm_identity(pairing.identity).await {
            return Err(SessionError::Unconfirmed);
        }
        Ok((pairing, version))
    };
    // LAN preparation only binds local sockets and probes local codecs. The
    // media offer leaves this process after the host identity is confirmed.
    let ((pairing, version), transport) = tokio::try_join!(
        pair,
        prepare_transport(options, None, address.ip().is_loopback()),
    )?;
    let peer = (pairing.identity, pairing.credential, version);
    let native_key = transport.native_key(&pairing)?;
    let (proof, answer_key) =
        protect_desktop(&desktop_sdp(&transport, options)?, pairing, options, None)?;
    waiting_for_consent();
    let response: ProtectedAnswer = post(
        &http,
        &format!("{base}/{path}/pair/finish"),
        &proof,
        Some(Duration::from_secs(40)),
    )
    .await
    .map_err(|error| transport.offer_error(error, options))?;
    finish_desktop(
        transport, native_key, answer_key, response, peer, options, None,
    )
    .await
}

/// Shared fallback policy for an authenticated native attempt. The caller
/// must still enforce engine choice, feature availability and a single retry.
pub fn may_switch_to_webrtc(
    error: &SessionError,
    finish_sent: bool,
    directory: bool,
    known_webrtc: impl FnOnce() -> bool,
) -> bool {
    // For a native offer only, TransportMismatch is a protected pre-approval
    // rejection. A missing reply, ambiguous 403 or media failure is not.
    match error {
        SessionError::TransportMismatch => finish_sent,
        // TURN is available only via authenticated directory pairing. UDP
        // connectivity checks can fail after Finish, unlike local gathering.
        SessionError::Native(NativeFallbackReason::UnsupportedTurnTransport) => directory,
        SessionError::Native(
            NativeFallbackReason::LocalGatherFailed
            | NativeFallbackReason::LocalGatherTimeout
            | NativeFallbackReason::NoCommonCodec,
        ) => !finish_sent && known_webrtc(),
        _ => false,
    }
}

/// Routed clients without a reconnect loop. A local TURN incompatibility
/// reuses the verified route. A protected engine mismatch needs a new route
/// pinned to the same identity, with exactly the same scope and relay policy.
pub async fn connect_routed_with_fallback(
    (origin, device): (ServerOrigin, DeviceId),
    code: ConnectionSecret,
    trusted_host: Option<HostIdentity>,
    mut options: DesktopRequest<'_>,
    automatic: bool,
    confirm_identity: impl AsyncFnOnce(HostIdentity) -> bool,
    waiting_for_consent: impl FnOnce(),
) -> Result<ConnectedDesktop, SessionError> {
    check_transport(options.transport_engine)?;
    let directory = DirectoryClient::new(origin.clone()).map_err(directory_error)?;
    let mut allow_retry = automatic
        && cfg!(feature = "webrtc")
        && options.transport_engine == TransportPreference::NativeUdp
        && options.resume.is_none()
        && options.file_parent.is_none();
    let mut verified = None;
    let mut finish_sent = false;
    let accepted = &mut verified;
    let mut result = connect_directory_attempt(
        (directory, device.clone()),
        code.clone(),
        trusted_host,
        &mut options,
        |identity| async move {
            if !confirm_identity(identity).await {
                return false;
            }
            *accepted = Some(identity);
            true
        },
        || {
            finish_sent = true;
            waiting_for_consent();
        },
        || std::mem::take(&mut allow_retry),
    )
    .await;
    if let Ok(session) = &mut result
        && session.connection.view.engine() == nexdesk_media::TransportEngine::WebRtc
        && options.transport_engine == TransportPreference::NativeUdp
    {
        session.connection.webrtc_fallback = true;
        session.connection.native_fallback_reason =
            Some(NativeFallbackReason::UnsupportedTurnTransport);
    }
    let (Err(error), Some(identity)) = (&result, verified) else {
        return result;
    };
    if !allow_retry || !may_switch_to_webrtc(error, finish_sent, true, || false) {
        return result;
    }
    options.transport_engine = TransportPreference::WebRtc;
    let mut connected = connect_routed(
        origin,
        device,
        code,
        Some(identity),
        options,
        |next| std::future::ready(next == identity),
        || {},
    )
    .await?;
    connected.connection.webrtc_fallback = true;
    if let SessionError::Native(reason) = error {
        connected.connection.native_fallback_reason = Some(*reason);
    }
    Ok(connected)
}

pub async fn connect_routed<F: Future<Output = bool>>(
    origin: ServerOrigin,
    device: DeviceId,
    code: impl Into<ConnectionSecret>,
    trusted_host: Option<HostIdentity>,
    options: DesktopRequest<'_>,
    confirm_identity: impl FnOnce(HostIdentity) -> F,
    waiting_for_consent: impl FnOnce(),
) -> Result<ConnectedDesktop, SessionError> {
    let directory = DirectoryClient::new(origin).map_err(directory_error)?;
    connect_via_directory(
        directory,
        device,
        code,
        trusted_host,
        options,
        confirm_identity,
        waiting_for_consent,
    )
    .await
}

pub async fn connect_via_directory<F: Future<Output = bool>>(
    directory: DirectoryClient,
    device: DeviceId,
    code: impl Into<ConnectionSecret>,
    trusted_host: Option<HostIdentity>,
    options: DesktopRequest<'_>,
    confirm_identity: impl FnOnce(HostIdentity) -> F,
    waiting_for_consent: impl FnOnce(),
) -> Result<ConnectedDesktop, SessionError> {
    connect_via_directory_with_fallback(
        (directory, device),
        code,
        trusted_host,
        options,
        confirm_identity,
        waiting_for_consent,
        || false,
    )
    .await
}

/// Before Finish a local TURN failure can reuse the verified route and ICE
/// credentials. Only the caller knows whether the user allows a second engine.
pub async fn connect_via_directory_with_fallback<F: Future<Output = bool>>(
    (directory, device): (DirectoryClient, DeviceId),
    code: impl Into<ConnectionSecret>,
    trusted_host: Option<HostIdentity>,
    mut options: DesktopRequest<'_>,
    confirm_identity: impl FnOnce(HostIdentity) -> F,
    waiting_for_consent: impl FnOnce(),
    switch_to_webrtc: impl FnOnce() -> bool,
) -> Result<ConnectedDesktop, SessionError> {
    connect_directory_attempt(
        (directory, device),
        code,
        trusted_host,
        &mut options,
        confirm_identity,
        waiting_for_consent,
        switch_to_webrtc,
    )
    .await
}

async fn connect_directory_attempt<F: Future<Output = bool>>(
    (directory, device): (DirectoryClient, DeviceId),
    code: impl Into<ConnectionSecret>,
    trusted_host: Option<HostIdentity>,
    request: &mut DesktopRequest<'_>,
    confirm_identity: impl FnOnce(HostIdentity) -> F,
    waiting_for_consent: impl FnOnce(),
    switch_to_webrtc: impl FnOnce() -> bool,
) -> Result<ConnectedDesktop, SessionError> {
    let mut options = *request;
    let relay_required = &mut request.force_relay;
    check_transport(options.transport_engine)?;
    let remote = RemoteIdentity::new(directory.origin(), &device);
    let mut route = directory.open(&device).await.map_err(directory_error)?;
    let code = code.into();
    let (client, request) = if route.pairing.is_some() {
        ClientPairing::start_automatic(code.clone(), PairingScope::Directory)?
    } else {
        ClientPairing::start_in(code.clone(), PairingScope::Directory)?
    };
    let (client, challenge): (_, LoginChallenge) =
        match directory.pair(&route, PairStep::Start, &request).await {
            // Pre-upgrade agents reject the unknown field with 400 at deserialization.
            // A failed start consumes its route. Never downgrade a scoped route.
            Err(DirectoryError::BadRequest) if request.automatic() => {
                let replacement = directory.open(&device).await.map_err(directory_error)?;
                if replacement.pairing != route.pairing {
                    return Err(SessionError::ProtocolUpgrade);
                }
                route = replacement;
                let (legacy, request) = ClientPairing::start_in(code, PairingScope::Directory)?;
                (
                    legacy,
                    directory
                        .pair(&route, PairStep::Start, &request)
                        .await
                        .map_err(directory_error)?,
                )
            }
            result => (client, result.map_err(directory_error)?),
        };
    if challenge.proof_version != route.pairing {
        return Err(SessionError::InvalidResponse);
    }
    let pairing = confirm_peer(client, challenge, trusted_host).await?;
    let peer = (
        pairing.identity,
        pairing.credential,
        route.pairing.unwrap_or(1),
    );
    if !confirm_identity(peer.0).await {
        return Err(SessionError::Unconfirmed);
    }
    let mut ice = if route.pairing.is_some() {
        directory
            .pair(&route, PairStep::Authenticate, pairing.proof())
            .await
            .map_err(directory_error)?
    } else {
        route.ice.clone()
    };
    ice.relay_only |= options.force_relay;
    // A fresh route may add a restriction but cannot relax the first one.
    *relay_required = ice.relay_only;
    if !ice.valid_for(directory.origin()) {
        return Err(SessionError::RelayUnavailable);
    }
    let shell = options
        .capabilities
        .is_some_and(|bits| bits.includes(Capabilities::SHELL));
    let ice = ice_options(ice);
    // ServerOrigin only accepts cleartext HTTP for local development.
    let loopback = directory.origin().as_str().starts_with("http://");
    let transport = match prepare_transport(options, Some((ice.clone(), shell)), loopback).await {
        Err(SessionError::Native(NativeFallbackReason::UnsupportedTurnTransport))
            if cfg!(feature = "webrtc") && switch_to_webrtc() =>
        {
            options.transport_engine = TransportPreference::WebRtc;
            prepare_transport(options, Some((ice, shell)), loopback).await?
        }
        result => result?,
    };
    let native_key = transport.native_key(&pairing)?;
    let options = DesktopRequest {
        capabilities: Some(options.capabilities.unwrap_or_default()),
        ..options
    };
    let (proof, answer_key) = protect_desktop(
        &desktop_sdp(&transport, options)?,
        pairing,
        options,
        Some(&remote),
    )?;
    waiting_for_consent();
    let response = if route.pairing.is_some() {
        directory
            .pair(&route, PairStep::Finish, &proof.split().1)
            .await
    } else {
        directory.pair(&route, PairStep::Finish, &proof).await
    }
    .map_err(|error| transport.offer_error(directory_error(error), options))?;
    finish_desktop(
        transport,
        native_key,
        answer_key,
        response,
        peer,
        options,
        Some(&remote),
    )
    .await
}

pub fn ice_options(ice: IceConfiguration) -> IceOptions {
    IceOptions::Routed {
        servers: ice
            .servers
            .into_iter()
            .map(|server| IceServer {
                urls: server.urls,
                username: server.username,
                password: server.credential,
            })
            .collect(),
        relay_only: ice.relay_only,
    }
}

fn directory_error(error: DirectoryError) -> SessionError {
    match error {
        DirectoryError::Offline => SessionError::DeviceOffline,
        DirectoryError::Unreachable | DirectoryError::Proxy => SessionError::DirectoryUnavailable,
        DirectoryError::Declined => SessionError::Declined,
        DirectoryError::Rejected => SessionError::Rejected,
        DirectoryError::Busy => SessionError::Busy,
        DirectoryError::RateLimited => SessionError::DirectoryLimited,
        DirectoryError::Unavailable => SessionError::DirectoryUnavailable,
        DirectoryError::NotReady => SessionError::DirectoryNotReady,
        DirectoryError::ForwardUnavailable => SessionError::ForwardUnavailable,
        DirectoryError::Expired => SessionError::ResumeExpired,
        DirectoryError::UpgradeRequired => SessionError::ProtocolUpgrade,
        DirectoryError::Origin | DirectoryError::InvalidResponse | DirectoryError::BadRequest => {
            SessionError::InvalidResponse
        }
    }
}

async fn confirm_peer(
    client: ClientPairing,
    challenge: LoginChallenge,
    trusted_host: Option<HostIdentity>,
) -> Result<ClientConfirmation, SessionError> {
    tokio::task::spawn_blocking(move || client.authenticate(challenge, trusted_host))
        .await
        .map_err(|_| SessionError::Rejected)?
        .map_err(SessionError::from)
}

fn protect_desktop(
    sdp: &str,
    pairing: ClientConfirmation,
    options: DesktopRequest<'_>,
    remote: Option<&RemoteIdentity>,
) -> Result<(LoginConfirmation, SignalKey), SessionError> {
    let mut offer = DesktopOffer {
        delivery: options.delivery.to_vec(),
        sdp: sdp.to_owned(),
        request_input: options.input,
        resume: options.resume.map(str::to_owned),
        capabilities: options.capabilities,
        remote: remote.cloned(),
        controller_proof: None,
        video_enabled: options.video_enabled,
    };
    offer.advertise_quick_files();
    offer.advertise_file_policy(options.file_parent);
    offer.advertise_file_errors();
    offer.advertise_approval_errors();
    if (options.capabilities.is_some_and(Capabilities::any_files) || offer.requests_quick_files())
        && let Some(peer) = options.file_transfer_peer
    {
        peer.advertise(&mut offer.sdp);
    }
    if let Some((controller, binding)) = options.controller.zip(pairing.binding()) {
        offer.controller_proof = Some(
            controller
                .prove(binding, &pairing.proof().id, &offer)
                .map_err(|_| PairingError::Rejected)?,
        );
    }
    let payload =
        Zeroizing::new(serde_json::to_string(&offer).map_err(|_| PairingError::InvalidSignal)?);
    Ok(pairing.seal(&payload)?)
}

async fn finish_desktop(
    transport: PreparedTransport,
    native_key: Option<NativeSessionKey>,
    answer_key: SignalKey,
    response: ProtectedAnswer,
    (identity, credential, pairing_version): (HostIdentity, CredentialKind, u8),
    options: DesktopRequest<'_>,
    remote: Option<&RemoteIdentity>,
) -> Result<ConnectedDesktop, SessionError> {
    let clear = Zeroizing::new(answer_key.open(&response.answer)?);
    let answer: DesktopAnswer = serde_json::from_str(&clear)
        .map_err(|_| transport.offer_error(SessionError::InvalidResponse, options))?;
    if answer.remote.as_ref() != remote {
        return Err(SessionError::InvalidResponse);
    }
    let advertised = TransportCapabilities::from_sdp(&answer.sdp);
    if let Some(ext) = advertised.as_ref()
        && let Some(mut rejection) = ext.rejection_reason()
    {
        // A protected mismatch can start one new connection immediately.
        // Drain the previous allocation before handing that decision to FFI.
        match transport {
            PreparedTransport::Native(pending) => {
                // Older hosts report a generic remote gather failure. Use our
                // authenticated directory configuration to classify that path.
                if let TransportRejection::Native(reason) = &mut rejection {
                    *reason = pending.path_failure(*reason);
                }
                pending.close().await;
            }
            #[cfg(feature = "webrtc")]
            PreparedTransport::WebRtc(_) => {}
        }
        if !answer.rejection_only(ext) {
            return Err(SessionError::InvalidResponse);
        }
        return Err(match rejection {
            TransportRejection::EngineMismatch => SessionError::TransportMismatch,
            TransportRejection::Declined if options.video_enabled => SessionError::UserDeclined,
            TransportRejection::ApprovalTimeout if options.video_enabled => {
                SessionError::ApprovalTimeout
            }
            TransportRejection::Declined | TransportRejection::ApprovalTimeout => {
                SessionError::InvalidResponse
            }
            TransportRejection::WebRtcUnavailable => SessionError::WebRtcUnavailable,
            TransportRejection::WebRtcStartupFailed => MediaError::WebRtc.into(),
            TransportRejection::CaptureUnavailable => MediaError::CaptureUnavailable.into(),
            TransportRejection::Native(reason) => reason.into(),
            TransportRejection::Files(reason) if !options.video_enabled => reason.into(),
            TransportRejection::Files(_) => SessionError::InvalidResponse,
        });
    }
    if answer.video_enabled != options.video_enabled
        || answer.resume.len() != 43
        || (!options.input && answer.grant == Grant::Control)
        || match (options.capabilities, answer.capabilities) {
            (Some(requested), Some(grant)) => !requested.includes(grant),
            (None, None) => false,
            _ => true,
        }
    {
        return Err(SessionError::InvalidResponse);
    }
    let view = match transport {
        PreparedTransport::Native(pending) => {
            let key = native_key.ok_or(NativeFallbackReason::NegotiationFailed)?;
            let candidates = answer_native_candidates(advertised.as_ref())
                .map_err(|reason| pending.path_failure(reason))?
                .clone();
            finish_native(
                pending,
                key,
                candidates,
                &answer,
                options.prefer_hardware_decode,
            )
            .await?
        }
        #[cfg(feature = "webrtc")]
        PreparedTransport::WebRtc(offer) => {
            if !TransportCapabilities::allows(advertised.as_ref(), TransportPreference::WebRtc) {
                return Err(SessionError::TransportMismatch);
            }
            DesktopView::WebRtc(Box::new(offer.apply_answer(&answer.sdp).await?))
        }
    };
    Ok(ConnectedDesktop {
        pairing_version,
        credential,
        file_changes: !answer.video_enabled
            && answer
                .capabilities
                .is_some_and(|c| c.includes(Capabilities::FILE_WRITE))
            && answer.advertises(DesktopOffer::CHANGES),
        manager: answer.manager(),
        file_ops_v2: answer.advertises(DesktopAnswer::FILE_OPS_V2),
        file_block_size: file_block_size(&answer.sdp, options.transport_engine),
        cancel_reports_commit: answer.advertises(DesktopAnswer::CANCEL_RESULT),
        connection: DesktopConnection {
            identity,
            view,
            webrtc_fallback: false,
            native_fallback_reason: None,
            video_enabled: answer.video_enabled,
        },
        grant: answer.grant,
        resume: Zeroizing::new(answer.resume),
        capabilities: answer.capabilities,
    })
}

#[cfg(any(target_os = "windows", target_os = "macos"))]
async fn finish_native(
    pending: PendingNative,
    key: NativeSessionKey,
    candidates: crate::transport::NativeCandidates,
    answer: &DesktopAnswer,
    prefer_hardware_decode: bool,
) -> Result<DesktopView, SessionError> {
    use crate::native_ice::NativeStartupStage;
    // finish_desktop has authenticated the answer and validated its grant,
    // requested capabilities and transport. Rejections never reach this point.
    pending
        .diagnostics()
        .advance_startup(NativeStartupStage::Accepted);
    let link = pending
        .connect(candidates, key, crate::native_ice::Role::Controller)
        .await?;
    link.diagnostics
        .advance_startup(NativeStartupStage::IceSelected);
    let shell = answer
        .capabilities
        .is_some_and(|grant| grant.includes(Capabilities::SHELL));
    match DesktopView::native(
        link.clone(),
        answer.capabilities.is_some(),
        shell,
        &answer.sdp,
        prefer_hardware_decode,
        answer.video_enabled,
    )
    .await
    {
        Ok(view) => Ok(view),
        Err(error) => {
            let reason = match error {
                MediaError::VideoTimeout => NativeFallbackReason::FirstFrameTimeout,
                _ => NativeFallbackReason::NativeStartupFailed,
            };
            if link.diagnostics.latest().is_none() {
                link.diagnostics
                    .fail_if_empty(reason.code(), reason.to_string());
            }
            link.close().await;
            Err(reason.into())
        }
    }
}

#[cfg(not(any(target_os = "windows", target_os = "macos")))]
async fn finish_native(
    _pending: PendingNative,
    _key: NativeSessionKey,
    _candidates: crate::transport::NativeCandidates,
    _answer: &DesktopAnswer,
    _prefer_hardware_decode: bool,
) -> Result<DesktopView, SessionError> {
    Err(SessionError::NativeUnavailable)
}

fn answer_native_candidates(
    advertised: Option<&TransportCapabilities>,
) -> Result<&crate::transport::NativeCandidates, NativeFallbackReason> {
    let advertised = advertised.ok_or(NativeFallbackReason::NegotiationFailed)?;
    advertised
        .native_candidates()
        .ok_or(if advertised.native_gather_failed {
            NativeFallbackReason::RemoteGatherFailed
        } else if advertised.native_transport.is_some() {
            NativeFallbackReason::NoRemoteCandidates
        } else {
            NativeFallbackReason::RemoteUnsupported
        })
}

#[cfg(feature = "webrtc")]
pub async fn connect(
    address: SocketAddr,
    code: AccessCode,
    trusted_host: impl Into<LanTrust>,
) -> Result<ConnectedViewer, SessionError> {
    let trust = trusted_host.into();
    let http = client()?;
    let (client, request) = ClientPairing::start_in(code, PairingScope::Preview)?;
    let base = format!("http://{address}");
    let challenge: LoginChallenge =
        post(&http, &format!("{base}/m1/pair/start"), &request, None).await?;
    let pairing_version = trust.check_version(challenge.proof_version)?;
    let offer = ControllerOffer::new().await?;
    let sdp = offer.sdp().to_owned();
    let (proof, answer_key, identity) =
        tokio::task::spawn_blocking(move || client.confirm(challenge, trust.identity, &sdp))
            .await
            .map_err(|_| SessionError::Rejected)??;
    let response: ProtectedAnswer =
        post(&http, &format!("{base}/m1/pair/finish"), &proof, None).await?;
    let answer = answer_key.open(&response.answer)?;
    let view = DesktopView::WebRtc(Box::new(offer.apply_answer(&answer).await?));
    Ok(ConnectedViewer {
        identity,
        view,
        pairing_version,
    })
}

#[cfg(not(feature = "webrtc"))]
pub async fn connect(
    _address: SocketAddr,
    _code: AccessCode,
    _trusted_host: impl Into<LanTrust>,
) -> Result<ConnectedViewer, SessionError> {
    Err(SessionError::Unsupported)
}

fn client() -> Result<reqwest::Client, SessionError> {
    reqwest::Client::builder()
        .no_proxy()
        .redirect(reqwest::redirect::Policy::none())
        .timeout(Duration::from_secs(12))
        .build()
        .map_err(|_| SessionError::Unreachable)
}

async fn post<In: Serialize, Out: DeserializeOwned>(
    http: &reqwest::Client,
    url: &str,
    body: &In,
    deadline: Option<Duration>,
) -> Result<Out, SessionError> {
    let mut request = http
        .post(url)
        .header(PAIRING_HEADER, SCOPED_PAIRING_VERSION.to_string())
        .json(body);
    if let Some(deadline) = deadline {
        request = request.timeout(deadline);
    }
    let mut response = request
        .send()
        .await
        .map_err(|_| SessionError::Unreachable)?;
    match response.status().as_u16() {
        200 => {}
        401 => return Err(SessionError::Rejected),
        403 => return Err(SessionError::Declined),
        404 => return Err(SessionError::Unsupported),
        410 => return Err(SessionError::ResumeExpired),
        422 if url.ends_with("/pair/start") => return Err(SessionError::ProtocolUpgrade),
        429 | 503 => return Err(SessionError::Busy),
        _ => return Err(SessionError::InvalidResponse),
    }
    if response
        .content_length()
        .is_some_and(|length| length > HTTP_BODY_LIMIT as u64)
    {
        return Err(SessionError::InvalidResponse);
    }
    let mut bytes = Vec::new();
    while let Some(chunk) = response
        .chunk()
        .await
        .map_err(|_| SessionError::Unreachable)?
    {
        if chunk.len() > HTTP_BODY_LIMIT - bytes.len() {
            return Err(SessionError::InvalidResponse);
        }
        bytes.extend_from_slice(&chunk);
    }
    serde_json::from_slice(&bytes).map_err(|_| SessionError::InvalidResponse)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::pairing::HostPairing;

    #[test]
    fn route_errors_keep_the_server_reason() {
        assert!(matches!(
            directory_error(DirectoryError::Busy),
            SessionError::Busy
        ));
        assert!(matches!(
            directory_error(DirectoryError::RateLimited),
            SessionError::DirectoryLimited
        ));
        assert!(matches!(
            directory_error(DirectoryError::Unavailable),
            SessionError::DirectoryUnavailable
        ));
        assert!(matches!(
            directory_error(DirectoryError::ForwardUnavailable),
            SessionError::ForwardUnavailable
        ));
        assert!(matches!(
            directory_error(DirectoryError::NotReady),
            SessionError::DirectoryNotReady
        ));
    }

    #[tokio::test]
    async fn no_local_native_decoder_fails_the_selected_transport() {
        let diagnostics = NativeDiagnostics::default();
        let result = gather_native(
            async { (Vec::new(), false) },
            IceOptions::Lan,
            true,
            false,
            Some(&diagnostics),
        )
        .await;
        assert!(matches!(result, Err(NativeFallbackReason::NoCommonCodec)));
        assert_eq!(diagnostics.latest().unwrap().code, "no_common_codec");
    }

    #[test]
    fn file_stream_requires_native_and_an_exact_capability() {
        let mut sdp = NATIVE_DESCRIPTION.to_owned();
        assert_eq!(file_block_size(&sdp, TransportPreference::NativeUdp), 12288);
        advertise_stream(&mut sdp);
        assert_eq!(file_block_size(&sdp, TransportPreference::NativeUdp), 65536);
        assert_eq!(file_block_size(&sdp, TransportPreference::WebRtc), 12288);
        assert_eq!(
            file_block_size(
                &sdp.replace("65536", "131072"),
                TransportPreference::NativeUdp
            ),
            12288
        );
        assert_eq!(
            file_block_size(
                &format!("{NATIVE_DESCRIPTION}{FILE_STREAM}"),
                TransportPreference::NativeUdp
            ),
            12288
        );
    }

    #[test]
    fn distinguishes_missing_negotiation_from_remote_gather_failure() {
        assert!(matches!(
            answer_native_candidates(None),
            Err(NativeFallbackReason::NegotiationFailed)
        ));
        let fallback = TransportCapabilities::web_rtc_after_native_gather_failure();
        assert!(matches!(
            answer_native_candidates(Some(&fallback)),
            Err(NativeFallbackReason::RemoteGatherFailed)
        ));
    }

    #[test]
    fn desktop_offers_only_carry_the_controller_proof_after_negotiation()
    -> Result<(), Box<dyn std::error::Error>> {
        let code = b"T5kq8V";
        let host = HostPairing::enroll(&AccessCode::parse(code)?)?;
        let controller = ControllerKey::from_pkcs8(&ControllerKey::generate()?)?;
        let options = DesktopRequest {
            file_parent: None,
            input: true,
            resume: None,
            capabilities: Some(Capabilities::default()),
            controller: Some(&controller),
            force_relay: false,
            system_cursor: false,
            transport_engine: TransportPreference::NativeUdp,
            prefer_hardware_decode: true,
            start_chroma_444: true,
            native_diagnostics: None,
            file_transfer_peer: None,
            delivery: &[],
            video_enabled: true,
        };
        for scope in [PairingScope::Legacy, PairingScope::Collaboration] {
            let (client, request) =
                ClientPairing::start_in(AccessCode::parse(code)?, PairingScope::Collaboration)?;
            let (pending, challenge) = host.start_in(request, scope)?;
            let paired = client.authenticate(challenge, Some(host.identity()))?;
            let (confirmation, _) = protect_desktop("test desktop offer", paired, options, None)?;
            let (proof, offer) = confirmation.split();
            let challenge = proof.id.clone();
            let authenticated = pending.authenticate(proof)?;
            let (payload, _, binding) = authenticated.open_bound(offer)?;
            let mut offer: DesktopOffer = serde_json::from_str(&payload)?;
            if scope == PairingScope::Legacy {
                assert!(offer.controller_proof.is_none());
                assert!(
                    serde_json::to_value(&offer)?
                        .get("controller_proof")
                        .is_none()
                );
            } else {
                let proof = offer.controller_proof.take().expect("negotiated proof");
                let binding = binding.expect("scoped session binding");
                assert!(proof.verify(&binding, &challenge, &offer)?.is_some());
            }
        }
        Ok(())
    }
}
