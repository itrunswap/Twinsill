use std::{
    collections::VecDeque,
    sync::{Arc, Mutex},
    time::Duration,
};

use nexdesk_transport::{NativeStartupStage, TransportStats, VideoCodec, VideoFrame};
use tokio::{
    runtime::Handle,
    sync::{Notify, mpsc, oneshot},
    time::timeout,
};

#[cfg(target_os = "macos")]
use crate::macos_receive as platform;
#[cfg(target_os = "windows")]
use crate::windows_receive as platform;
use crate::{
    Codec, ControlPipe, DesktopPipes, FrameSize, MediaError, MediaStats, NativeLink, PixelFrame,
    VideoColorSpace,
    native_send::METADATA_SIZE,
    native_transport::{NATIVE_ACTIVATE, NATIVE_FALLBACK_H264, NATIVE_FIRST_FRAME_TIMEOUT},
    still::StillReceiver,
};

const MAX_PENDING_PICTURES: usize = 32;

pub enum DecodeOutput {
    MoreInput,
    NeedsKeyFrame,
    /// The input was consumed and this output picture could not obtain a surface.
    #[cfg(target_os = "windows")]
    SurfaceBusy {
        timestamp_us: i64,
    },
    Frame {
        frame: PixelFrame,
        timestamp_us: i64,
        decode_us: u32,
        /// Submit the same access unit again if the decoder emitted older output first.
        consumed: bool,
    },
}

pub struct NativeView {
    pub(super) link: NativeLink,
    pub(super) pipes: Option<DesktopPipes>,
    first: Option<PixelFrame>,
    pictures: Arc<Pictures>,
    still: Option<StillReceiver>,
    scene: Option<(u32, FrameSize)>,
    exact: bool,
    _stop: Option<oneshot::Sender<()>>,
}

impl Drop for NativeView {
    fn drop(&mut self) {
        self.link.endpoint.disconnect();
    }
}

#[derive(Default)]
struct Pictures {
    state: Mutex<Decoded>,
    changed: Notify,
}

#[derive(Default)]
struct Decoded {
    latest: Option<(PixelFrame, Option<u32>)>,
    size: Option<FrameSize>,
    color: Option<&'static str>,
    decoded: u32,
    bytes: u64,
    decode_us: u32,
    #[cfg(target_os = "macos")]
    total_decode_us: u64,
    hardware: bool,
    chroma_444: bool,
    failed_444: bool,
    codec: Option<Codec>,
    startup: FirstPicture,
    ended: bool,
}

// Keep decoder errors across retries. Otherwise track whether the current
// prediction chain needs a new key frame or the decoder is processing input.
#[derive(Clone, Copy, Default, Eq, Ord, PartialEq, PartialOrd)]
enum FirstPicture {
    #[default]
    Waiting,
    Received,
    NeedsKeyFrame,
    Decoding,
    DecodeError,
    DecoderUnavailable,
}

impl FirstPicture {
    fn observe(self, next: Self) -> Self {
        match (self, next) {
            (Self::Decoding, Self::NeedsKeyFrame) => Self::NeedsKeyFrame,
            _ => self.max(next),
        }
    }

    fn failure(self, timed_out: bool, stats: &TransportStats) -> &'static str {
        match self {
            Self::DecoderUnavailable => "first_frame_decoder_unavailable",
            _ if !timed_out => "first_frame_closed",
            Self::DecodeError => "first_frame_decode_error",
            Self::Decoding => "first_frame_no_output",
            Self::NeedsKeyFrame => "first_frame_needs_keyframe",
            Self::Received => "first_frame_rejected",
            Self::Waiting if stats.video_frames_received > 0 => "first_frame_no_output",
            Self::Waiting if stats.packets_received > 0 => "first_frame_incomplete",
            Self::Waiting => "first_frame_no_packets",
        }
    }
}

