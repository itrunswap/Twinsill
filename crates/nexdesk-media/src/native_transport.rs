use std::{
    future::Future,
    pin::Pin,
    sync::{Arc, atomic::AtomicU8},
};

use nexdesk_transport::{Endpoint, NativeDiagnostics};
use tokio::sync::watch;

#[cfg(feature = "webrtc")]
use crate::View;
#[cfg(any(target_os = "windows", target_os = "macos"))]
use crate::native_receive::NativeView;
use crate::{
    Codec, DesktopPipes, IcePathStats, MediaError, MediaStats, PeerConnectionState, PixelFrame,
    ReceivedSound, TransportEngine,
};

/// An authenticated ICE-selected UDP route carrying only NMP datagrams.
#[derive(Clone)]
pub struct NativeLink {
    pub endpoint: Arc<Endpoint>,
    pub path: IcePathStats,
    pub codec: Codec,
    /// Both peers advertised support for the Native UDP full-range frame flag.
    pub bt709_full: bool,
    /// Host NVENC, receiver NVDEC and full-range signaling are all available.
    pub chroma_444: bool,
    pub start_chroma_444: bool,
    pub diagnostics: NativeDiagnostics,
    pub ice_closed: watch::Receiver<()>,
}

impl NativeLink {
    /// Stop I/O before waiting for the ICE bridge to release its allocations.
    pub async fn close(&self) {
        self.endpoint.disconnect();
        let mut closed = self.ice_closed.clone();
        // An in-flight TURN transaction can outlive the media session. Its
        // cleanup remains owned by the ICE bridge when this wait ends.
        let _ = tokio::time::timeout(std::time::Duration::from_millis(500), closed.changed()).await;
    }

    #[cfg(any(target_os = "windows", target_os = "macos"))]
    pub(crate) fn connection_state(&self) -> PeerConnectionState {
        if self.endpoint.is_closed() {
            PeerConnectionState::Closed
        } else {
            PeerConnectionState::Connected
        }
    }

    #[cfg(any(target_os = "windows", target_os = "macos"))]
    pub(crate) fn media_stats(&self, sending: bool) -> MediaStats {
        let sample = self.endpoint.stats();
        let mut path = self.path.clone();
        path.rtt_ms = f64::from(sample.srtt_us) / 1000.0;
        let audio_packets = if sending {
            sample.audio_packets_sent
        } else {
            sample.audio_packets_received
        };
        MediaStats {
            transport_engine: TransportEngine::NativeUdp,
            chroma_444_available: self.chroma_444,
            audio_codec: (audio_packets > 0).then(|| "audio/opus".into()),
            audio_packets,
            loss_rate_permille: Some(if sending {
                sample.loss_rate_permille
            } else {
                sample.local_loss_rate_permille
            }),
            fec_recovered_shards: Some(sample.fec_recovered_shards),
            reliable_unacked_ms: Some(sample.reliable_unacked_ms),
            dropped_frames: sample.video_frames_dropped.min(u64::from(u32::MAX)) as u32,
            retransmitted_packets: Some(sample.video_retransmits),
            target_bitrate_bps: sending.then_some(u64::from(sample.target_bps)),
            ice: Some(path),
            ..MediaStats::default()
        }
    }
}

/// The first record on Native UDP's ordered control stream commits the engine
/// after the controller has decoded a picture. WebRTC never sees this record.
pub const NATIVE_ACTIVATE: &[u8] = b"NexDesk native-udp-v1 ready";
pub const NATIVE_FALLBACK_H264: &[u8] = b"NexDesk native-udp-v1 h264";

/// Starts after ICE selects a route. ScreenCaptureKit can spend up to two
/// seconds each on discovery, stream startup and its first capture. Leave a
/// further two seconds for codec startup, transport and decode.
pub const NATIVE_FIRST_FRAME_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(8);

pub async fn native_decode_capabilities() -> (Vec<Codec>, bool) {
    native_decode_capabilities_for(true).await
}

pub async fn native_decode_capabilities_for(prefer_hardware: bool) -> (Vec<Codec>, bool) {
    #[cfg(any(target_os = "windows", target_os = "macos"))]
    if !prefer_hardware {
        // H.264 is the portable software path. In particular, 4:4:4 needs NVDEC.
        return (vec![Codec::H264], false);
    }
    #[cfg(target_os = "windows")]
    {
        tokio::task::spawn_blocking(|| {
            (
                crate::windows_decode::native_codecs(),
                crate::windows_decode::supports_444(),
            )
        })
        .await
        .unwrap_or_else(|_| (vec![Codec::H264], false))
    }
    #[cfg(target_os = "macos")]
    {
        (
            tokio::task::spawn_blocking(crate::macos_decode::native_codecs)
                .await
                .unwrap_or_default(),
            false,
        )
    }
    #[cfg(not(any(target_os = "windows", target_os = "macos")))]
    {
        let _ = prefer_hardware;
        (Vec::new(), false)
    }
}

