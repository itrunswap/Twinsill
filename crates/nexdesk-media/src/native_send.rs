use std::sync::{
    Arc, Weak,
    atomic::{AtomicBool, AtomicU32, AtomicU64, Ordering},
};

use nexdesk_transport::{Endpoint, VideoCodec, VideoFlags, VideoFrame};

use crate::{Codec, FrameSize, NativeLink};

pub(crate) const METADATA_SIZE: usize = 20;

pub(crate) struct NativePicture<'a> {
    pub(crate) payload: &'a [u8],
    pub(crate) codec: Codec,
    pub(crate) flags: VideoFlags,
    pub(crate) coded: FrameSize,
    pub(crate) visible: FrameSize,
    pub(crate) timestamp_us: i64,
    pub(crate) scene: Option<u32>,
}

pub(crate) struct NativeEncoderOutput {
    pub(crate) endpoint: Weak<Endpoint>,
    pub(crate) keyframe: AtomicBool,
    pub(crate) negotiated: Codec,
    pub(crate) force_h264: AtomicBool,
    pub(crate) bt709_full: bool,
    pub(crate) relayed: bool,
    #[cfg(target_os = "macos")]
    pub(crate) vt_software: AtomicBool,
    #[cfg(target_os = "macos")]
    pub(crate) diagnostics: nexdesk_transport::NativeDiagnostics,
    #[cfg(target_os = "macos")]
    pub(crate) started: std::time::Instant,
    #[cfg(target_os = "windows")]
    pub(crate) software: bool,
    #[cfg(target_os = "windows")]
    pub(crate) force_420: AtomicBool,
    #[cfg(target_os = "windows")]
    chroma_444: bool,
    frame_id: AtomicU32,
    published_size: AtomicU64,
    published_frames: AtomicU32,
}

impl NativeEncoderOutput {
    pub(crate) fn new(link: &NativeLink, _software: bool) -> Self {
        Self {
            endpoint: Arc::downgrade(&link.endpoint),
            keyframe: AtomicBool::new(true),
            negotiated: link.codec,
            force_h264: AtomicBool::new(false),
            bt709_full: link.bt709_full,
            relayed: link.path.relayed,
            #[cfg(target_os = "macos")]
            vt_software: AtomicBool::new(false),
            #[cfg(target_os = "macos")]
            diagnostics: link.diagnostics.clone(),
            #[cfg(target_os = "macos")]
            started: std::time::Instant::now(),
            #[cfg(target_os = "windows")]
            software: _software,
            #[cfg(target_os = "windows")]
            force_420: AtomicBool::new(false),
            #[cfg(target_os = "windows")]
            chroma_444: link.chroma_444,
            frame_id: AtomicU32::new(0),
            published_size: AtomicU64::new(0),
            published_frames: AtomicU32::new(0),
        }
    }

    pub(crate) fn published_frame(&self) -> Option<(FrameSize, Codec, u32, bool)> {
        let size = self.published_size.load(Ordering::Acquire);
        let codec = Codec::from_value((size >> 32) as u8)?;
        Some((
            FrameSize {
                width: (size >> 16) as u16 as u32,
                height: size as u16 as u32,
            },
            codec,
            self.published_frames.load(Ordering::Relaxed),
            size & (1 << 40) != 0,
        ))
    }

    pub(crate) fn request_h264(&self) -> bool {
        (self.negotiated != Codec::H264 || self.allows_444())
            && !self.force_h264.swap(true, Ordering::AcqRel)
    }

    pub(crate) fn allows_444(&self) -> bool {
        #[cfg(target_os = "windows")]
        return self.chroma_444
            && !self.force_420.load(Ordering::Acquire)
            && !self.force_h264.load(Ordering::Acquire);
        #[cfg(target_os = "macos")]
        false
    }

    pub(crate) fn request_keyframe(&self) {
        self.keyframe.store(true, Ordering::Release);
    }