impl Pictures {
    fn publish_decoded(
        &self,
        pending: &mut VecDeque<AccessUnitMetadata>,
        timestamp_us: i64,
        frame: PixelFrame,
        decode_us: u32,
        codec: Codec,
    ) -> Result<bool, MediaError> {
        let Some(metadata) = retire_picture(pending, timestamp_us) else {
            return Ok(false);
        };
        let (hardware, chroma_444) = platform::decoded_format(&frame);
        if (frame.width, frame.height) != (metadata.coded.width, metadata.coded.height)
            || frame.video_color_space() != metadata.color_space
            || chroma_444 != metadata.chroma_444
        {
            return Ok(false);
        }
        let frame = frame.visible_extent(metadata.visible);
        let mut state = self.state.lock().map_err(|_| MediaError::NativeTransport)?;
        state.hardware = hardware;
        state.chroma_444 = metadata.chroma_444;
        state.codec = Some(codec);
        state.size = Some(metadata.visible);
        state.color = Some(frame.color_conversion());
        state.decode_us = decode_us;
        #[cfg(target_os = "macos")]
        {
            state.total_decode_us = state.total_decode_us.saturating_add(u64::from(decode_us));
        }
        state.decoded = state.decoded.saturating_add(1);
        state.bytes = state.bytes.saturating_add(metadata.encoded_bytes);
        state.latest = Some((frame, metadata.scene));
        self.changed.notify_one();
        Ok(true)
    }
}

impl NativeView {
    pub(super) async fn start(
        link: NativeLink,
        extended: bool,
        shell: bool,
        still_rgb: bool,
        prefer_hardware: bool,
        video_enabled: bool,
    ) -> Result<Self, MediaError> {
        let pipes = DesktopPipes::native(&link.endpoint, extended, shell, video_enabled)?;
        let pictures = Arc::new(Pictures::default());
        if !video_enabled {
            if !pipes.control.send(NATIVE_ACTIVATE) {
                return Err(MediaError::NativeTransport);
            }
            return Ok(Self {
                link,
                pipes: Some(pipes),
                first: None,
                pictures,
                still: None,
                scene: None,
                exact: false,
                _stop: None,
            });
        }
        let still = (extended && still_rgb)
            .then(|| ControlPipe::native_still(&link.endpoint))
            .transpose()?
            .map(|pipe| StillReceiver::start(pipe, true));
        let (stop, stopped) = oneshot::channel();
        let runtime = Handle::current();
        let worker = pictures.clone();
        let receive_link = link.clone();
        let control = pipes
            .control
            .native_sender()
            .ok_or(MediaError::NativeTransport)?;
        std::thread::Builder::new()
            .name(platform::WORKER_NAME.into())
            .spawn(move || {
                runtime.block_on(decode_video(
                    &receive_link,
                    stopped,
                    &worker,
                    control,
                    prefer_hardware,
                ));
                if let Ok(mut state) = worker.state.lock() {
                    state.ended = true;
                }
                worker.changed.notify_one();
            })
            .map_err(MediaError::CaptureWorker)?;
        let mut view = Self {
            link,
            pipes: Some(pipes),
            first: None,
            pictures,
            still,
            scene: None,
            exact: false,
            _stop: Some(stop),
        };
        view.link
            .diagnostics
            .advance_startup(NativeStartupStage::FirstFrameWait);
        let started = tokio::time::Instant::now();
        let first = match timeout(NATIVE_FIRST_FRAME_TIMEOUT, view.next_frame()).await {
            Ok(Ok(Some(frame))) => frame,
            result => {
                let stats = view.link.endpoint.stats();
                let timed_out = result.is_err();
                let stage = view
                    .pictures
                    .state
                    .lock()
                    .map_err(|_| MediaError::NativeTransport)?
                    .startup;
                view.link.diagnostics.fail_terminal(
                    stage.failure(timed_out, &stats),
                    format!(
                        "packets={} frames={} dropped={} nacks={} key_requests={} elapsed_ms={}",
                        stats.packets_received,
                        stats.video_frames_received,
                        stats.video_frames_dropped,
                        stats.video_nacks_sent,
                        stats.keyframe_requests_sent,
                        started.elapsed().as_millis(),
                    ),
                );
                return Err(if timed_out {
                    MediaError::VideoTimeout
                } else {
                    MediaError::NativeTransport
                });
            }
        };
        view.link
            .diagnostics
            .advance_startup(NativeStartupStage::FirstFrameDecoded);
        view.link.diagnostics.note(
            "first_frame_decoded",
            format!(
                "controller decoded video elapsed_ms={}",
                started.elapsed().as_millis()
            ),
        );
        if view.link.endpoint.is_closed()
            || !view
                .pipes
                .as_ref()
                .is_some_and(|pipes| pipes.control.send(NATIVE_ACTIVATE))
        {
            view.link
                .diagnostics
                .fail_terminal("first_frame_activation_failed", "control queue unavailable");
            return Err(MediaError::NativeTransport);
        }
        view.link.diagnostics.note(
            "native_activation_queued",
            "controller queued video activation",
        );
        view.first = Some(first);
        Ok(view)
    }

