//! One capture worker owns the compression session. Only the compressed bytes
//! cross to the Native UDP actor, and no input surface outlives the encode call.
use crate::{
    CaptureRegion, CaptureTarget, Codec, FrameSize, MediaError, VideoColorSpace,
    annex_b::Format,
    capture::{CaptureFrame, CapturePacer, CaptureSettings, PROBE_HEIGHT, PROBE_WIDTH},
    event_capture::macos_capture,
    macos_decode::Image,
    native_send::{
        EncoderRate, METADATA_SIZE, NativeEncoderOutput, NativePicture, can_encode_video,
    },
};
use nexdesk_transport::{MAX_FRAME_BYTES, VideoFlags};
use std::{
    ffi::c_void,
    ptr::NonNull,
    sync::{
        OnceLock,
        atomic::Ordering::{AcqRel, Acquire, Relaxed},
    },
    time::{Duration, Instant},
};

#[repr(C)]
#[derive(Default)]
struct AccessUnit {
    length: usize,
    key_frame: bool,
}

unsafe extern "C" {
    fn nexdesk_vt_encode_hardware(encoder: *mut c_void) -> bool;
    fn nexdesk_vt_encode_probe(codec: u32) -> bool;
    fn nexdesk_vt_encode_open(
        codec: u32,
        width: u32,
        height: u32,
        fps: u32,
        full_range: bool,
        mean: u32,
        peak: u32,
    ) -> *mut c_void;
    fn nexdesk_vt_encode_rate(encoder: *mut c_void, mean: u32, peak: u32) -> bool;
    fn nexdesk_vt_encode_push(
        encoder: *mut c_void,
        input: *mut c_void,
        timestamp_us: i64,
        force_key_frame: bool,
        bytes: *mut u8,
        capacity: usize,
        output: *mut AccessUnit,
    ) -> i32;
    fn nexdesk_vt_encode_close(encoder: *mut c_void);
    fn nexdesk_vt_encode_pattern(
        width: u32,
        height: u32,
        full_range: bool,
        frame: u32,
    ) -> *mut c_void;
}

fn encoder_supported(format: Format) -> bool {
    // SAFETY: The bounded probe creates and releases its own session.
    unsafe { nexdesk_vt_encode_probe(format as u32) }
}

pub(crate) fn native_encoder_codecs() -> &'static [Codec] {
    static CODECS: OnceLock<Vec<Codec>> = OnceLock::new();
    CODECS.get_or_init(|| {
        // H.264 is also the post-negotiation recovery codec.
        if !encoder_supported(Format::H264) {
            return Vec::new();
        }
        if encoder_supported(Format::Hevc) {
            vec![Codec::Hevc, Codec::H264]
        } else {
            vec![Codec::H264]
        }
    })
}

#[derive(Clone, Copy, PartialEq, Eq)]
struct Configuration {
    codec: Codec,
    size: FrameSize,
    fps: u16,
    color: VideoColorSpace,
}

struct Encoder {
    handle: NonNull<c_void>,
    config: Configuration,
    rate: EncoderRate,
    last_update: Instant,
}

impl Encoder {
    fn open(config: Configuration, rate: EncoderRate) -> Result<Self, MediaError> {
        let format = match config.codec {
            Codec::H264 => Format::H264,
            Codec::Hevc => Format::Hevc,
            _ => return Err(MediaError::CodecUnavailable),
        };
        // SAFETY: This worker owns the returned session and never shares its handle.
        let handle = unsafe {
            nexdesk_vt_encode_open(
                format as u32,
                config.size.width,
                config.size.height,
                u32::from(config.fps),
                config.color == VideoColorSpace::Bt709Full,
                rate.mean,
                rate.peak,
            )
        };
        Ok(Self {
            handle: NonNull::new(handle).ok_or(MediaError::CodecUnavailable)?,
            config,
            rate,
            last_update: Instant::now(),
        })
    }

    fn hardware(&self) -> bool {
        // SAFETY: The worker owns this live session and its mode is immutable.
        unsafe { nexdesk_vt_encode_hardware(self.handle.as_ptr()) }
    }

