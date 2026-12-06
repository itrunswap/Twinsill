//! ScreenCaptureKit hands the owner a retained NV12 IOSurface. The capture
//! thread passes it to VideoToolbox without ever mapping its planes for video.
use super::{FrameClock, MAX_WAIT, SurfaceScene, nexdesk_capture_close};
use crate::{
    CaptureKind, CaptureRegion, FrameSize, MediaError, ResolutionLimit, VideoColorSpace,
    capture::{CapturePacer, CaptureSettings, valid_size},
    macos_decode::Image,
};
use std::{
    ffi::c_void,
    ptr::NonNull,
    sync::atomic::Ordering::Relaxed,
    time::{Duration, Instant},
};

#[repr(C)]
#[derive(Default)]
struct RawFrame {
    pixel_buffer: *mut c_void,
    width: u32,
    height: u32,
    source_width: u32,
    source_height: u32,
    left: i32,
    top: i32,
}

unsafe extern "C" {
    fn nexdesk_macos_capture_available() -> i32;
    fn nexdesk_macos_capture_open(
        kind: u32,
        id: u64,
        cursor: u32,
        full_range: u32,
        max_width: u32,
        max_height: u32,
    ) -> *mut c_void;
    fn nexdesk_macos_capture_limit(capture: *mut c_void, max_width: u32, max_height: u32);
    fn nexdesk_macos_capture_wait(capture: *mut c_void, timeout: u32, frame: *mut RawFrame) -> i32;
}

pub(crate) fn available() -> bool {
    // SAFETY: The probe has no state and only checks OS availability.
    unsafe { nexdesk_macos_capture_available() != 0 }
}

#[cfg(not(feature = "webrtc"))]
pub(crate) fn sources(kind: CaptureKind) -> Result<Vec<crate::CaptureSourceInfo>, MediaError> {
    use std::ffi::{CStr, c_char};

    unsafe extern "C" {
        fn nexdesk_macos_capture_sources(
            kind: u32,
            source: unsafe extern "C" fn(*mut c_void, u32, *const c_char),
            context: *mut c_void,
        ) -> i32;
    }

    unsafe extern "C" fn collect(context: *mut c_void, id: u32, name: *const c_char) {
        // SAFETY: The enumeration callback runs synchronously while the vector
        // and the optional zero-terminated Foundation string are alive.
        let sources = unsafe { &mut *context.cast::<Vec<crate::CaptureSourceInfo>>() };
        if sources.len() < 256 {
            sources.push(crate::CaptureSourceInfo {
                id: u64::from(id),
                title: if name.is_null() {
                    String::new()
                } else {
                    // SAFETY: This NSString UTF-8 view is borrowed only for the callback.
                    unsafe { CStr::from_ptr(name) }
                        .to_string_lossy()
                        .into_owned()
                },
                display_id: -1,
            });
        }
    }
    let mut sources = Vec::new();
    // SAFETY: Native enumeration runs the callback on this thread before returning.
    let result = unsafe {
        nexdesk_macos_capture_sources(
            u32::from(kind == CaptureKind::Window),
            collect,
            (&mut sources as *mut Vec<crate::CaptureSourceInfo>).cast(),
        )
    };
    if result == 1 {
        Ok(sources)
    } else {
        Err(MediaError::CaptureUnavailable)
    }
}

struct Capture {
    handle: NonNull<c_void>,
    limit: Option<ResolutionLimit>,
    color: VideoColorSpace,
}

impl Capture {
    fn open(
        (kind, id): (CaptureKind, u64),
        settings: &CaptureSettings,
        color: VideoColorSpace,
    ) -> Result<Self, MediaError> {
        let limit = settings.resolution_limit();
        let (width, height) = limits(limit);
        // SAFETY: Native capture returns a session owned by this worker.
        let handle = unsafe {
            nexdesk_macos_capture_open(
                u32::from(kind == CaptureKind::Window),
                id,
                u32::from(!settings.separate_cursor),
                u32::from(color == VideoColorSpace::Bt709Full),
                width,
                height,
            )
        };
        Ok(Self {
            handle: NonNull::new(handle).ok_or(MediaError::CaptureUnavailable)?,
            limit,
            color,
        })
    }

    fn limit(&mut self, limit: Option<ResolutionLimit>) {
        if self.limit != limit {
            self.limit = limit;
            let (width, height) = limits(limit);
            // SAFETY: Only this worker uses the capture handle. Native code
            // serializes the limit change with its sample handler.
            unsafe { nexdesk_macos_capture_limit(self.handle.as_ptr(), width, height) };
        }
    }