    pub(super) async fn next_frame(&mut self) -> Result<Option<PixelFrame>, MediaError> {
        if self._stop.is_none() {
            return Ok(None);
        }
        if let Some(first) = self.first.take() {
            return Ok(Some(first));
        }
        loop {
            let wake = self.pictures.changed.notified();
            let decoded = {
                let mut state = self
                    .pictures
                    .state
                    .lock()
                    .map_err(|_| MediaError::NativeTransport)?;
                if state.latest.is_none() && state.ended {
                    return Ok(None);
                }
                state.latest.take()
            };
            if let Some((frame, id)) = decoded {
                let size = FrameSize {
                    width: frame.width,
                    height: frame.height,
                };
                self.scene = id.map(|id| (id, size));
                self.exact = false;
                if let Some(still) = &self.still {
                    still.set_scene(self.scene);
                    if let Some(exact) = still.matching(id, size) {
                        self.exact = true;
                        return Ok(Some(PixelFrame::exact(exact)));
                    }
                }
                return Ok(Some(frame));
            }
            if let Some(still) = &mut self.still {
                tokio::select! {
                    biased;
                    _ = wake => {}
                    changed = still.latest.changed() => {
                        if changed.is_err() { self.still = None; }
                        else if let Some((id, size)) = self.scene
                            && let Some(frame) = still.matching(Some(id), size) {
                            self.exact = true;
                            return Ok(Some(PixelFrame::exact(frame)));
                        }
                    }
                }
            } else {
                wake.await;
            }
        }
    }

    pub(super) fn stats(&self) -> MediaStats {
        let mut stats = self.link.media_stats(false);
        stats.still_rgb = Some(self.still.is_some());
        stats.still_scene = self.scene.map(|(id, _)| id);
        if let Ok(decoded) = self.pictures.state.lock() {
            stats.video_frames = decoded.decoded;
            stats.video_bytes = decoded.bytes;
            stats.frame_size = decoded.size;
            stats.video_codec = decoded.codec.map(|codec| codec.mime().into());
            stats.negotiated_codec = decoded.codec;
            stats.chroma_444_available &= !decoded.failed_444;
            stats.chroma_444 = decoded.chroma_444;
            if decoded.chroma_444 {
                stats.still_rgb = Some(false);
            }
            stats.encoded_format = match decoded.codec {
                Some(Codec::Hevc) if decoded.chroma_444 => Some("HEVC 4:4:4".into()),
                Some(Codec::Hevc) => Some("HEVC Main 4:2:0".into()),
                Some(Codec::Av1) => Some("AV1 Main 4:2:0".into()),
                _ => None,
            };
            stats.color_conversion = (if self.exact {
                Some(crate::pixels::EXACT_COLOR)
            } else {
                decoded.color
            })
            .map(str::to_owned);
            stats.decode_ms =
                (decoded.decode_us != 0).then(|| f64::from(decoded.decode_us) / 1000.0);
            #[cfg(target_os = "windows")]
            {
                stats.average_codec_ms = stats.decode_ms;
            }
            #[cfg(target_os = "macos")]
            {
                stats.average_codec_ms = (decoded.decoded > 0)
                    .then(|| decoded.total_decode_us as f64 / f64::from(decoded.decoded) / 1000.0);
            }
            if decoded.decoded > 0 {
                stats.codec_implementation =
                    Some(platform::implementation(decoded.hardware, decoded.chroma_444).into());
                stats.power_efficient = Some(decoded.hardware);
            }
        }
        stats
    }
}

