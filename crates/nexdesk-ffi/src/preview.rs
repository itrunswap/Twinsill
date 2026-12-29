#[cfg(test)]
use std::thread;
use std::{
    collections::HashMap,
    ffi::c_void,
    net::SocketAddr,
    ptr,
    sync::{
        Arc, Condvar, Mutex, MutexGuard, OnceLock,
        atomic::{
            AtomicBool, AtomicU16, AtomicU32, AtomicU64, AtomicUsize,
            Ordering::{AcqRel, Acquire, Relaxed, Release},
        },
    },
    time::{Duration, Instant},
};

use nexdesk_core::LanEndpoint;
use nexdesk_media::PixelFrame;
use nexdesk_session::{
    LanTrust, SessionError, connect,
    pairing::{AccessCode, HostIdentity, PairingError},
};
use nexdesk_store::{Store, credential_write_token};
use tokio::sync::oneshot;

use crate::desktop::DesktopContext;
use crate::input_text;

// The wall and independent file sessions each admit 16 viewers.
const MAX_VIEWERS: usize = 32;
pub(crate) const CONNECTING: u32 = 1;
pub(crate) const STREAMING: u32 = 2;
pub(crate) const STOPPED: u32 = 3;
pub(crate) const REJECTED: u32 = 4;
pub(crate) const HOST_CHANGED: u32 = 5;
pub(crate) const UNREACHABLE: u32 = 6;
pub(crate) const MEDIA_FAILED: u32 = 7;
pub(crate) const BUSY: u32 = 8;

static VIEWERS: OnceLock<Mutex<HashMap<u64, Arc<Viewer>>>> = OnceLock::new();
static NEXT_ID: AtomicU64 = AtomicU64::new(1);

pub(crate) struct Viewer {
    id: u64,
    refs: AtomicUsize,
    disconnected: AtomicBool,
    callbacks: FrameCallbacks,
    // Only explicit visibility votes participate. Key zero belongs to the legacy viewer API.
    visibility: Mutex<HashMap<u64, bool>>,
    status: AtomicU32,
    latest: Mutex<Option<PublishedFrame>>,
    sharpness: AtomicU16,
    revision: AtomicU64,
    cancel: Mutex<Option<oneshot::Sender<()>>>,
    presented: AtomicU64,
    last_presented: AtomicU64,
    last_texture_wait_us: AtomicU64,
    render: AtomicU64,
    pub(crate) desktop: Option<DesktopContext>,
}

type FrameCallback = unsafe extern "C" fn(u64, *mut c_void);

#[derive(Default)]
struct FrameCallbacks {
    state: Mutex<CallbackState>,
    drained: Condvar,
}

struct Subscriber {
    callback: FrameCallback,
    // Only the foreign callback interprets the opaque context.
    context: usize,
    in_flight: usize,
    removing: bool,
}

impl Subscriber {
    fn new(callback: FrameCallback, context: usize) -> Self {
        Self {
            callback,
            context,
            in_flight: 0,
            removing: false,
        }
    }
}

struct CallbackState {
    subscribers: HashMap<u64, Subscriber>,
    next_token: u64,
    stopped: bool,
}

impl Default for CallbackState {
    fn default() -> Self {
        Self {
            subscribers: HashMap::new(),
            next_token: 1,
            stopped: false,
        }
    }
}

impl FrameCallbacks {
    fn lock(&self) -> MutexGuard<'_, CallbackState> {
        self.state.lock().unwrap_or_else(|e| e.into_inner())
    }

    fn subscribe(&self, callback: FrameCallback, context: usize) -> u64 {
        let mut state = self.lock();
        let token = state.next_token;
        if state.stopped || token == 0 {
            return 0;
        }
        // Never reuse a token, even after its context has been released.
        state.next_token = token.checked_add(1).unwrap_or(0);
        state
            .subscribers
            .insert(token, Subscriber::new(callback, context));
        token
    }

    fn unsubscribe(&self, token: u64) {
        self.replace(token, None);
    }

    fn replace_legacy(&self, hook: Option<(FrameCallback, usize)>) {
        self.replace(
            0,
            hook.map(|(callback, context)| Subscriber::new(callback, context)),
        );
    }

    fn replace(&self, token: u64, replacement: Option<Subscriber>) {
        // Concurrent writers to slot zero must drain each other's registrations
        // in order. Waiting releases the mutex for producers and unrelated tokens.
        let mut state = self
            .drained
            .wait_while(self.lock(), |s| {
                token == 0
                    && !s.stopped
                    && s.subscribers.get(&token).is_some_and(|sub| sub.removing)
            })
            .unwrap_or_else(|e| e.into_inner());
        if let Some(sub) = state.subscribers.get_mut(&token) {
            sub.removing = true;
            state = self
                .drained
                .wait_while(state, |s| {
                    s.subscribers
                        .get(&token)
                        .is_some_and(|sub| sub.in_flight != 0)
                })
                .unwrap_or_else(|e| e.into_inner());
            state.subscribers.remove(&token);
            self.drained.notify_all();
        }
        if !state.stopped
            && let Some(sub) = replacement
        {
            state.subscribers.insert(token, sub);
        }
    }

    fn stop_all(&self) {
        let mut state = self.lock();
        state.stopped = true;
        for sub in state.subscribers.values_mut() {
            sub.removing = true;
        }
        let mut state = self
            .drained
            .wait_while(state, |s| {
                s.subscribers.values().any(|sub| sub.in_flight != 0)
            })
            .unwrap_or_else(|e| e.into_inner());
        state.subscribers.clear();
        self.drained.notify_all();
    }

    fn notify(&self, id: u64) {
        let calls: Vec<_> = {
            let mut state = self.lock();
            state
                .subscribers
                .iter_mut()
                .filter(|(_, sub)| !sub.removing)
                .map(|(&token, sub)| {
                    sub.in_flight += 1;
                    (token, sub.callback, sub.context)
                })
                .collect()
        };
        for (token, callback, context) in calls {
            // SAFETY: The token's drain pins its context until this call returns.
            // No registry, callback or frame mutex is held across foreign code.
            unsafe { callback(id, ptr::with_exposed_provenance_mut(context)) };
            let mut state = self.lock();
            if let Some(sub) = state.subscribers.get_mut(&token) {
                sub.in_flight -= 1;
                if sub.in_flight == 0 && sub.removing {
                    self.drained.notify_all();
                }
            }
        }
    }
}