    fn set_rate(&mut self, rate: EncoderRate) -> bool {
        // SAFETY: The compression session is idle on this same worker.
        if !unsafe { nexdesk_vt_encode_rate(self.handle.as_ptr(), rate.mean, rate.peak) } {
            return false;
        }
        self.rate = rate;
        self.last_update = Instant::now();
        true
    }

    fn encode(
        &mut self,
        frame: &Image,
        timestamp_us: i64,
        force_key: bool,
        bytes: &mut [u8],
    ) -> Result<Option<AccessUnit>, MediaError> {
        let mut output = AccessUnit::default();
        // SAFETY: The worker owns its session and writable output. The retained
        // pixel buffer is immutable through the call and held by VT as needed.
        let status = unsafe {
            nexdesk_vt_encode_push(
                self.handle.as_ptr(),
                frame.pixel_buffer(),
                timestamp_us,
                force_key,
                bytes.as_mut_ptr(),
                bytes.len(),
                &mut output,
            )
        };
        match status {
            0 if (1..=bytes.len()).contains(&output.length) => Ok(Some(output)),
            1 => Ok(None),
            _ => Err(MediaError::EncodeFailed),
        }
    }
}

impl Drop for Encoder {
    fn drop(&mut self) {
        // SAFETY: The worker owns this session; the native callback owns its
        // result independently through invalidation.
        unsafe { nexdesk_vt_encode_close(self.handle.as_ptr()) };
    }
}

struct Worker<'a> {
    output: &'a NativeEncoderOutput,
    settings: &'a CaptureSettings,
    pacer: &'a CapturePacer,
    encoder: Option<Encoder>,
    scratch: Vec<u8>,
    last_timestamp: i64,
    native_key_requests: u64,
    awaiting_key: bool,
    dropped_since: Option<Instant>,
}

impl<'a> Worker<'a> {
    fn new(
        output: &'a NativeEncoderOutput,
        settings: &'a CaptureSettings,
        pacer: &'a CapturePacer,
    ) -> Self {
        Self {
            output,
            settings,
            pacer,
            encoder: None,
            scratch: vec![0; MAX_FRAME_BYTES - METADATA_SIZE],
            last_timestamp: 0,
            native_key_requests: 0,
            awaiting_key: true,
            dropped_since: None,
        }
    }

    fn submit(&mut self, image: &Image, scene: Option<u32>) -> Result<bool, MediaError> {
        let endpoint = self
            .output
            .endpoint
            .upgrade()
            .ok_or(MediaError::NativeTransport)?;
        if endpoint.is_closed() {
            return Err(MediaError::NativeTransport);
        }
        let fps = self.settings.fps.load(Relaxed).clamp(1, 120);
        let transport = endpoint.stats();
        self.awaiting_key |= transport.keyframe_requests_received != self.native_key_requests;
        self.native_key_requests = transport.keyframe_requests_received;
        self.awaiting_key |= self.output.keyframe.swap(false, AcqRel);
        let cap = self
            .settings
            .encoder_bps
            .load(Relaxed)
            .min(transport.target_bps);
        let budget = transport.encoder_bitrate_bps(u32::from(fps)).min(cap);
        if budget == 0 {
            return Ok(false);
        }
        let rate = EncoderRate::new(budget, self.output.relayed);
        let mut config = Configuration {
            codec: if self.output.force_h264.load(Acquire) {
                Codec::H264
            } else {
                self.output.negotiated
            },
            size: image.size,
            color: image.color,
            fps,
        };
        let queued = endpoint.queued_video_frames();
        let result = self.encode(image, scene, config, rate, cap, queued);
        if result.is_err() && config.codec == Codec::Hevc {
            self.output.request_h264();
            self.output.diagnostics.note(
                "videotoolbox_hevc_fallback",
                "retrying VideoToolbox with H.264",
            );
            self.encoder = None;
            self.dropped_since = None;
            config.codec = Codec::H264;
            return self.encode(image, scene, config, rate, cap, queued);
        }
        result
    }

