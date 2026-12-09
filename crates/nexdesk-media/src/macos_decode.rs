//! VideoToolbox consumes one access unit synchronously on the native receive
//! worker. Display code shares only retained, read-only CoreVideo images.

use std::{
    ffi::c_void,
    ptr::{self, NonNull},
    slice,
    sync::OnceLock,
    time::Instant,
};

use crate::{
    Codec, FrameSize, MediaError, PixelFrame, VideoColorSpace,
    annex_b::{AccessUnit, Format, ParameterSets},
    native_receive::DecodeOutput,
    pixels::PixelPool,
};

#[repr(C)]
struct NalView {
    bytes: *const u8,
    length: usize,
}

impl From<&[u8]> for NalView {
    fn from(nal: &[u8]) -> Self {
        Self {
            bytes: nal.as_ptr(),
            length: nal.len(),
        }
    }
}

#[repr(C)]
#[derive(Default)]
struct Picture {
    pixel_buffer: *mut c_void,
    timestamp_us: i64,
}

unsafe extern "C" {
    fn nexdesk_vt_decode_probe(codec: u32) -> bool;
    fn nexdesk_vt_decode_open(
        codec: u32,
        width: u32,
        height: u32,
        full_range: bool,
        prefer_hardware: bool,
        sets: *const NalView,
        count: usize,
        output: *mut *mut c_void,
    ) -> i32;
    fn nexdesk_vt_decode_hardware(decoder: *const c_void) -> bool;
    fn nexdesk_vt_decode_push(
        decoder: *mut c_void,
        nals: *const NalView,
        count: usize,
        timestamp_us: i64,
        key_frame: bool,
        output: *mut Picture,
    ) -> i32;
    fn nexdesk_vt_decode_close(decoder: *mut c_void);

    fn CFRetain(value: *const c_void) -> *const c_void;
    fn CFRelease(value: *const c_void);
    fn CVPixelBufferGetIOSurface(buffer: *const c_void) -> *const c_void;
    fn CVPixelBufferGetWidth(buffer: *const c_void) -> usize;
    fn CVPixelBufferGetHeight(buffer: *const c_void) -> usize;
    fn CVPixelBufferLockBaseAddress(buffer: *mut c_void, flags: u64) -> i32;
    fn CVPixelBufferUnlockBaseAddress(buffer: *mut c_void, flags: u64) -> i32;
    fn CVPixelBufferGetBaseAddressOfPlane(buffer: *mut c_void, plane: usize) -> *mut u8;
    fn CVPixelBufferGetBytesPerRowOfPlane(buffer: *mut c_void, plane: usize) -> usize;
    fn CVPixelBufferGetHeightOfPlane(buffer: *mut c_void, plane: usize) -> usize;
}

const NEEDS_KEY_FRAME: i32 = -2;
const UNAVAILABLE: i32 = -3;
const READ_ONLY: u64 = 1;

fn hardware_supported(format: Format) -> bool {
    // SAFETY: The probe takes a codec ID and owns any framework resources it uses.
    unsafe { nexdesk_vt_decode_probe(format as u32) }
}

pub(crate) fn native_codecs() -> Vec<Codec> {
    static CODECS: OnceLock<Vec<Codec>> = OnceLock::new();
    CODECS
        .get_or_init(|| {
            if hardware_supported(Format::Hevc) {
                vec![Codec::Hevc, Codec::H264]
            } else {
                vec![Codec::H264]
            }
        })
        .clone()
}

struct Session {
    handle: NonNull<c_void>,
    hardware: bool,
}

impl Drop for Session {
    fn drop(&mut self) {
        // SAFETY: The decode worker owns the session and no decode call is running.
        unsafe { nexdesk_vt_decode_close(self.handle.as_ptr()) };
    }
}

pub(crate) struct Decoder {
    format: Format,
    size: FrameSize,
    color: VideoColorSpace,
    prefer_hardware: bool,
    parameters: ParameterSets,
    session: Option<Session>,
    pool: PixelPool,
}

impl Decoder {
    pub(crate) fn new(
        format: Format,
        size: FrameSize,
        color: VideoColorSpace,
        prefer_hardware: bool,
    ) -> Self {
        Self {
            format,
            size,
            color,
            prefer_hardware,
            parameters: ParameterSets::default(),
            session: None,
            pool: PixelPool::default(),
        }
    }

    pub(crate) fn hardware(&self) -> bool {
        self.session
            .as_ref()
            .map_or(self.prefer_hardware, |session| session.hardware)
    }