struct PublishedFrame {
    sequence: u64,
    frame: Arc<PixelFrame>,
    filter: Option<Arc<OnceLock<Arc<PixelFrame>>>>,
}

#[repr(C)]
pub struct PreviewFrame {
    pixels: *const u8,
    width: u32,
    height: u32,
}

#[cfg(target_os = "windows")]
#[repr(C)]
pub struct RenderFrame {
    planes: [*const u8; 3],
    strides: [u32; 3],
    width: u32,
    height: u32,
    layout: u32,
    sharpness: u32,
    sequence: u64,
}

#[cfg(target_os = "windows")]
#[repr(C)]
pub struct D3d11RenderFrame {
    texture: *mut c_void,
    subresource: u32,
    x: u32,
    y: u32,
    width: u32,
    height: u32,
    sharpness: u32,
    sequence: u64,
}

#[cfg(target_os = "windows")]
#[repr(C)]
pub struct D3d11PlanarFrame {
    planes: [*mut c_void; 3],
    width: u32,
    height: u32,
    sharpness: u32,
    sequence: u64,
}

fn viewers() -> &'static Mutex<HashMap<u64, Arc<Viewer>>> {
    VIEWERS.get_or_init(|| Mutex::new(HashMap::new()))
}

pub(crate) fn lookup(id: u64) -> Option<Arc<Viewer>> {
    viewers().lock().ok()?.get(&id).cloned()
}

/// A failed allocation can also mean invalid options or missing file grants.
#[unsafe(no_mangle)]
pub extern "C" fn nexdesk_m2_viewers_full() -> bool {
    crate::ffi_guard(false, || {
        viewers()
            .lock()
            .is_ok_and(|registry| registry.len() >= MAX_VIEWERS)
    })
}

impl Viewer {
    pub(crate) fn update_visibility(&self, token: u64, visible: Option<bool>) -> bool {
        let Some(desktop) = &self.desktop else {
            return false;
        };
        // Serialize validation, mutation and publication so an old vote cannot
        // arrive after unsubscribe. Never hold this lock across a callback drain.
        let mut votes = self.visibility.lock().unwrap_or_else(|e| e.into_inner());
        if self.disconnected.load(Acquire) {
            return false;
        }
        if let Some(visible) = visible {
            if token != 0
                && self
                    .callbacks
                    .lock()
                    .subscribers
                    .get(&token)
                    .is_none_or(|sub| sub.removing)
            {
                return false;
            }
            votes.insert(token, visible);
        } else if votes.remove(&token).is_none() {
            return false;
        }
        desktop.set_video_visible(votes.is_empty() || votes.values().any(|&v| v));
        true
    }

    pub(crate) fn create(
        desktop: Option<DesktopContext>,
        cancel: oneshot::Sender<()>,
    ) -> Option<(u64, Arc<Self>)> {
        Self::create_in(viewers(), desktop, cancel)
    }

    fn create_in(
        registry: &Mutex<HashMap<u64, Arc<Self>>>,
        desktop: Option<DesktopContext>,
        cancel: oneshot::Sender<()>,
    ) -> Option<(u64, Arc<Self>)> {
        let id = NEXT_ID.fetch_add(1, Relaxed);
        let viewer = Arc::new(Self {
            id,
            refs: AtomicUsize::new(1),
            disconnected: AtomicBool::new(false),
            callbacks: FrameCallbacks::default(),
            visibility: Mutex::default(),
            status: AtomicU32::new(CONNECTING),
            latest: Mutex::new(None),
            sharpness: AtomicU16::new(100),
            revision: AtomicU64::new(0),
            cancel: Mutex::new(Some(cancel)),
            presented: AtomicU64::new(0),
            last_presented: AtomicU64::new(0),
            last_texture_wait_us: AtomicU64::new(0),
            render: AtomicU64::new(0),
            desktop,
        });
        let mut registry = registry.lock().ok()?;
        if registry.len() >= MAX_VIEWERS || id == 0 || registry.contains_key(&id) {
            return None;
        }
        registry.insert(id, viewer.clone());
        Some((id, viewer))
    }

    pub(crate) fn render_metrics(&self) -> (Option<&'static str>, Option<f64>) {
        let sample = self.render.load(Relaxed);
        let micros = sample & u64::from(u32::MAX);
        let backend = match sample >> 32 {
            1 => Some("cpu"),
            2 => Some("gpu_upload"),
            3 => Some("gpu_native"),
            _ => None,
        };
        (backend, (micros > 0).then_some(micros as f64 / 1_000.0))
    }

    fn record_render(&self, backend: u64, micros: u64) {
        let previous = self.render.swap((backend << 32) | micros, Relaxed);
        // Timing is sampled with media stats. Only backend changes need an immediate refresh.
        if previous >> 32 != backend
            && let Some(desktop) = &self.desktop
        {
            desktop.info_revision.changed();
        }
    }

    fn report_cpu_render(&self, sequence: u64, frame: &PixelFrame, started: Instant) {
        let elapsed = started.elapsed();
        // Keep the conversion cost when the engine requests the same cached
        // frame again. Record a sample immediately on switching to CPU.
        if mark_presented(self, sequence, frame) || self.render.load(Relaxed) >> 32 != 1 {
            let micros = elapsed.as_micros().clamp(1, u128::from(u32::MAX)) as u64;
            self.record_render(1, micros);
        }
    }

    pub(crate) fn publish(&self, frame: PixelFrame) -> bool {
        let Ok(mut latest) = self.latest.lock() else {
            return false;
        };
        if let Some(desktop) = &self.desktop
            && latest.as_ref().is_none_or(|old| {
                (old.frame.width, old.frame.height) != (frame.width, frame.height)
            })
        {
            desktop.info_revision.changed();
        }
        *latest = Some(PublishedFrame {
            sequence: self.revision.fetch_add(1, Relaxed) + 1,
            frame: Arc::new(frame),
            filter: (self.sharpness.load(Relaxed) != 100).then(Arc::default),
        });
        self.set_status(STREAMING);
        drop(latest);
        self.callbacks.notify(self.id);
        true
    }

    pub(crate) fn set_status(&self, status: u32) {
        if self.status.swap(status, Relaxed) != status
            && let Some(desktop) = &self.desktop
        {
            desktop.info_revision.changed();
        }
    }

    pub(crate) fn status(&self) -> u32 {
        self.status.load(Relaxed)
    }