    fn encode(
        &mut self,
        image: &Image,
        scene: Option<u32>,
        config: Configuration,
        rate: EncoderRate,
        cap: u32,
        queued: usize,
    ) -> Result<bool, MediaError> {
        let changed = self
            .encoder
            .as_ref()
            .is_none_or(|encoder| encoder.config != config);
        if !can_encode_video(queued, self.awaiting_key || changed) {
            // An unsent capture never enters the reference chain.
            self.dropped_since = None;
            return Ok(false);
        }
        let rate_failed = self.encoder.as_mut().is_some_and(|encoder| {
            !changed
                && encoder
                    .rate
                    .needs_update(rate, cap, encoder.last_update.elapsed())
                && !encoder.set_rate(rate)
        });
        if changed || rate_failed {
            self.encoder = None;
            let encoder = Encoder::open(config, rate)?;
            self.output.vt_software.store(!encoder.hardware(), Relaxed);
            self.encoder = Some(encoder);
            self.awaiting_key = true;
        }
        let timestamp =
            (self.output.started.elapsed().as_micros() as i64).max(self.last_timestamp + 1);
        self.last_timestamp = timestamp;
        let encoder = self.encoder.as_mut().ok_or(MediaError::CodecUnavailable)?;
        let unit = encoder.encode(image, timestamp, self.awaiting_key, &mut self.scratch)?;
        let Some(unit) = unit else {
            self.awaiting_key = true;
            if self
                .dropped_since
                .get_or_insert_with(Instant::now)
                .elapsed()
                >= Duration::from_secs(2)
            {
                return Err(MediaError::EncodeFailed);
            }
            return Ok(false);
        };
        self.dropped_since = None;
        let sent = self
            .pacer
            .while_running(|| {
                self.output.publish(NativePicture {
                    payload: &self.scratch[..unit.length],
                    codec: config.codec,
                    flags: VideoFlags {
                        key_frame: unit.key_frame,
                        has_metadata: true,
                        bt709_full: config.color == VideoColorSpace::Bt709Full,
                        chroma_444: false,
                    },
                    coded: config.size,
                    visible: config.size,
                    timestamp_us: timestamp,
                    scene,
                })
            })
            .unwrap_or(false);
        // VideoToolbox may reference a frame the transport rejected.
        self.awaiting_key = !sent;
        Ok(sent)
    }
}

fn pattern(size: FrameSize, color: VideoColorSpace, sequence: u32) -> Result<Image, MediaError> {
    // SAFETY: The synthetic producer creates a validated, owned NV12 IOSurface.
    let image = unsafe {
        nexdesk_vt_encode_pattern(
            size.width,
            size.height,
            color == VideoColorSpace::Bt709Full,
            sequence,
        )
    };
    let buffer = NonNull::new(image).ok_or(MediaError::CaptureUnavailable)?;
    // SAFETY: The pattern generator transfers its reference to this worker.
    Ok(unsafe { Image::from_owned(buffer, size, color) })
}