    pub(crate) fn push(
        &mut self,
        bytes: &[u8],
        timestamp_us: i64,
        key_frame: bool,
    ) -> Result<DecodeOutput, MediaError> {
        let unit = AccessUnit::parse(self.format, bytes).ok_or(MediaError::InvalidFrame)?;
        if self.parameters.update(unit.parameters) {
            // Release the previous decoder before asking the driver for a new
            // one. Any published pictures still own their individual buffers.
            self.session = None;
        }
        if !unit.picture {
            return Ok(DecodeOutput::MoreInput);
        }
        if (key_frame || self.session.is_none()) && !unit.random_access {
            return Ok(DecodeOutput::NeedsKeyFrame);
        }
        if !self.parameters.complete(self.format) {
            return Ok(DecodeOutput::NeedsKeyFrame);
        }
        if self.session.is_none() {
            self.session = Some(self.open()?);
        }
        let session = self.session.as_ref().ok_or(MediaError::CodecUnavailable)?;
        let nals: Vec<_> = unit.nals.into_iter().map(NalView::from).collect();
        let mut picture = Picture::default();
        let start = Instant::now();
        // SAFETY: The session is exclusively used on this worker. The NAL
        // descriptors borrow bytes that remain live for the synchronous call.
        let status = unsafe {
            nexdesk_vt_decode_push(
                session.handle.as_ptr(),
                nals.as_ptr(),
                nals.len(),
                timestamp_us,
                unit.random_access,
                &mut picture,
            )
        };
        self.finish_decode(status, picture, start)
    }

    fn finish_decode(
        &mut self,
        status: i32,
        picture: Picture,
        start: Instant,
    ) -> Result<DecodeOutput, MediaError> {
        match status {
            0 => {
                let buffer = NonNull::new(picture.pixel_buffer).ok_or(MediaError::DecodeFailed)?;
                let frame = PixelFrame::videotoolbox(
                    // SAFETY: The decoder validated the NV12 layout and returned a +1 reference.
                    unsafe { Image::from_owned(buffer, self.size, self.color) },
                    self.pool.clone(),
                    self.hardware(),
                );
                Ok(DecodeOutput::Frame {
                    frame,
                    timestamp_us: picture.timestamp_us,
                    decode_us: start.elapsed().as_micros().clamp(1, u128::from(u32::MAX)) as u32,
                    consumed: true,
                })
            }
            NEEDS_KEY_FRAME => Ok(DecodeOutput::NeedsKeyFrame),
            UNAVAILABLE => {
                // The active session can become invalid after a display or power
                // transition. Release it so the next keyframe can open a new one.
                self.session = None;
                Err(MediaError::DecodeFailed)
            }
            _ => Err(MediaError::DecodeFailed),
        }
    }

    fn open(&self) -> Result<Session, MediaError> {
        let sets: Vec<_> = self.parameters.iter().map(NalView::from).collect();
        let mut decoder = ptr::null_mut();
        // SAFETY: The complete parameter sets and descriptor array outlive the
        // call. On success ownership of the new session is transferred here.
        let status = unsafe {
            nexdesk_vt_decode_open(
                self.format as u32,
                self.size.width,
                self.size.height,
                self.color == VideoColorSpace::Bt709Full,
                self.prefer_hardware,
                sets.as_ptr(),
                sets.len(),
                &mut decoder,
            )
        };
        match status {
            0 => {
                let handle = NonNull::new(decoder).ok_or(MediaError::CodecUnavailable)?;
                // SAFETY: Opening transferred ownership of this live session.
                let hardware = unsafe { nexdesk_vt_decode_hardware(handle.as_ptr()) };
                Ok(Session { handle, hardware })
            }
            UNAVAILABLE => Err(MediaError::CodecUnavailable),
            _ => Err(MediaError::DecodeFailed),
        }
    }
}

pub(crate) struct Image {
    buffer: NonNull<c_void>,
    pub(crate) size: FrameSize,
    pub(crate) color: VideoColorSpace,
}

// SAFETY: An owned CoreVideo reference keeps an immutable producer image alive.
// CPU readers map the planes using CoreVideo's read-only lock.
unsafe impl Send for Image {}
unsafe impl Sync for Image {}

impl Drop for Image {
    fn drop(&mut self) {
        // SAFETY: This image owns exactly one CoreVideo reference.
        unsafe { CFRelease(self.buffer.as_ptr()) };
    }
}

impl Image {
    /// SAFETY: The caller transfers a +1 NV12 reference with at least the
    /// declared dimensions. The producer must not modify the leased surface.
    pub(crate) unsafe fn from_owned(
        buffer: NonNull<c_void>,
        size: FrameSize,
        color: VideoColorSpace,
    ) -> Self {
        Self {
            buffer,
            size,
            color,
        }
    }

    pub(crate) fn pixel_buffer(&self) -> *mut c_void {
        self.buffer.as_ptr()
    }