    pub(crate) fn clear(&self) {
        if let Ok(mut latest) = self.latest.lock()
            && latest.take().is_some()
            && let Some(desktop) = &self.desktop
        {
            desktop.info_revision.changed();
        }
    }
}

/// Establishes a read-only session asynchronously; zero indicates invalid arguments or capacity.
///
/// # Safety
/// Each non-null text pointer with a length in 1..=128 must point at a single
/// readable allocation of that length for the duration of the call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn nexdesk_m1_connect(
    address: *const u8,
    address_len: usize,
    port: u16,
    code: *const u8,
    code_len: usize,
    identity: *const u8,
    identity_len: usize,
) -> u64 {
    crate::ffi_guard(0, || {
        // SAFETY: Text is borrowed only while parsing caller-provided buffers during this call.
        let (address, code, identity) = unsafe {
            (
                input_text(address, address_len),
                input_text(code, code_len),
                input_text(identity, identity_len),
            )
        };
        let (Ok(address), Ok(code), Ok(identity)) = (address, code, identity) else {
            return 0;
        };
        let Ok(address) = LanEndpoint::parse(address, &port.to_string()) else {
            return 0;
        };
        let Ok(code) = AccessCode::parse(code.as_bytes()) else {
            return 0;
        };
        let trusted = if identity.trim().is_empty() {
            None
        } else if let Ok(host) = identity.parse() {
            Some(host)
        } else {
            return 0;
        };
        let (cancel, canceled) = oneshot::channel();
        let Some((id, viewer)) = Viewer::create(None, cancel) else {
            return 0;
        };
        let Ok(runtime) = crate::runtime() else {
            nexdesk_m1_disconnect(id);
            return 0;
        };
        runtime.spawn(async move {
            let status = tokio::select! {
                _ = canceled => STOPPED,
                result = receive(&viewer, address.socket_addr(), code, trusted) => result,
            };
            viewer.set_status(status);
            viewer.clear();
        });
        id
    })
}

pub(crate) async fn lan_trust(
    address: SocketAddr,
    identity: Option<HostIdentity>,
) -> Result<LanTrust, SessionError> {
    let min_pairing_version =
        tokio::task::spawn_blocking(move || Store::open()?.min_pairing_version(address))
            .await
            .map_err(|_| SessionError::PairingStorage)?
            .map_err(|_| SessionError::PairingStorage)?;
    Ok(LanTrust {
        identity,
        min_pairing_version,
    })
}

pub(crate) async fn record_pairing(
    address: SocketAddr,
    trust: LanTrust,
    version: u8,
    token: u64,
) -> Result<(), SessionError> {
    if version > trust.min_pairing_version {
        tokio::task::spawn_blocking(move || {
            Store::open()?.record_pairing_version(address, version, token)
        })
        .await
        .map_err(|_| SessionError::PairingStorage)?
        .map_err(|_| SessionError::PairingStorage)?;
    }
    Ok(())
}