pub(crate) fn run(
    target: CaptureTarget,
    pacer: &CapturePacer,
    settings: &CaptureSettings,
    output: &NativeEncoderOutput,
    record: impl Fn(bool, CaptureFrame),
) -> Result<(), MediaError> {
    let color = if output.bt709_full {
        VideoColorSpace::Bt709Full
    } else {
        VideoColorSpace::Bt601Studio
    };
    while pacer.wait_for_frame(Duration::ZERO) {
        let mut worker = Worker::new(output, settings, pacer);
        let mut submit = |image: &Image, region: Option<CaptureRegion>, scene, started: Instant| {
            let prepared = Instant::now();
            let accepted = worker.submit(image, scene)?;
            record(
                accepted,
                CaptureFrame {
                    region,
                    backend: region.map(|_| "ScreenCaptureKit"),
                    text_detail: None,
                    size: image.size,
                    preparation: prepared - started,
                    submission: prepared.elapsed(),
                },
            );
            Ok::<(), MediaError>(())
        };
        match target {
            CaptureTarget::Source { kind, id } => {
                macos_capture::run_visible(
                    (kind, id),
                    pacer,
                    settings,
                    color,
                    |image, region, scene, now| submit(image, Some(region), scene, now),
                )?;
            }
            CaptureTarget::Pattern => {
                let mut sequence = 0u32;
                let mut delay = Duration::ZERO;
                while pacer.wait_active(delay) {
                    let start = Instant::now();
                    let size = settings.output_size(FrameSize {
                        width: PROBE_WIDTH,
                        height: PROBE_HEIGHT,
                    });
                    let image = pattern(size, color, sequence)?;
                    submit(&image, None, None, start)?;
                    sequence = sequence.wrapping_add(1);
                    let interval =
                        Duration::from_secs_f64(1.0 / f64::from(settings.fps.load(Relaxed).max(1)));
                    delay = interval.saturating_sub(start.elapsed());
                }
            }
            CaptureTarget::SystemPicker => return Err(MediaError::CaptureUnavailable),
        }
        if let Some(still) = settings.still.get() {
            still.clear();
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{
        annex_b::{AccessUnit as AnnexB, ParameterSets},
        macos_decode::Decoder,
        native_receive::DecodeOutput,
    };

    fn roundtrip(format: Format, codec: Codec, color: VideoColorSpace) {
        if !encoder_supported(format) || !crate::macos_decode::native_codecs().contains(&codec) {
            assert!(
                std::env::var_os("NEXDESK_REQUIRE_VIDEOTOOLBOX").is_none(),
                "VideoToolbox {format:?} encode/decode unavailable"
            );
            eprintln!("VideoToolbox {format:?} encode/decode unavailable. Skipping loopback.");
            return;
        }
        let size = FrameSize {
            width: 640,
            height: 360,
        };
        let initial = EncoderRate::new(4_000_000, false);
        let mut encoder = Encoder::open(
            Configuration {
                codec,
                size,
                color,
                fps: 60,
            },
            initial,
        )
        .unwrap();
        let mut decoder = Decoder::new(format, size, color, true);
        let mut bytes = vec![0; MAX_FRAME_BYTES - METADATA_SIZE];
        let mut delta_frames = 0;
        for index in 0..5 {
            if index == 2 {
                // Continue the same compression session while the transport lowers its target.
                let rate = EncoderRate::new(2_400_000, true);
                assert!(encoder.set_rate(rate));
                assert_eq!(encoder.rate, rate);
            }
            let input = pattern(size, color, index).unwrap();
            let timestamp = 1 + i64::from(index) * 16_667;
            let force_key = index == 0 || index == 4;
            let encoded = encoder
                .encode(&input, timestamp, force_key, &mut bytes)
                .unwrap()
                .unwrap();
            let encoded_bytes = &bytes[..encoded.length];
            assert!(!force_key || encoded.key_frame);
            delta_frames += u32::from(!encoded.key_frame);
            let unit = AnnexB::parse(format, encoded_bytes).expect("valid Annex-B");
            assert!(unit.picture);
            assert_eq!(unit.random_access, encoded.key_frame);
            if encoded.key_frame {
                let mut sets = ParameterSets::default();
                sets.update(unit.parameters);
                assert!(sets.complete(format));
            }
            let DecodeOutput::Frame {
                frame,
                timestamp_us,
                ..
            } = decoder
                .push(encoded_bytes, timestamp, encoded.key_frame)
                .unwrap()
            else {
                panic!("Encoded picture did not decode immediately");
            };
            assert_eq!(timestamp_us, timestamp);
            assert_eq!((frame.width, frame.height), (size.width, size.height));
            assert!(frame.is_videotoolbox());
            assert_eq!(frame.video_color_space(), color);
            assert!(frame.rgba[32 * 4..32 * 4 + 3].iter().all(|&v| v < 12));
            assert!(frame.rgba[500 * 4..500 * 4 + 3].iter().all(|&v| v > 242));
        }
        assert!(
            delta_frames > 0,
            "the encoder should preserve inter-frame prediction"
        );
    }

    #[test]
    fn videotoolbox_h264_high_round_trips_after_a_live_rate_change() {
        roundtrip(Format::H264, Codec::H264, VideoColorSpace::Bt709Full);
    }

    #[test]
    fn videotoolbox_hevc_main_round_trips_after_a_live_rate_change() {
        roundtrip(Format::Hevc, Codec::Hevc, VideoColorSpace::Bt709Full);
    }

    #[test]
    fn videotoolbox_h264_accepts_a_legacy_studio_range_peer() {
        roundtrip(Format::H264, Codec::H264, VideoColorSpace::Bt601Studio);
    }
}