    pub(crate) fn retain_nv12(
        &self,
        legacy_size: Option<FrameSize>,
    ) -> Option<(*const c_void, i32)> {
        // SAFETY: This image owns a live buffer. Metal imports the IOSurface
        // without mapping the planes. Give the caller a separate reference.
        let buffer = unsafe {
            let buffer = self.buffer.as_ptr();
            (legacy_size.is_none_or(|size| {
                CVPixelBufferGetWidth(buffer) == size.width as usize
                    && CVPixelBufferGetHeight(buffer) == size.height as usize
            }) && !CVPixelBufferGetIOSurface(buffer).is_null())
            .then(|| CFRetain(buffer))
        }?;
        let matrix = match self.color {
            VideoColorSpace::Bt601Studio => 2,
            VideoColorSpace::Bt709Full => 5,
        };
        Some((buffer, matrix))
    }

    pub(crate) fn convert(
        &self,
        visible: FrameSize,
        out: &mut [u8],
        stride: usize,
        rgba: bool,
    ) -> bool {
        let width = visible.width as usize;
        let height = visible.height as usize;
        if width == 0
            || height == 0
            || visible.width > self.size.width
            || visible.height > self.size.height
            || stride < width * 4
            || stride.checked_mul(height).is_none_or(|len| len > out.len())
        {
            return false;
        }
        let Some(lock) = ReadLock::new(self) else {
            return false;
        };
        let Some(y) = lock.plane(0, width, height) else {
            return false;
        };
        let Some(uv) = lock.plane(1, width.next_multiple_of(2), height.div_ceil(2)) else {
            return false;
        };
        crate::native_pixels::nv12_to_rgb(y, uv, visible, (out, stride), self.color, rgba);
        true
    }
}

struct ReadLock<'a>(&'a Image);

impl<'a> ReadLock<'a> {
    fn new(image: &'a Image) -> Option<Self> {
        // SAFETY: The caller holds a valid CoreVideo reference. This read-only
        // mapping is released even if a plane does not meet its bounds.
        (unsafe { CVPixelBufferLockBaseAddress(image.buffer.as_ptr(), READ_ONLY) } == 0)
            .then(|| Self(image))
    }

    fn plane(&self, index: usize, row: usize, rows: usize) -> Option<(&[u8], usize)> {
        let buffer = self.0.buffer.as_ptr();
        // SAFETY: The native producer validated the two-plane layout, and this
        // guard holds a read lock covering the returned slice's lifetime.
        unsafe {
            let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, index);
            if stride < row || CVPixelBufferGetHeightOfPlane(buffer, index) < rows {
                return None;
            }
            let len = stride
                .checked_mul(rows)
                .filter(|&len| len <= isize::MAX as usize)?;
            let ptr = NonNull::new(CVPixelBufferGetBaseAddressOfPlane(buffer, index))?;
            Some((slice::from_raw_parts(ptr.as_ptr(), len), stride))
        }
    }
}