pub fn advertise_native_media(sdp: &mut String, system_cursor: bool, extended: bool) {
    if system_cursor {
        crate::channel::advertise(sdp, crate::channel::CURSOR_ATTRIBUTE);
    }
    if extended {
        crate::still::advertise(sdp);
    }
}

pub enum DesktopView {
    #[cfg(feature = "webrtc")]
    WebRtc(Box<View>),
    #[cfg(any(target_os = "windows", target_os = "macos"))]
    Native(Box<NativeView>),
    #[cfg(not(any(feature = "webrtc", target_os = "windows", target_os = "macos")))]
    Unavailable,
}

impl DesktopView {
    pub async fn close_native(&self) {
        match self {
            #[cfg(any(target_os = "windows", target_os = "macos"))]
            Self::Native(view) => view.link.close().await,
            #[cfg(feature = "webrtc")]
            Self::WebRtc(_) => {}
            #[cfg(not(any(feature = "webrtc", target_os = "windows", target_os = "macos")))]
            Self::Unavailable => {}
        }
    }

    #[cfg(any(target_os = "windows", target_os = "macos"))]
    pub async fn native(
        link: NativeLink,
        extended: bool,
        shell: bool,
        sdp: &str,
        prefer_hardware: bool,
        video_enabled: bool,
    ) -> Result<Self, MediaError> {
        NativeView::start(
            link,
            extended,
            shell,
            crate::still::advertised(sdp),
            prefer_hardware,
            video_enabled,
        )
        .await
        .map(|view| Self::Native(Box::new(view)))
    }

    pub fn engine(&self) -> TransportEngine {
        match self {
            #[cfg(feature = "webrtc")]
            Self::WebRtc(_) => TransportEngine::WebRtc,
            #[cfg(any(target_os = "windows", target_os = "macos"))]
            Self::Native(_) => TransportEngine::NativeUdp,
            #[cfg(not(any(feature = "webrtc", target_os = "windows", target_os = "macos")))]
            Self::Unavailable => TransportEngine::NativeUdp,
        }
    }

    pub fn take_pipes(&mut self) -> Option<DesktopPipes> {
        match self {
            #[cfg(feature = "webrtc")]
            Self::WebRtc(view) => view.take_pipes(),
            #[cfg(any(target_os = "windows", target_os = "macos"))]
            Self::Native(view) => view.pipes.take(),
            #[cfg(not(any(feature = "webrtc", target_os = "windows", target_os = "macos")))]
            Self::Unavailable => None,
        }
    }

    pub fn listen_sound(&mut self, _volume: Arc<AtomicU8>) -> Option<ReceivedSound> {
        match self {
            #[cfg(feature = "webrtc")]
            Self::WebRtc(view) => view.listen_sound(_volume),
            #[cfg(any(target_os = "windows", target_os = "macos"))]
            Self::Native(view) => Some(ReceivedSound::start_native(
                view.link.endpoint.clone(),
                _volume,
            )),
            #[cfg(not(any(feature = "webrtc", target_os = "windows", target_os = "macos")))]
            Self::Unavailable => None,
        }
    }

    pub async fn next_frame(&mut self) -> Result<Option<PixelFrame>, MediaError> {
        match self {
            #[cfg(feature = "webrtc")]
            Self::WebRtc(view) => view.next_frame().await,
            #[cfg(any(target_os = "windows", target_os = "macos"))]
            Self::Native(view) => view.next_frame().await,
            #[cfg(not(any(feature = "webrtc", target_os = "windows", target_os = "macos")))]
            Self::Unavailable => Err(MediaError::NativeTransport),
        }
    }

    pub fn connection_state(&self) -> PeerConnectionState {
        match self {
            #[cfg(feature = "webrtc")]
            Self::WebRtc(view) => view.connection_state(),
            #[cfg(any(target_os = "windows", target_os = "macos"))]
            Self::Native(view) => view.link.connection_state(),
            #[cfg(not(any(feature = "webrtc", target_os = "windows", target_os = "macos")))]
            Self::Unavailable => PeerConnectionState::Failed,
        }
    }

    pub fn has_ended(&self) -> bool {
        matches!(
            self.connection_state(),
            PeerConnectionState::Failed
                | PeerConnectionState::Closed
                | PeerConnectionState::Disconnected
        )
    }

    pub fn stats(&self) -> Pin<Box<dyn Future<Output = Result<MediaStats, MediaError>> + Send>> {
        match self {
            #[cfg(feature = "webrtc")]
            Self::WebRtc(view) => Box::pin(view.stats()),
            #[cfg(any(target_os = "windows", target_os = "macos"))]
            Self::Native(view) => Box::pin(std::future::ready(Ok(view.stats()))),
            #[cfg(not(any(feature = "webrtc", target_os = "windows", target_os = "macos")))]
            Self::Unavailable => Box::pin(std::future::ready(Err(MediaError::NativeTransport))),
        }
    }
}