    fn wait(&self, timeout: u32) -> Result<CaptureEvent, MediaError> {
        let mut frame = RawFrame::default();
        // SAFETY: Capture and its writable descriptor live until this call returns.
        let status =
            unsafe { nexdesk_macos_capture_wait(self.handle.as_ptr(), timeout, &mut frame) };
        match status {
            1 => {
                let buffer = NonNull::new(frame.pixel_buffer).ok_or(MediaError::InvalidFrame)?;
                let size = FrameSize {
                    width: frame.width,
                    height: frame.height,
                };
                // SAFETY: The callback only returns a +1 ref for a matching NV12
                // IOSurface. The lease protects it from reuse until dropped.
                let image = unsafe { Image::from_owned(buffer, size, self.color) };
                if !valid_size(size.width, size.height) || (size.width | size.height) & 1 != 0 {
                    return Err(MediaError::InvalidFrame);
                }
                Ok(CaptureEvent::Frame(
                    image,
                    CaptureRegion {
                        left: frame.left,
                        top: frame.top,
                        width: frame.source_width,
                        height: frame.source_height,
                    },
                ))
            }
            0 => Ok(CaptureEvent::Quiet),
            2 => Ok(CaptureEvent::Invalidated),
            _ => Err(MediaError::CaptureUnavailable),
        }
    }
}

impl Drop for Capture {
    fn drop(&mut self) {
        // SAFETY: This thread exclusively owns the capture and releases it once.
        unsafe { nexdesk_capture_close(self.handle.as_ptr()) };
    }
}

fn limits(limit: Option<ResolutionLimit>) -> (u32, u32) {
    limit.map_or((0, 0), |limit| {
        let size = limit.size();
        (size.width, size.height)
    })
}

enum CaptureEvent {
    Frame(Image, CaptureRegion),
    Quiet,
    Invalidated,
}

pub(crate) fn run_visible(
    source: (CaptureKind, u64),
    pacer: &CapturePacer,
    settings: &CaptureSettings,
    color: VideoColorSpace,
    mut deliver: impl FnMut(&Image, CaptureRegion, Option<u32>, Instant) -> Result<(), MediaError>,
) -> Result<(), MediaError> {
    let mut capture = Capture::open(source, settings, color)?;
    let mut startup = Instant::now();
    let mut clock = FrameClock::new(startup);
    let mut cached = None;
    let mut revision = settings.revision.load(Relaxed);
    let mut scene = None;
    loop {
        let fixed_fps = settings.fixed_fps.load(Relaxed);
        if !pacer.wait_active(clock.delay(Instant::now(), fixed_fps)) {
            return Ok(());
        }
        capture.limit(settings.resolution_limit());
        let timeout = if cached.is_some() && fixed_fps {
            0
        } else if cached.is_some() {
            clock
                .revisit
                .saturating_duration_since(Instant::now())
                .min(MAX_WAIT)
                .as_millis()
                .max(1) as u32
        } else {
            MAX_WAIT.as_millis() as u32
        };
        let event = capture.wait(timeout)?;
        let now = Instant::now();
        let new_image = matches!(event, CaptureEvent::Frame(..));
        match event {
            CaptureEvent::Frame(image, region) => cached = Some((image, region)),
            CaptureEvent::Invalidated => {
                cached = None;
                startup = now;
                scene = None;
                if let Some(still) = settings.still.get() {
                    still.clear();
                }
                continue;
            }
            CaptureEvent::Quiet
                if cached.is_none() && now.duration_since(startup) >= Duration::from_secs(2) =>
            {
                return Err(MediaError::CaptureUnavailable);
            }
            CaptureEvent::Quiet => {}
        }
        let Some((image, region)) = cached.as_ref() else {
            continue;
        };
        let next_revision = settings.revision.load(Relaxed);
        let changed = new_image || next_revision != revision;
        let budget = settings.still_bytes_per_second_at(now);
        if !changed
            && !fixed_fps
            && now < clock.revisit
            && scene
                .as_ref()
                .is_none_or(|scene: &SurfaceScene| !scene.snapshot_due(now, budget))
        {
            continue;
        }
        let scene_id = settings.still.get().map(|still| {
            if changed {
                scene = None;
            }
            let scene =
                scene.get_or_insert_with(|| SurfaceScene::new(still.begin_surface_scene(), now));
            if scene.snapshot_due(now, budget) {
                scene.read = true;
                let row = image.size.width as usize * 4;
                let mut bgra = vec![0; row * image.size.height as usize];
                // The optional quiet-scene enhancement copies NV12 to RGB once.
                // Live video encoding never locks the IOSurface for CPU access.
                if image.convert(image.size, &mut bgra, row, false) {
                    pacer.while_running(|| {
                        still.publish_surface(scene.id, image.size, bgra, || {
                            settings.still_bytes_per_second()
                        })
                    });
                }
            }
            scene.id
        });
        deliver(image, *region, scene_id, now)?;
        revision = next_revision;
        clock.submitted(now, changed, settings.fps.load(Relaxed), fixed_fps);
    }
}