impl Drop for ReadLock<'_> {
    fn drop(&mut self) {
        // SAFETY: Each successful read lock is paired with one read-only unlock.
        unsafe { CVPixelBufferUnlockBaseAddress(self.0.buffer.as_ptr(), READ_ONLY) };
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn videotoolbox_waits_for_random_access() {
        let mut decoder = Decoder::new(
            Format::H264,
            FrameSize {
                width: 1920,
                height: 1080,
            },
            VideoColorSpace::Bt601Studio,
            true,
        );
        let delta = [0, 0, 1, 0x41, 0x80];
        assert!(matches!(
            decoder.push(&delta, 30_000, false).unwrap(),
            DecodeOutput::NeedsKeyFrame
        ));
    }

    fn hardware_decoder(
        format: Format,
        size: FrameSize,
        color: VideoColorSpace,
    ) -> Option<Decoder> {
        if !hardware_supported(format) {
            assert!(
                std::env::var_os("NEXDESK_REQUIRE_VIDEOTOOLBOX").is_none(),
                "No {format:?} VideoToolbox hardware decoder"
            );
            eprintln!("VideoToolbox {format:?} hardware unavailable. Skipping hardware decode.");
            return None;
        }
        Some(Decoder::new(format, size, color, true))
    }

    fn decode(
        format: Format,
        size: FrameSize,
        color: VideoColorSpace,
        key: &[u8],
    ) -> Option<PixelFrame> {
        let mut decoder = hardware_decoder(format, size, color)?;
        let DecodeOutput::Frame {
            frame,
            timestamp_us,
            decode_us,
            consumed: true,
        } = decoder.push(key, 123_456, true).expect("decode fixture")
        else {
            panic!("Expected a synchronous decoded picture");
        };
        assert_eq!(timestamp_us, 123_456);
        assert!(decode_us > 0 && frame.is_videotoolbox());
        assert_eq!((frame.width, frame.height), (size.width, size.height));
        // The decoder is closed here. The picture must retain its own reference.
        Some(frame)
    }

    #[test]
    fn videotoolbox_reopens_an_invalidated_h264_session_at_the_next_keyframe() {
        let size = FrameSize {
            width: 1920,
            height: 1080,
        };
        let Some(mut decoder) = hardware_decoder(Format::H264, size, VideoColorSpace::Bt601Studio)
        else {
            return;
        };
        let key = include_bytes!("../fixtures/windows-openh264-sdr-1080p.h264");
        assert!(matches!(
            decoder.push(key, 1, true).unwrap(),
            DecodeOutput::Frame { .. }
        ));
        assert!(decoder.session.is_some());

        // Exercise the same result handler used when VideoToolbox rejects a
        // submission during a power or display transition.
        assert!(matches!(
            decoder.finish_decode(UNAVAILABLE, Picture::default(), Instant::now()),
            Err(MediaError::DecodeFailed)
        ));
        assert!(decoder.session.is_none());
        assert!(matches!(
            decoder.push(&[0, 0, 1, 0x41, 0x80], 16_668, false).unwrap(),
            DecodeOutput::NeedsKeyFrame
        ));
        assert!(matches!(
            decoder.push(key, 33_335, true).unwrap(),
            DecodeOutput::Frame {
                timestamp_us: 33_335,
                consumed: true,
                ..
            }
        ));
        assert!(decoder.session.is_some());
    }

    #[test]
    fn videotoolbox_can_decode_h264_with_hardware_disabled() {
        let size = FrameSize {
            width: 1920,
            height: 1080,
        };
        let mut decoder = Decoder::new(Format::H264, size, VideoColorSpace::Bt601Studio, false);
        let keyframe = include_bytes!("../fixtures/windows-openh264-sdr-1080p.h264");
        let DecodeOutput::Frame { frame, .. } = decoder.push(keyframe, 1, true).unwrap() else {
            panic!("software H.264 decoder did not publish its first picture");
        };
        assert!(!decoder.hardware());
        assert!(!frame.videotoolbox_hardware());
        assert_eq!((frame.width, frame.height), (size.width, size.height));
    }

    #[test]
    fn videotoolbox_h264_keeps_an_iosurface_and_supports_cpu_readback() {
        let size = FrameSize {
            width: 1920,
            height: 1080,
        };
        let Some(frame) = decode(
            Format::H264,
            size,
            VideoColorSpace::Bt601Studio,
            include_bytes!("../fixtures/windows-openh264-sdr-1080p.h264"),
        ) else {
            return;
        };
        let frame = frame.visible_extent(FrameSize {
            width: 1919,
            height: 1079,
        });
        assert!(frame.retain_nv12(false).is_none());
        let (image, matrix) = frame.retain_nv12(true).expect("Metal-compatible IOSurface");
        // SAFETY: The sized acquisition returned one owned CoreVideo reference.
        unsafe { CFRelease(image) };
        assert_eq!(matrix, 2);
        let stride = frame.width * 4 + 8;
        let mut bgra = vec![0; (stride * frame.height) as usize];
        assert!(frame.copy_bgra(&mut bgra, stride));
        assert!(
            bgra[0..(frame.width * 4) as usize]
                .chunks_exact(4)
                .all(|pixel| pixel[3] == 255)
        );
        assert_eq!(frame.rgba.len(), (frame.width * frame.height * 4) as usize);
    }

    #[test]
    fn videotoolbox_hevc_preserves_full_range_levels() {
        let size = FrameSize {
            width: 320,
            height: 184,
        };
        // One MF HEVC Main IDR of a split black/white synthetic desktop.
        let Some(frame) = decode(
            Format::Hevc,
            size,
            VideoColorSpace::Bt709Full,
            include_bytes!("../fixtures/windows-mf-bt709-full-320x184.hevc"),
        ) else {
            return;
        };
        let (image, matrix) = frame.retain_nv12(true).expect("native NV12 IOSurface");
        // SAFETY: Retain returned an independent reference.
        unsafe { CFRelease(image) };
        assert_eq!(matrix, 5);
        assert_eq!(frame.color_conversion(), "NV12 · BT.709 Full (0–255)");
        let pixel = |x: usize| {
            let at = (80 * frame.width as usize + x) * 4;
            &frame.rgba[at..at + 3]
        };
        assert!(pixel(32).iter().all(|&value| value <= 5));
        assert!(pixel(288).iter().all(|&value| value >= 250));
    }
}