#[derive(Clone, Copy)]
struct AccessUnitMetadata {
    coded: FrameSize,
    visible: FrameSize,
    timestamp_us: i64,
    scene: Option<u32>,
    encoded_bytes: u64,
    color_space: VideoColorSpace,
    chroma_444: bool,
}

fn retire_picture(
    pending: &mut VecDeque<AccessUnitMetadata>,
    timestamp_us: i64,
) -> Option<AccessUnitMetadata> {
    let index = pending
        .iter()
        .position(|metadata| metadata.timestamp_us == timestamp_us)?;
    // Outputs retire in presentation order, including pictures skipped due to
    // display backpressure. Newer accepted inputs still belong to the decoder.
    pending.drain(..=index).next_back()
}

struct AccessUnit<'a> {
    metadata: AccessUnitMetadata,
    payload: &'a [u8],
}

impl<'a> AccessUnit<'a> {
    fn parse(frame: &'a VideoFrame) -> Option<Self> {
        if !frame.flags.has_metadata {
            return None;
        }
        let (info, payload) = frame.data.split_first_chunk::<METADATA_SIZE>()?;
        let coded = FrameSize {
            width: u16::from_be_bytes([info[0], info[1]]).into(),
            height: u16::from_be_bytes([info[2], info[3]]).into(),
        };
        let visible = FrameSize {
            width: u16::from_be_bytes([info[4], info[5]]).into(),
            height: u16::from_be_bytes([info[6], info[7]]).into(),
        };
        let timestamp_us = i64::from_be_bytes(info[8..16].try_into().ok()?);
        let scene = u32::from_be_bytes(info[16..].try_into().ok()?);
        if payload.is_empty()
            || !(0..=i64::MAX / 10).contains(&timestamp_us)
            || !crate::capture::valid_size(coded.width, coded.height)
            || ((coded.width | coded.height) & 1) != 0
            || !crate::capture::valid_size(visible.width, visible.height)
            || (visible != coded && crate::desktop_capture::coded_size(visible) != coded)
            || (frame.flags.chroma_444 && frame.codec != VideoCodec::Hevc)
        {
            return None;
        }
        Some(Self {
            metadata: AccessUnitMetadata {
                coded,
                visible,
                timestamp_us,
                scene: (scene != 0).then_some(scene),
                encoded_bytes: payload.len() as u64,
                chroma_444: frame.flags.chroma_444,
                color_space: if frame.flags.bt709_full {
                    VideoColorSpace::Bt709Full
                } else {
                    VideoColorSpace::Bt601Studio
                },
            },
            payload,
        })
    }
}