async fn receive(
    viewer: &Viewer,
    address: SocketAddr,
    code: AccessCode,
    trusted: Option<HostIdentity>,
) -> u32 {
    let token = credential_write_token();
    let Ok(trust) = lan_trust(address, trusted).await else {
        return MEDIA_FAILED;
    };
    let mut session = match connect(address, code, trust).await {
        Ok(session) => session,
        Err(SessionError::Pairing(PairingError::IdentityChanged)) => return HOST_CHANGED,
        Err(SessionError::Rejected | SessionError::Pairing(_)) => return REJECTED,
        Err(SessionError::PairingDowngrade) => return crate::desktop::PAIRING_DOWNGRADE,
        Err(SessionError::Unreachable) => return UNREACHABLE,
        Err(SessionError::Busy) => return BUSY,
        Err(_) => return MEDIA_FAILED,
    };
    if record_pairing(address, trust, session.pairing_version, token)
        .await
        .is_err()
    {
        return MEDIA_FAILED;
    }
    let mut received = false;
    loop {
        match tokio::time::timeout(Duration::from_secs(8), session.view.next_frame()).await {
            Ok(Ok(Some(frame))) => {
                if !viewer.publish(frame) {
                    return MEDIA_FAILED;
                }
                received = true;
            }
            Ok(Ok(None)) => return STOPPED,
            Ok(Err(_)) => return MEDIA_FAILED,
            Err(_) if session.view.has_ended() => return STOPPED,
            Err(_) if !received => return MEDIA_FAILED,
            Err(_) => continue,
        }
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn nexdesk_m1_status(id: u64) -> u32 {
    crate::ffi_guard(STOPPED, || {
        lookup(id).map_or(STOPPED, |viewer| viewer.status())
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn nexdesk_m2_retain_viewer(id: u64) -> bool {
    crate::ffi_guard(false, || {
        let Some(viewer) = lookup(id) else {
            return false;
        };
        viewer
            .refs
            .fetch_update(AcqRel, Acquire, |refs| {
                if refs == 0 || viewer.disconnected.load(Acquire) {
                    return None;
                }
                refs.checked_add(1)
            })
            .is_ok()
            && !viewer.disconnected.load(Acquire)
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn nexdesk_m2_release_viewer(id: u64) -> bool {
    crate::ffi_guard(false, || {
        let Some(viewer) = lookup(id) else {
            return false;
        };
        if viewer.refs.fetch_update(AcqRel, Acquire, |refs| {
            if viewer.disconnected.load(Acquire) {
                return None;
            }
            refs.checked_sub(1)
        }) != Ok(1)
        {
            return false;
        }
        nexdesk_m1_disconnect(id);
        true
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn nexdesk_m1_disconnect(id: u64) {
    crate::ffi_guard((), || {
        let Some(viewer) = lookup(id) else { return };
        let already_disconnected = viewer.disconnected.swap(true, AcqRel);
        viewer.refs.store(0, Release);
        // Keep the entry discoverable until all callbacks drain: a concurrent
        // detach must observe the same barrier even when disconnect wins the race.
        viewer.callbacks.stop_all();
        if already_disconnected {
            return;
        }
        if let Ok(mut registry) = viewers().lock() {
            registry.remove(&id);
        }
        if let Ok(mut cancel) = viewer.cancel.lock()
            && let Some(sender) = cancel.take()
        {
            let _ = sender.send(());
        }
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn nexdesk_m1_stop(id: u64) {
    nexdesk_m1_disconnect(id);
}

/// # Safety
/// The callback must be thread-safe, must not unwind, and must not synchronously
/// replace/unregister or stop this viewer. Its context must remain valid until
/// unregister, replacement or stop returns. Queued UI work owns its own lifetime.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn nexdesk_m1_set_frame_callback(
    id: u64,
    callback: Option<FrameCallback>,
    user_data: *mut c_void,
) {
    crate::ffi_guard((), || {
        if let Some(viewer) = lookup(id) {
            viewer
                .callbacks
                .replace_legacy(callback.map(|f| (f, user_data.expose_provenance())));
        }
    });
}

/// # Safety
/// The callback must be thread-safe and must not unwind or synchronously drain
/// callbacks on this viewer. Keep its context alive until unsubscribe or stop returns.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn nexdesk_m1_subscribe_frames(
    id: u64,
    callback: Option<FrameCallback>,
    user_data: *mut c_void,
) -> u64 {
    crate::ffi_guard(0, || {
        let (Some(viewer), Some(callback)) = (lookup(id), callback) else {
            return 0;
        };
        if viewer.disconnected.load(Acquire) {
            return 0;
        }
        viewer
            .callbacks
            .subscribe(callback, user_data.expose_provenance())
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn nexdesk_m1_unsubscribe_frames(id: u64, token: u64) {
    crate::ffi_guard((), || {
        if token != 0
            && let Some(viewer) = lookup(id)
        {
            viewer.callbacks.unsubscribe(token);
            viewer.update_visibility(token, None);
        }
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn nexdesk_m1_frame_sequence(id: u64) -> u64 {
    crate::ffi_guard(0, || {
        lookup(id)
            .and_then(|viewer| {
                viewer
                    .latest
                    .lock()
                    .ok()?
                    .as_ref()
                    .map(|frame| frame.sequence)
            })
            .unwrap_or(0)
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn nexdesk_m1_presented_frames(id: u64) -> u64 {
    crate::ffi_guard(0, || {
        lookup(id).map_or(0, |viewer| viewer.presented.load(Relaxed))
    })
}

/// Width in the high word and height in the low word, or zero before the first frame.
#[unsafe(no_mangle)]
pub extern "C" fn nexdesk_m1_frame_size(id: u64) -> u64 {
    crate::ffi_guard(0, || {
        lookup(id)
            .and_then(|viewer| {
                viewer.latest.lock().ok()?.as_ref().map(|latest| {
                    (u64::from(latest.frame.width) << 32) | u64::from(latest.frame.height)
                })
            })
            .unwrap_or(0)
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn nexdesk_m1_texture_wait_us(id: u64) -> u64 {
    crate::ffi_guard(0, || {
        lookup(id).map_or(0, |viewer| viewer.last_texture_wait_us.load(Relaxed))
    })
}

/// Leases the newest RGBA frame to the texture callback. Zero return means no frame.
///
/// # Safety
/// When non-null, `output` must be aligned and writable for one `PreviewFrame`.
/// A returned handle must be released exactly once.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn nexdesk_m1_acquire_frame(
    id: u64,
    output: *mut PreviewFrame,
) -> *const c_void {
    crate::ffi_guard(ptr::null(), || {
        if output.is_null() {
            return ptr::null();
        }
        let started = Instant::now();
        let Some((viewer, sequence, frame)) = acquire_latest(id) else {
            return ptr::null();
        };
        let rgba = &*frame.rgba;
        if rgba.is_empty() {
            return ptr::null();
        }
        let pixels = rgba.as_ptr();
        viewer.report_cpu_render(sequence, &frame, started);
        // SAFETY: Caller provides a writable struct. The Arc lease keeps pixels valid.
        unsafe {
            output.write(PreviewFrame {
                pixels,
                width: frame.width,
                height: frame.height,
            })
        };
        Arc::into_raw(frame).cast::<c_void>()
    })
}

/// Leases original planes and the current shader strength to the Windows renderer.
///
/// # Safety
/// The output is writable and the returned lease follows the same ownership
/// contract as `nexdesk_m1_acquire_frame`.
#[cfg(target_os = "windows")]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn nexdesk_m1_acquire_render_frame(
    id: u64,
    output: *mut RenderFrame,
) -> *const c_void {
    // SAFETY: The caller provides the same descriptor as the optional v2 entry point.
    unsafe { nexdesk_m1_acquire_render_frame_v2(id, output, ptr::null_mut()) }
}

/// # Safety
/// `output` and a non-null `color_space` must be writable. The returned lease
/// must be released exactly once after the renderer has finished reading it.
#[cfg(target_os = "windows")]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn nexdesk_m1_acquire_render_frame_v2(
    id: u64,
    output: *mut RenderFrame,
    color_space: *mut u32,
) -> *const c_void {
    crate::ffi_guard(ptr::null(), || {
        let Some((sequence, frame, sharpness)) = original_frame(id).filter(|_| !output.is_null())
        else {
            return ptr::null();
        };
        let color = frame.video_color_space();
        let (layout, planes) =
            if color_space.is_null() && color == nexdesk_media::VideoColorSpace::Bt709Full {
                // Legacy renderers expect studio-range YUV. Supply converted RGBA.
                (
                    0,
                    [
                        (&*frame.rgba, frame.width * 4),
                        (&[] as &[u8], 0),
                        (&[] as &[u8], 0),
                    ],
                )
            } else {
                frame.render_planes()
            };
        if planes[0].0.is_empty() {
            return ptr::null();
        }
        // SAFETY: Caller supplied the output, and the returned lease pins all planes.
        unsafe {
            if !color_space.is_null() {
                color_space.write(color as u32);
            }
            output.write(RenderFrame {
                planes: planes.map(|(bytes, _)| {
                    if bytes.is_empty() {
                        ptr::null()
                    } else {
                        bytes.as_ptr()
                    }
                }),
                strides: planes.map(|(_, stride)| stride),
                width: frame.width,
                height: frame.height,
                layout,
                sharpness,
                sequence,
            });
        }
        Arc::into_raw(frame).cast()
    })
}

/// # Safety
/// The output must be writable. Release the returned frame lease exactly once
/// after the GPU has finished reading the indicated subresource.
#[cfg(target_os = "windows")]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn nexdesk_m1_acquire_d3d11_render_frame(
    id: u64,
    output: *mut D3d11RenderFrame,
) -> *const c_void {
    // SAFETY: The caller provides a writable descriptor for the lifetime of this call.
    unsafe { nexdesk_m1_acquire_d3d11_render_frame_v2(id, output, ptr::null_mut()) }
}

/// # Safety
/// `output` and a non-null `color_space` must be writable. Release the lease
/// once after GPU completion, as for the first version of the ABI.
#[cfg(target_os = "windows")]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn nexdesk_m1_acquire_d3d11_render_frame_v2(
    id: u64,
    output: *mut D3d11RenderFrame,
    color_space: *mut u32,
) -> *const c_void {
    crate::ffi_guard(ptr::null(), || {
        let Some((sequence, frame, sharpness)) = original_frame(id).filter(|_| !output.is_null())
        else {
            return ptr::null();
        };
        let Some(texture) = frame.windows_texture() else {
            return ptr::null();
        };
        let color = frame.video_color_space();
        if color_space.is_null() && color == nexdesk_media::VideoColorSpace::Bt709Full {
            return ptr::null();
        }
        // SAFETY: Caller owns the output and the Arc pins the decoder's sample.
        unsafe {
            if !color_space.is_null() {
                color_space.write(color as u32);
            }
            output.write(D3d11RenderFrame {
                texture: texture.texture.as_ptr(),
                subresource: texture.subresource,
                x: texture.x,
                y: texture.y,
                width: frame.width,
                height: frame.height,
                sharpness,
                sequence,
            });
        }
        Arc::into_raw(frame).cast()
    })
}

#[cfg(any(target_os = "windows", target_os = "macos"))]
fn original_frame(id: u64) -> Option<(u64, Arc<PixelFrame>, u32)> {
    let viewer = lookup(id)?;
    let guard = viewer.latest.lock().ok()?;
    let latest = guard.as_ref()?;
    Some((
        latest.sequence,
        latest.frame.clone(),
        u32::from(viewer.sharpness.load(Relaxed)),
    ))
}

/// # Safety
/// The descriptor must be writable. Keep the returned lease through the
/// GPU fence and release it with nexdesk_m1_release_frame.
#[cfg(target_os = "windows")]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn nexdesk_m1_acquire_d3d11_planar_frame(
    id: u64,
    output: *mut D3d11PlanarFrame,
) -> *const c_void {
    crate::ffi_guard(ptr::null(), || {
        let Some((sequence, frame, sharpness)) = original_frame(id).filter(|_| !output.is_null())
        else {
            return ptr::null();
        };
        let Some(texture) = frame.windows_texture_444() else {
            return ptr::null();
        };
        // SAFETY: The descriptor belongs to the caller and the Arc pins every plane.
        unsafe {
            output.write(D3d11PlanarFrame {
                planes: texture.planes.map(std::ptr::NonNull::as_ptr),
                width: frame.width,
                height: frame.height,
                sharpness,
                sequence,
            });
        }
        Arc::into_raw(frame).cast()
    })
}

/// # Safety
/// All four output pointers must be writable. The returned lease must be
/// released via release_frame. The retained CVPixelBuffer is released separately.
#[cfg(target_os = "macos")]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn nexdesk_m1_acquire_cv_render_frame(
    id: u64,
    image: *mut *const c_void,
    sequence: *mut u64,
    color: *mut i32,
    sharpness: *mut u32,
) -> *const c_void {
    // SAFETY: The caller supplies the destinations specified by this ABI.
    unsafe { acquire_cv_render_frame(id, image, sequence, color, sharpness, ptr::null_mut()) }
}

/// # Safety
/// All output pointers must be writable. Release the lease and the retained
/// CVPixelBuffer separately. The packed size is visible width/height, not the
/// padded dimensions of the decoder's IOSurface.
#[cfg(target_os = "macos")]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn nexdesk_m1_acquire_cv_render_frame_v2(
    id: u64,
    image: *mut *const c_void,
    sequence: *mut u64,
    color: *mut i32,
    sharpness: *mut u32,
    visible_size: *mut u64,
) -> *const c_void {
    if visible_size.is_null() {
        return ptr::null();
    }
    // SAFETY: The caller supplies all destinations, including the visible size.
    unsafe { acquire_cv_render_frame(id, image, sequence, color, sharpness, visible_size) }
}

#[cfg(target_os = "macos")]
unsafe fn acquire_cv_render_frame(
    id: u64,
    image: *mut *const c_void,
    sequence: *mut u64,
    color: *mut i32,
    sharpness: *mut u32,
    visible_size: *mut u64,
) -> *const c_void {
    crate::ffi_guard(ptr::null(), || {
        if image.is_null() || sequence.is_null() || color.is_null() || sharpness.is_null() {
            return ptr::null();
        }
        let Some((revision, frame, strength)) = original_frame(id) else {
            return ptr::null();
        };
        let Some((retained, matrix)) = frame.retain_nv12(!visible_size.is_null()) else {
            return ptr::null();
        };
        // SAFETY: The caller owns all four destinations and accepts the CoreVideo reference.
        unsafe {
            image.write(retained);
            sequence.write(revision);
            color.write(matrix);
            sharpness.write(strength);
            if !visible_size.is_null() {
                visible_size.write((u64::from(frame.width) << 32) | u64::from(frame.height));
            }
        }
        Arc::into_raw(frame).cast()
    })
}

/// # Safety
/// `frame` must be a live lease from a native render-frame acquisition.
#[cfg(any(target_os = "windows", target_os = "macos"))]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn nexdesk_m1_report_gpu_render(
    id: u64,
    frame: *const c_void,
    sequence: u64,
    render_us: u32,
) {
    let backend = if cfg!(target_os = "windows") { 2 } else { 3 };
    // SAFETY: The caller retains the frame from acquisition through reporting.
    unsafe { report_gpu_render(id, frame, sequence, render_us, backend) }
}

/// # Safety
/// `frame` must be a live lease from the D3D11 renderer.
#[cfg(target_os = "windows")]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn nexdesk_m1_report_d3d11_render(
    id: u64,
    frame: *const c_void,
    sequence: u64,
    render_us: u32,
) {
    // SAFETY: The caller retains the frame from acquisition through reporting.
    unsafe { report_gpu_render(id, frame, sequence, render_us, 3) }
}

#[cfg(any(target_os = "windows", target_os = "macos"))]
unsafe fn report_gpu_render(
    id: u64,
    frame: *const c_void,
    sequence: u64,
    render_us: u32,
    backend: u64,
) {
    crate::ffi_guard((), || {
        if let Some(viewer) = lookup(id).filter(|_| !frame.is_null()) {
            // SAFETY: The raster callback still owns the corresponding Arc ref.
            let frame = unsafe { &*frame.cast::<PixelFrame>() };
            mark_presented(&viewer, sequence, frame);
            viewer.record_render(backend, u64::from(render_us));
        }
    });
}

fn acquire_latest(id: u64) -> Option<(Arc<Viewer>, u64, Arc<PixelFrame>)> {
    let viewer = lookup(id)?;
    let (sequence, source, filter, strength) = {
        let guard = viewer.latest.lock().ok()?;
        let latest = guard.as_ref()?;
        (
            latest.sequence,
            latest.frame.clone(),
            latest.filter.clone(),
            viewer.sharpness.load(Relaxed),
        )
    };
    let frame = match filter {
        Some(cache) => cache
            .get_or_init(|| Arc::new(source.with_sharpness(strength)))
            .clone(),
        None => source,
    };
    Some((viewer, sequence, frame))
}

/// Apply the local filter to the current texture, including a stationary image.
#[unsafe(no_mangle)]
pub extern "C" fn nexdesk_m1_set_sharpness(id: u64, percent: u16) -> bool {
    crate::ffi_guard(false, || {
        if percent > 300 {
            return false;
        }
        let Some(viewer) = lookup(id) else {
            return false;
        };
        let Ok(mut latest) = viewer.latest.lock() else {
            return false;
        };
        if viewer.sharpness.swap(percent, Relaxed) != percent
            && let Some(frame) = latest.as_mut()
        {
            frame.sequence = viewer.revision.fetch_add(1, Relaxed) + 1;
            frame.filter = (percent != 100).then(Arc::default);
            drop(latest);
            viewer.callbacks.notify(id);
        }
        true
    })
}

fn mark_presented(viewer: &Viewer, sequence: u64, frame: &PixelFrame) -> bool {
    // This metric counts distinct viewer revisions, never individual texture reads.
    let advanced = viewer.last_presented.fetch_max(sequence, Relaxed) < sequence;
    if advanced {
        viewer.presented.fetch_add(1, Relaxed);
        viewer.last_texture_wait_us.store(
            frame
                .decoded_at
                .elapsed()
                .as_micros()
                .min(u128::from(u64::MAX)) as u64,
            Relaxed,
        );
    }
    advanced
}

/// Writes straight into the macOS texture's locked BGRA surface. A resolution
/// change between allocation and acquisition returns false and skips that draw.
///
/// # Safety
/// The caller must exclusively own `length` writable bytes at `destination`
/// for the duration of this call. No pointer escapes the call.
#[cfg(target_os = "macos")]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn nexdesk_m1_copy_bgra(
    id: u64,
    width: u32,
    height: u32,
    destination: *mut u8,
    stride: u32,
    length: usize,
) -> bool {
    crate::ffi_guard(false, || {
        let started = Instant::now();
        let Some((viewer, sequence, frame)) = acquire_latest(id) else {
            return false;
        };
        let Some(required) = (stride as usize).checked_mul(height as usize) else {
            return false;
        };
        if destination.is_null()
            || width != frame.width
            || height != frame.height
            || !(width * 4..=65_536).contains(&stride)
            || required > length
        {
            return false;
        }
        // SAFETY: Caller has locked the OS buffer for writing; the required prefix
        // is bounded by its declared size and the validated decoded dimensions.
        let target = unsafe { std::slice::from_raw_parts_mut(destination, required) };
        let written = frame.copy_bgra(target, stride);
        if written {
            viewer.report_cpu_render(sequence, &frame, started);
        }
        written
    })
}

/// Releases a lease acquired by the texture callback.
///
/// # Safety
/// The handle must be null or returned by a frame acquisition and not yet released.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn nexdesk_m1_release_frame(frame: *const c_void) {
    crate::ffi_guard((), || {
        if !frame.is_null() {
            // SAFETY: The caller transfers the matching Arc reference exactly once.
            drop(unsafe { Arc::from_raw(frame.cast::<PixelFrame>()) });
        }
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::{Barrier, mpsc};

    #[test]
    fn registry_accepts_both_session_quotas_and_reuses_released_capacity() {
        let registry = Mutex::new(HashMap::new());
        let allocate = || Viewer::create_in(&registry, None, oneshot::channel().0);
        for _ in 0..(16 + 16) {
            assert!(allocate().is_some());
        }
        assert!(allocate().is_none());
        if let Ok(mut entries) = registry.lock() {
            let id = entries.keys().next().copied().expect("allocated viewers");
            entries.remove(&id);
        }
        assert!(allocate().is_some());
        assert!(allocate().is_none());
    }

    #[cfg(target_os = "windows")]
    #[test]
    fn mf_decoder_frame_reaches_native_or_portable_preview() {
        use nexdesk_media::{DecodeOutput, FrameSize, WindowsCodec, WindowsDecoder};

        const IDR: &[u8] =
            include_bytes!("../../nexdesk-media/fixtures/windows-openh264-sdr-1080p.h264");
        let size = FrameSize {
            width: 1920,
            height: 1080,
        };
        for prefer_hardware in [false, true] {
            let Ok(mut decoder) =
                WindowsDecoder::open(WindowsCodec::H264, size, 60, prefer_hardware)
            else {
                // Some Windows CI images lack the optional Media Foundation codecs.
                return;
            };
            // An asynchronous MFT can consume the first IDR and ask for more
            // input before publishing it. Give each subsequent unit a distinct
            // timestamp so a later picture cannot satisfy the first-frame check.
            const FIRST: i64 = 123;
            const INTERVAL: i64 = 1_000_000 / 60;
            let mut input = FIRST;
            let frame = loop {
                match decoder.push(IDR, input, true).unwrap() {
                    DecodeOutput::Frame {
                        frame,
                        timestamp_us,
                        consumed,
                        ..
                    } => {
                        assert_eq!(timestamp_us, FIRST);
                        assert!(consumed || input > FIRST, "first IDR was not consumed");
                        break frame;
                    }
                    DecodeOutput::MoreInput if input < FIRST + 3 * INTERVAL => {
                        input += INTERVAL;
                    }
                    _ => {
                        panic!("decoder did not deliver the first IDR (hardware={prefer_hardware})")
                    }
                }
            };
            let texture = frame.windows_texture().map(|view| view.texture);
            assert!(prefer_hardware || texture.is_none());
            let (tx, _rx) = oneshot::channel();
            let (id, viewer) = Viewer::create(None, tx).unwrap();
            assert!(viewer.publish(frame));
            drop(decoder);

            let mut d3d11 = std::mem::MaybeUninit::<D3d11RenderFrame>::uninit();
            // SAFETY: All output locations are writable. Acquired leases are
            // released after inspection, with no GPU work queued in this test.
            unsafe {
                let lease = nexdesk_m1_acquire_d3d11_render_frame(id, d3d11.as_mut_ptr());
                if let Some(texture) = texture {
                    assert!(!lease.is_null());
                    let rendered = d3d11.assume_init();
                    assert_eq!(rendered.texture, texture.as_ptr());
                    assert_eq!((rendered.width, rendered.height), (size.width, size.height));
                    nexdesk_m1_report_d3d11_render(id, lease, rendered.sequence, 125);
                    assert_eq!(viewer.render_metrics(), (Some("gpu_native"), Some(0.125)));
                    nexdesk_m1_release_frame(lease);
                } else {
                    assert!(lease.is_null());
                }
                let mut portable = std::mem::MaybeUninit::<PreviewFrame>::uninit();
                let lease = nexdesk_m1_acquire_frame(id, portable.as_mut_ptr());
                assert!(!lease.is_null());
                let second = nexdesk_m1_acquire_frame(id, portable.as_mut_ptr());
                assert!(!second.is_null());
                let portable = portable.assume_init();
                assert_eq!((portable.width, portable.height), (size.width, size.height));
                assert_eq!(nexdesk_m1_presented_frames(id), 1);
                viewer.clear();
                nexdesk_m1_release_frame(lease);
                assert_eq!(*portable.pixels.add(3), 255);
                nexdesk_m1_release_frame(second);
            }
            nexdesk_m1_disconnect(id);
        }
    }

    struct CallbackProbe {
        entered: Barrier,
        finish: Barrier,
        calls: AtomicUsize,
    }

    impl CallbackProbe {
        fn new() -> Self {
            Self {
                entered: Barrier::new(2),
                finish: Barrier::new(2),
                calls: AtomicUsize::default(),
            }
        }
    }

    unsafe extern "C" fn count_frame(_: u64, context: *mut c_void) {
        // SAFETY: The tests keep their counters alive through the drain.
        unsafe { &*context.cast::<AtomicUsize>() }.fetch_add(1, Relaxed);
    }

    #[test]
    fn draining_one_subscription_keeps_other_callbacks_live() {
        let (id, viewer) = Viewer::create(None, oneshot::channel().0).unwrap();
        let probe = CallbackProbe::new();
        let counter = AtomicUsize::default();
        let (a, b) = thread::scope(|scope| {
            // SAFETY: Both contexts outlive their subscriptions.
            let a = scope.spawn(|| unsafe {
                nexdesk_m1_subscribe_frames(
                    id,
                    Some(blocking_frame),
                    ptr::from_ref(&probe).cast_mut().cast(),
                )
            });
            // SAFETY: The counter is atomic and remains alive through unsubscribe.
            let b = unsafe {
                nexdesk_m1_subscribe_frames(
                    id,
                    Some(count_frame),
                    ptr::from_ref(&counter).cast_mut().cast(),
                )
            };
            (a.join().unwrap(), b)
        });
        assert!(a > 0 && b > 0 && a != b);
        thread::scope(|scope| {
            scope.spawn(|| viewer.callbacks.notify(id));
            probe.entered.wait();
            let remove = scope.spawn(|| nexdesk_m1_unsubscribe_frames(id, a));
            let draining = wait_for_removal(&viewer, a);
            let before = counter.load(Relaxed);
            if draining {
                viewer.callbacks.notify(id);
            }
            let received = counter.load(Relaxed) - before;
            let early = remove.is_finished();
            probe.finish.wait();
            assert!(draining && !early);
            assert_eq!(received, 1);
        });
        assert_eq!(probe.calls.load(Relaxed), 1);
        assert_eq!(counter.load(Relaxed), 2);
        // The legacy slot may coexist with B and only clears itself.
        let legacy = AtomicUsize::default();
        // SAFETY: The counter stays in scope until slot zero is drained.
        unsafe {
            nexdesk_m1_set_frame_callback(
                id,
                Some(count_frame),
                ptr::from_ref(&legacy).cast_mut().cast(),
            );
            nexdesk_m1_unsubscribe_frames(id, 0);
            viewer.callbacks.notify(id);
            nexdesk_m1_set_frame_callback(id, None, ptr::null_mut());
        }
        viewer.callbacks.notify(id);
        assert_eq!(legacy.load(Relaxed), 1);
        assert_eq!(counter.load(Relaxed), 4);
        nexdesk_m1_unsubscribe_frames(id, b);
        viewer.callbacks.notify(id);
        assert_eq!(counter.load(Relaxed), 4);
        nexdesk_m1_stop(id);
    }

    #[test]
    fn idle_token_detaches_during_another_callback_but_force_stop_waits() {
        let (tx, mut cancelled) = oneshot::channel();
        let (id, viewer) = Viewer::create(None, tx).unwrap();
        assert!(nexdesk_m2_retain_viewer(id));
        let probe = CallbackProbe::new();
        // SAFETY: The probe remains live until the disconnect has drained the callback.
        let busy = unsafe {
            nexdesk_m1_subscribe_frames(
                id,
                Some(blocking_frame),
                ptr::from_ref(&probe).cast_mut().cast(),
            )
        };
        assert_ne!(busy, 0);
        thread::scope(|scope| {
            scope.spawn(|| viewer.callbacks.notify(id));
            probe.entered.wait();
            // Register after the snapshot so the second token has no pending call.
            // SAFETY: The atomic counter also lives until all threads finish.
            let idle = unsafe {
                nexdesk_m1_subscribe_frames(
                    id,
                    Some(count_frame),
                    ptr::from_ref(&probe.calls).cast_mut().cast(),
                )
            };
            let (done, completed) = mpsc::channel();
            scope.spawn(move || {
                nexdesk_m1_unsubscribe_frames(id, idle);
                done.send(()).unwrap();
            });
            let detached = completed.recv_timeout(Duration::from_secs(5)).is_ok();
            let stop = scope.spawn(|| nexdesk_m1_stop(id));
            let draining = wait_for_removal(&viewer, busy);
            let early = stop.is_finished();
            let retained = nexdesk_m2_retain_viewer(id);
            probe.finish.wait();
            assert!(idle != 0 && detached);
            assert!(draining && !early && !retained);
        });
        assert_eq!(viewer.refs.load(Acquire), 0);
        assert!(lookup(id).is_none());
        assert_eq!(cancelled.try_recv(), Ok(()));
    }

    #[test]
    fn only_last_release_disconnects_and_a_closed_viewer_cannot_be_retained() {
        let (tx, mut cancelled) = oneshot::channel();
        let (id, viewer) = Viewer::create(None, tx).unwrap();
        viewer.set_status(STREAMING);
        assert!(nexdesk_m2_retain_viewer(id));
        assert_eq!(viewer.refs.load(Acquire), 2);
        assert!(!nexdesk_m2_release_viewer(id));
        assert_eq!(nexdesk_m1_status(id), STREAMING);
        assert_eq!(
            cancelled.try_recv(),
            Err(oneshot::error::TryRecvError::Empty)
        );
        assert!(nexdesk_m2_release_viewer(id));
        assert_eq!(cancelled.try_recv(), Ok(()));
        assert!(lookup(id).is_none());
        assert_eq!(viewer.refs.load(Acquire), 0);
        assert!(!nexdesk_m2_retain_viewer(id));
        assert!(!nexdesk_m2_release_viewer(id));
    }

    #[test]
    fn concurrent_owners_have_exactly_one_final_release() {
        let (id, _) = Viewer::create(None, oneshot::channel().0).unwrap();
        let start = Barrier::new(9);
        let last = AtomicUsize::default();
        thread::scope(|scope| {
            for _ in 0..8 {
                scope.spawn(|| {
                    let retained = nexdesk_m2_retain_viewer(id);
                    start.wait();
                    assert!(retained);
                    if nexdesk_m2_release_viewer(id) {
                        last.fetch_add(1, Relaxed);
                    }
                });
            }
            start.wait();
            if nexdesk_m2_release_viewer(id) {
                last.fetch_add(1, Relaxed);
            }
        });
        assert_eq!(last.load(Relaxed), 1);
        assert!(lookup(id).is_none());
    }

    #[test]
    fn visibility_combines_votes_and_removes_them_with_each_subscription() {
        use crate::desktop::{
            nexdesk_m2_subscription_visible as vote, nexdesk_m2_video_visible as legacy,
        };
        let (context, visible, releases) = DesktopContext::for_visibility_test();
        let (id, _) = Viewer::create(Some(context), oneshot::channel().0).unwrap();
        let counter = AtomicUsize::default();
        // SAFETY: The counter lives until both tokens are drained.
        let subscribe = || unsafe {
            nexdesk_m1_subscribe_frames(
                id,
                Some(count_frame),
                ptr::from_ref(&counter).cast_mut().cast(),
            )
        };
        let (a, b) = (subscribe(), subscribe());
        assert!(*visible.borrow());
        assert!(!vote(id, 0, true));
        assert!(vote(id, b, true));
        assert!(vote(id, a, false));
        assert!(*visible.borrow());
        assert_eq!(*releases.borrow(), 0);
        assert!(vote(id, b, false));
        assert!(!*visible.borrow());
        assert_eq!(*releases.borrow(), 1);
        assert!(vote(id, b, true));
        nexdesk_m1_unsubscribe_frames(id, b);
        assert!(!*visible.borrow());
        assert_eq!(*releases.borrow(), 2);
        assert!(!vote(id, b, true));
        nexdesk_m1_unsubscribe_frames(id, a);
        assert!(*visible.borrow());

        let c = subscribe();
        assert!(legacy(id, false));
        assert!(!*visible.borrow());
        assert!(vote(id, c, true));
        assert!(*visible.borrow());
        assert!(legacy(id, true));
        assert!(vote(id, c, false));
        assert!(*visible.borrow());
        assert!(legacy(id, false));
        nexdesk_m1_unsubscribe_frames(id, c);
        assert!(!*visible.borrow());
        nexdesk_m1_disconnect(id);
    }

    unsafe extern "C" fn blocking_frame(id: u64, context: *mut c_void) {
        // SAFETY: The test owns this probe through the synchronous drain.
        let probe = unsafe { &*context.cast::<CallbackProbe>() };
        nexdesk_m1_frame_sequence(id); // Re-enter the registry and frame mutex.
        probe.calls.fetch_add(1, Relaxed);
        probe.entered.wait();
        probe.finish.wait();
    }

    fn wait_for_removal(viewer: &Viewer, token: u64) -> bool {
        let deadline = Instant::now() + Duration::from_secs(5);
        while Instant::now() < deadline {
            if viewer
                .callbacks
                .lock()
                .subscribers
                .get(&token)
                .is_some_and(|sub| sub.removing)
            {
                return true;
            }
            thread::yield_now();
        }
        false
    }

    #[test]
    fn detach_and_stop_drain_callbacks_before_the_foreign_context_can_drop() {
        for stop in [false, true] {
            let (tx, _rx) = oneshot::channel();
            let (id, viewer) = Viewer::create(None, tx).unwrap();
            let probe = CallbackProbe::new();
            // SAFETY: All threads finish before this stack allocation goes out of scope.
            unsafe {
                nexdesk_m1_set_frame_callback(
                    id,
                    Some(blocking_frame),
                    ptr::from_ref(&probe).cast_mut().cast(),
                );
            }
            thread::scope(|scope| {
                scope.spawn(|| viewer.callbacks.notify(id));
                probe.entered.wait();
                let (done, completed) = mpsc::channel();
                scope.spawn(move || {
                    if stop {
                        nexdesk_m1_stop(id);
                    } else {
                        // SAFETY: Removing a hook has no pointer preconditions.
                        unsafe { nexdesk_m1_set_frame_callback(id, None, ptr::null_mut()) }
                    }
                    done.send(()).unwrap();
                });
                // The test does not unblock until the remover has actually disarmed the hook.
                let draining = wait_for_removal(&viewer, 0);
                let returned_early = completed.try_recv().is_ok();
                probe.finish.wait();
                assert!(draining && !returned_early);
                completed.recv_timeout(Duration::from_secs(5)).unwrap();
            });
            if stop {
                // A producer or registration that looked up the viewer before stop cannot rearm it.
                viewer.callbacks.replace_legacy(Some((blocking_frame, 0)));
                assert!(viewer.callbacks.lock().subscribers.is_empty());
            }
            viewer.callbacks.notify(id);
            assert_eq!(probe.calls.load(Relaxed), 1);
            nexdesk_m1_disconnect(id);
        }
    }
}