    pub(crate) fn publish(&self, picture: NativePicture<'_>) -> bool {
        let Some(endpoint) = self.endpoint.upgrade() else {
            return false;
        };
        if picture.payload.len() > nexdesk_transport::MAX_FRAME_BYTES - METADATA_SIZE {
            self.request_keyframe();
            return false;
        }
        let mut data = Vec::with_capacity(METADATA_SIZE + picture.payload.len());
        let NativePicture {
            coded,
            visible,
            flags,
            codec,
            ..
        } = picture;
        for dimension in [coded.width, coded.height, visible.width, visible.height] {
            data.extend_from_slice(&(dimension as u16).to_be_bytes());
        }
        data.extend_from_slice(&picture.timestamp_us.to_be_bytes());
        data.extend_from_slice(&picture.scene.unwrap_or(0).to_be_bytes());
        data.extend_from_slice(picture.payload);
        let transport_codec = match codec {
            Codec::H264 => VideoCodec::H264,
            Codec::Hevc => VideoCodec::Hevc,
            Codec::Av1 => VideoCodec::Av1,
            Codec::Vp8 => return false,
        };
        if endpoint
            .try_send_video(VideoFrame {
                frame_id: self.frame_id.fetch_add(1, Ordering::Relaxed),
                codec: transport_codec,
                flags,
                data,
            })
            .is_err()
        {
            self.request_keyframe();
            return false;
        }
        self.published_frames.fetch_add(1, Ordering::Relaxed);
        self.published_size.store(
            ((codec as u64) << 32)
                | (u64::from(flags.chroma_444) << 40)
                | (u64::from(visible.width) << 16)
                | u64::from(visible.height),
            Ordering::Release,
        );
        true
    }
}

pub(crate) fn can_encode_video(queued_frames: usize, keyframe: bool) -> bool {
    queued_frames < 2 || keyframe
}

#[cfg(any(target_os = "macos", test))]
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub(crate) struct EncoderRate {
    pub(crate) mean: u32,
    pub(crate) peak: u32,
}

#[cfg(any(target_os = "macos", test))]
impl EncoderRate {
    pub(crate) fn new(mean: u32, relayed: bool) -> Self {
        let mean = mean.clamp(1, 80_000_000);
        // Match NexDeskPeakBitrate in the Windows encoder.
        let peak = (u64::from(mean) * if relayed { 135 } else { 200 } / 100).min(80_000_000);
        Self {
            mean,
            peak: peak as u32,
        }
    }

    pub(crate) fn needs_update(self, next: Self, cap: u32, elapsed: std::time::Duration) -> bool {
        if self == next {
            return false;
        }
        let decrease = self.mean.saturating_sub(next.mean);
        // Make cap changes and congestion drops effective for the next frame.
        // A small deadband avoids retuning a hardware session on every sample.
        if self.mean > cap || decrease > self.mean / 7 {
            return true;
        }
        let fast_increase = next.mean.saturating_sub(self.mean) > self.mean * 15 / 100;
        let interval = std::time::Duration::from_millis(if fast_increase { 250 } else { 500 });
        elapsed >= interval && self.mean.abs_diff(next.mean) > self.mean / 10
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::Duration;

    #[test]
    fn capture_backpressure_skips_delta_input_and_reserves_keyframes() {
        assert!(can_encode_video(1, false));
        assert!(!can_encode_video(2, false));
        assert!(!can_encode_video(3, false));
        assert!(can_encode_video(2, true));
        assert!(can_encode_video(3, true));
    }

    #[test]
    fn videotoolbox_uses_the_windows_peak_limits() {
        assert_eq!(EncoderRate::new(4_000_000, true).peak, 5_400_000);
        assert_eq!(EncoderRate::new(4_000_000, false).peak, 8_000_000);
        for relayed in [true, false] {
            assert_eq!(EncoderRate::new(75_000_000, relayed).peak, 80_000_000);
        }
    }

    #[test]
    fn congestion_drops_apply_immediately_and_small_changes_do_not_churn_the_encoder() {
        let current = EncoderRate::new(5_000_000, true);
        let overwhelmed = EncoderRate::new(3_800_000, true);
        let capped = EncoderRate::new(4_950_000, true);
        assert!(current.needs_update(overwhelmed, u32::MAX, Duration::ZERO));
        assert!(current.needs_update(capped, capped.mean, Duration::ZERO));
        assert!(!current.needs_update(capped, u32::MAX, Duration::from_secs(1)));
        let growing = EncoderRate::new(6_000_000, true);
        assert!(!current.needs_update(growing, u32::MAX, Duration::from_millis(249)));
        assert!(current.needs_update(growing, u32::MAX, Duration::from_millis(250)));
    }
}