async fn decode_video(
    link: &NativeLink,
    mut stopped: oneshot::Receiver<()>,
    pictures: &Pictures,
    control: mpsc::Sender<Vec<u8>>,
    prefer_hardware: bool,
) {
    let endpoint = &link.endpoint;
    let mut decoder: Option<(FrameSize, Codec, VideoColorSpace, bool, platform::Decoder)> = None;
    // Allow one new submission while an output may still match the oldest entry.
    let mut pending = VecDeque::with_capacity(MAX_PENDING_PICTURES + 1);
    let mut last_id: Option<u32> = None;
    let mut needs_idr = true;
    let mut selected = if prefer_hardware {
        link.codec
    } else {
        Codec::H264
    };
    let mut waiting_for_picture = None;
    let mut allow_444 = prefer_hardware && link.chroma_444;
    let mut startup = true;
    let mut first_packet = Some(std::time::Instant::now());
    while let Some(packet) = tokio::select! {
        biased;
        _ = &mut stopped => None,
        packet = endpoint.recv_video() => packet,
    } {
        if let Some(started) = first_packet.take() {
            link.diagnostics.note(
                "first_video_frame_received",
                format!("elapsed_ms={}", started.elapsed().as_millis()),
            );
        }
        // Skip all diagnostic locking once a picture has been published.
        let observe = move |stage| {
            if startup && let Ok(mut state) = pictures.state.lock() {
                state.startup = state.startup.observe(stage);
            }
        };
        observe(FirstPicture::Received);
        let Some(AccessUnit { metadata, payload }) = AccessUnit::parse(&packet) else {
            continue;
        };
        if packet.flags.bt709_full && !link.bt709_full {
            continue;
        }
        if metadata.chroma_444 && !allow_444 {
            continue;
        }
        let key = packet.flags.key_frame;
        let codec = match packet.codec {
            VideoCodec::H264 => Codec::H264,
            VideoCodec::Hevc => Codec::Hevc,
            VideoCodec::Av1 => Codec::Av1,
        };
        if !metadata.chroma_444 && codec != selected {
            if codec != Codec::H264 || !key {
                continue;
            }
            selected = Codec::H264;
            waiting_for_picture = None;
        }
        let advanced = codec != Codec::H264;
        let changed_format = decoder
            .as_ref()
            .is_none_or(|(size, current, color, chroma, _)| {
                *size != metadata.coded
                    || *current != codec
                    || *color != metadata.color_space
                    || *chroma != metadata.chroma_444
            });
        let gap = last_id.is_some_and(|last| last.wrapping_add(1) != packet.frame_id);
        if !key && (needs_idr || changed_format || gap) {
            observe(FirstPicture::NeedsKeyFrame);
            needs_idr = true;
            endpoint.request_keyframe();
            continue;
        }
        observe(FirstPicture::Decoding);
        if changed_format {
            drop(decoder.take());
            pending.clear();
            match platform::open(
                codec,
                metadata.coded,
                metadata.color_space,
                metadata.chroma_444,
                prefer_hardware,
            ) {
                Ok(next) if !advanced || next.hardware() => {
                    decoder = Some((
                        metadata.coded,
                        codec,
                        metadata.color_space,
                        metadata.chroma_444,
                        next,
                    ))
                }
                _ if advanced => {
                    observe(FirstPicture::DecodeError);
                    if control.try_send(NATIVE_FALLBACK_H264.to_vec()).is_ok() {
                        selected = Codec::H264;
                        if metadata.chroma_444 {
                            allow_444 = false;
                            if let Ok(mut state) = pictures.state.lock() {
                                state.failed_444 = true;
                            }
                        }
                    }
                    continue;
                }
                _ => {
                    observe(FirstPicture::DecoderUnavailable);
                    return;
                }
            }
        }
        let Some((_, _, _, _, active)) = &mut decoder else {
            break;
        };
        let mut consumed = false;
        let mut unusable = false;
        for _ in 0..3 {
            let decoded = active.push(payload, metadata.timestamp_us, key);
            if advanced && !active.hardware() {
                unusable = true;
                break;
            }
            match decoded {
                Ok(DecodeOutput::Frame {
                    frame,
                    timestamp_us,
                    decode_us,
                    consumed: accepted,
                }) => {
                    consumed = accepted;
                    if accepted {
                        pending.push_back(metadata);
                    }
                    let Ok(published) = pictures.publish_decoded(
                        &mut pending,
                        timestamp_us,
                        frame,
                        decode_us,
                        codec,
                    ) else {
                        return;
                    };
                    if published {
                        startup = false;
                        waiting_for_picture = None;
                    }
                    if consumed {
                        break;
                    }
                }
                Ok(DecodeOutput::MoreInput) => {
                    consumed = true;
                    pending.push_back(metadata);
                    if advanced
                        && waiting_for_picture
                            .get_or_insert_with(std::time::Instant::now)
                            .elapsed()
                            >= Duration::from_millis(750)
                    {
                        unusable = true;
                    }
                    break;
                }
                #[cfg(target_os = "windows")]
                Ok(DecodeOutput::SurfaceBusy { timestamp_us }) => {
                    consumed = true;
                    pending.push_back(metadata);
                    retire_picture(&mut pending, timestamp_us);
                    // Hardware is decoding. An occupied renderer must not
                    // trigger the stalled decoder or codec fallback path.
                    waiting_for_picture = None;
                    break;
                }
                Ok(DecodeOutput::NeedsKeyFrame) => {
                    observe(FirstPicture::NeedsKeyFrame);
                    break;
                }
                Err(MediaError::CodecUnavailable) if !advanced => {
                    observe(FirstPicture::DecoderUnavailable);
                    return;
                }
                Err(_) => {
                    observe(FirstPicture::DecodeError);
                    unusable = true;
                    break;
                }
            }
        }
        if advanced && unusable {
            if control.try_send(NATIVE_FALLBACK_H264.to_vec()).is_ok() {
                selected = Codec::H264;
                if metadata.chroma_444 {
                    allow_444 = false;
                    if let Ok(mut state) = pictures.state.lock() {
                        state.failed_444 = true;
                    }
                }
            }
            decoder = None;
            pending.clear();
            needs_idr = true;
            continue;
        }
        needs_idr = !consumed;
        if consumed {
            if pending.len() > MAX_PENDING_PICTURES {
                pending.pop_front();
            }
            last_id = Some(packet.frame_id);
        } else {
            // A failed MFT and a broken prediction chain both require a fresh IDR.
            decoder = None;
            pending.clear();
            endpoint.request_keyframe();
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_decoder_keyframe_request_survives_rejected_packets_until_retry() {
        use FirstPicture::*;
        let stats = TransportStats::default();
        let retry = Decoding.observe(NeedsKeyFrame).observe(Received);
        assert_eq!(retry.failure(true, &stats), "first_frame_needs_keyframe");
        assert_eq!(
            retry.observe(Decoding).failure(true, &stats),
            "first_frame_no_output"
        );
        assert_eq!(
            DecodeError.observe(NeedsKeyFrame).failure(true, &stats),
            "first_frame_decode_error"
        );
    }

    #[test]
    fn first_picture_diagnostics_only_infer_observed_stages() {
        let mut stats = TransportStats::default();
        assert_eq!(
            FirstPicture::Waiting.failure(true, &stats),
            "first_frame_no_packets"
        );
        stats.packets_received = 4;
        assert_eq!(
            FirstPicture::Waiting.failure(true, &stats),
            "first_frame_incomplete"
        );
        stats.video_frames_received = 1;
        assert_eq!(
            FirstPicture::Waiting.failure(true, &stats),
            "first_frame_no_output"
        );
        for (stage, reason) in [
            (FirstPicture::Received, "first_frame_rejected"),
            (FirstPicture::NeedsKeyFrame, "first_frame_needs_keyframe"),
            (FirstPicture::Decoding, "first_frame_no_output"),
            (FirstPicture::DecodeError, "first_frame_decode_error"),
        ] {
            assert_eq!(stage.failure(true, &stats), reason);
            assert_eq!(stage.failure(false, &stats), "first_frame_closed");
        }
        assert_eq!(
            FirstPicture::DecoderUnavailable.failure(false, &stats),
            "first_frame_decoder_unavailable",
        );
    }

    #[tokio::test]
    async fn closing_the_path_before_video_is_not_a_first_picture_timeout() {
        use nexdesk_transport::{Endpoint, EndpointConfig, NativeDiagnostics, Role};
        let (network, incoming) = mpsc::channel(16);
        let (outgoing, _peer) = mpsc::channel(16);
        let diagnostics = NativeDiagnostics::default();
        let endpoint = Endpoint::connect_datagrams_with_diagnostics(
            incoming,
            outgoing,
            [7; 32].into(),
            8,
            Role::Controller,
            EndpointConfig::default(),
            diagnostics.clone(),
        )
        .unwrap();
        let link = NativeLink {
            endpoint: Arc::new(endpoint),
            path: crate::IcePathStats {
                protocol: "udp".into(),
                relay_protocol: None,
                local_relay: None,
                local_scope: "local".into(),
                remote_scope: "local".into(),
                relayed: false,
                rtt_ms: 0.0,
            },
            codec: Codec::H264,
            bt709_full: false,
            chroma_444: false,
            start_chroma_444: false,
            diagnostics: diagnostics.clone(),
            ice_closed: tokio::sync::watch::channel(()).1,
        };
        drop(network);
        let result = NativeView::start(link, false, false, false, false, true).await;
        assert!(matches!(result, Err(MediaError::NativeTransport)));
        assert_eq!(diagnostics.latest().unwrap().code, "first_frame_closed");
        assert_eq!(
            diagnostics.startup_stage(),
            Some(NativeStartupStage::FirstFrameWait)
        );
    }

    #[tokio::test]
    async fn software_receive_only_advertises_portable_h264() {
        assert_eq!(
            crate::native_decode_capabilities_for(false).await,
            (vec![Codec::H264], false),
        );
    }

    #[test]
    fn delayed_and_busy_outputs_retire_the_matching_access_units() {
        let coded = FrameSize {
            width: 8,
            height: 8,
        };
        let previous = AccessUnitMetadata {
            coded,
            visible: FrameSize {
                width: 7,
                height: 6,
            },
            timestamp_us: 100,
            scene: Some(12),
            encoded_bytes: 123,
            color_space: VideoColorSpace::Bt601Studio,
            chroma_444: false,
        };
        let current = AccessUnitMetadata {
            visible: FrameSize {
                width: 8,
                height: 7,
            },
            timestamp_us: 200,
            scene: Some(13),
            encoded_bytes: 456,
            color_space: VideoColorSpace::Bt709Full,
            ..previous
        };
        let stale = AccessUnitMetadata {
            timestamp_us: 50,
            ..previous
        };
        let busy = AccessUnitMetadata {
            timestamp_us: 150,
            ..previous
        };
        let mut pending = VecDeque::from([stale, previous, busy, current]);
        let pictures = Pictures::default();
        let frame = PixelFrame::exact(crate::still::ExactFrame {
            id: 12,
            size: coded,
            rgba: Arc::new(vec![0; (coded.width * coded.height * 4) as usize]),
        });

        assert!(
            pictures
                .publish_decoded(&mut pending, previous.timestamp_us, frame, 400, Codec::H264)
                .unwrap()
        );
        let state = pictures.state.lock().unwrap();
        let (frame, scene) = state.latest.as_ref().expect("delayed frame is published");
        assert_eq!((frame.width, frame.height), (7, 6));
        assert_eq!(*scene, previous.scene);
        assert_eq!(state.size, Some(previous.visible));
        assert_eq!(state.decoded, 1);
        assert_eq!(state.bytes, previous.encoded_bytes);
        assert_eq!(
            retire_picture(&mut pending, busy.timestamp_us)
                .unwrap()
                .timestamp_us,
            busy.timestamp_us
        );
        assert_eq!(pending.len(), 1);
        assert_eq!(pending[0].timestamp_us, current.timestamp_us);
    }
}
