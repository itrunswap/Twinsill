//! A session owns only the protections it successfully enabled. A separate
//! process holds the audio endpoint: abrupt Agent exit closes its stdin.
use std::sync::OnceLock;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PrivacyError {
    Unsupported,
    Unavailable,
    Busy,
}

#[derive(Default, Debug, Clone, Copy, PartialEq, Eq)]
pub struct PrivacyCapabilities(u32);
impl PrivacyCapabilities {
    pub const SCREEN: u32 = 1;
    pub const INPUT: u32 = 2;
    pub const MUTE: u32 = 4;
    pub const fn empty() -> Self {
        Self(0)
    }
    pub fn bits(self) -> u32 {
        self.0
    }

    pub fn probe() -> Self {
        static CAPS: OnceLock<PrivacyCapabilities> = OnceLock::new();
        *CAPS.get_or_init(backend::probe)
    }

    pub fn for_capture(self, backend: Option<&str>) -> Self {
        let excluded = (cfg!(windows) && backend == Some("Windows Graphics Capture"))
            || (cfg!(target_os = "macos") && backend == Some("ScreenCaptureKit (filtered)"));
        if excluded {
            self
        } else {
            Self(self.0 & !Self::SCREEN)
        }
    }
}

#[derive(Default)]
pub struct PrivacyGuard {
    screen: bool,
    mute: Option<backend::AudioLease>,
    escape: Option<Box<dyn Fn() + Send>>,
}
impl PrivacyGuard {
    pub fn set_escape_callback(&mut self, callback: impl Fn() + Send + 'static) {
        self.escape = Some(Box::new(callback));
    }

    pub fn set_privacy_screen(&mut self, enabled: bool) -> Result<(), PrivacyError> {
        if self.screen == enabled {
            return Ok(());
        }
        if enabled && PrivacyCapabilities::probe().bits() & PrivacyCapabilities::SCREEN == 0 {
            return Err(PrivacyError::Unsupported);
        }
        if enabled && self.escape.is_none() {
            return Err(PrivacyError::Unavailable);
        }
        backend::screen(enabled)?;
        self.screen = enabled;
        Ok(())
    }

    pub fn set_block_input(&mut self, enabled: bool) -> Result<(), PrivacyError> {
        // Never suppress the physical keyboard that owns the emergency exit.
        if enabled {
            Err(PrivacyError::Unsupported)
        } else {
            Ok(())
        }
    }

    pub fn set_local_mute(&mut self, enabled: bool) -> Result<(), PrivacyError> {
        if enabled && self.mute.is_none() {
            self.mute = Some(backend::AudioLease::start()?);
        } else if !enabled && let Some(audio) = self.mute.take() {
            audio.restore()?;
        }
        Ok(())
    }

    fn note_local_exit(&mut self) {
        if std::mem::take(&mut self.screen)
            && let Some(callback) = &self.escape
        {
            callback();
        }
    }

    pub fn active(&mut self) -> u32 {
        if self.screen && !backend::visible() {
            // Reap the native thread/hotkey after a local exit.
            let _ = backend::screen(false);
            self.note_local_exit();
        }
        if self.mute.as_mut().is_some_and(|audio| !audio.alive()) {
            self.mute = None;
        }
        u32::from(self.screen)
            | if self.mute.is_some() {
                PrivacyCapabilities::MUTE
            } else {
                0
            }
    }
}
impl Drop for PrivacyGuard {
    fn drop(&mut self) {
        let _ = self.set_privacy_screen(false);
        let _ = self.set_local_mute(false);
    }
}

pub fn run_mute_helper() -> bool {
    backend::audio_helper()
}

#[cfg(any(windows, target_os = "macos", test))]
trait Endpoint {
    fn read(&self) -> Option<bool>;
    fn write(&self, value: bool) -> bool;
}
#[cfg(any(windows, target_os = "macos", test))]
struct Mute<E: Endpoint> {
    device: E,
    original: bool,
    restored: bool,
}
#[cfg(any(windows, target_os = "macos", test))]
impl<E: Endpoint> Mute<E> {
    fn acquire(device: E) -> Option<Self> {
        let original = device.read()?;
        let guard = Self {
            device,
            original,
            restored: false,
        };
        if !original && !guard.device.write(true) {
            return None;
        }
        (guard.device.read() == Some(true)).then_some(guard)
    }
    fn restore(&mut self) -> bool {
        if !self.restored {
            self.restored = self.device.read() == Some(self.original)
                || (self.device.write(self.original) && self.device.read() == Some(self.original));
        }
        self.restored
    }
}
#[cfg(any(windows, target_os = "macos", test))]
impl<E: Endpoint> Drop for Mute<E> {
    fn drop(&mut self) {
        self.restore();
    }
}

#[cfg(any(windows, target_os = "macos"))]
mod backend {
    use super::*;
    use std::{
        ffi::c_void,
        io::{Read, Write},
        process::{ChildStdin, Command, Stdio},
        sync::mpsc,
        time::Duration,
    };

    unsafe extern "C" {
        fn nexdesk_privacy_supported() -> i32;
        fn nexdesk_privacy_show() -> i32;
        fn nexdesk_privacy_hide();
        fn nexdesk_privacy_visible() -> i32;
        fn nexdesk_audio_endpoint() -> *mut c_void;
        fn nexdesk_audio_read(device: *mut c_void) -> i32;
        fn nexdesk_audio_set(device: *mut c_void, mute: i32) -> i32;
        fn nexdesk_audio_current(device: *mut c_void) -> i32;
        fn nexdesk_audio_close(device: *mut c_void);
    }
    pub fn probe() -> PrivacyCapabilities {
        // Endpoint availability is volatile. The helper checks writability
        // and reads the actual mute state before acknowledging activation.
        // SAFETY: Read-only OS version and compositor query, no UI object escapes.
        let screen = unsafe { nexdesk_privacy_supported() == 1 };
        PrivacyCapabilities(u32::from(screen) | PrivacyCapabilities::MUTE)
    }
    pub fn screen(enabled: bool) -> Result<(), PrivacyError> {
        if !enabled {
            // SAFETY: The native owner serializes teardown on the notice thread.
            unsafe { nexdesk_privacy_hide() };
            return if visible() {
                Err(PrivacyError::Unavailable)
            } else {
                Ok(())
            };
        }
        // SAFETY: Native code dispatches to the UI thread, with no Rust pointers.
        match unsafe { nexdesk_privacy_show() } {
            1 => Ok(()),
            2 => Err(PrivacyError::Busy),
            _ => Err(PrivacyError::Unavailable),
        }
    }
    pub fn visible() -> bool {
        // SAFETY: Atomic read only, valid before creation and after shutdown.
        unsafe { nexdesk_privacy_visible() == 1 }
    }

    // Native objects (including the COM apartment) never leave this thread.
    struct Device(*mut c_void);
    impl Endpoint for Device {
        fn read(&self) -> Option<bool> {
            // SAFETY: Device owns a live endpoint and never crosses threads.
            match unsafe { nexdesk_audio_read(self.0) } {
                0 => Some(false),
                1 => Some(true),
                _ => None,
            }
        }
        fn write(&self, value: bool) -> bool {
            // SAFETY: Same live endpoint, boolean argument is 0 or 1.
            if unsafe { nexdesk_audio_set(self.0, value.into()) } != 1 {
                return false;
            }
            // CoreAudio setters can complete asynchronously.
            for _ in 0..10 {
                if self.read() == Some(value) {
                    return true;
                }
                std::thread::sleep(Duration::from_millis(10));
            }
            self.read() == Some(value)
        }
    }
    impl Drop for Device {
        fn drop(&mut self) {
            // SAFETY: Unique owner, matching close on the opening thread.
            unsafe { nexdesk_audio_close(self.0) }
        }
    }
    fn signal(value: u8) -> std::io::Result<()> {
        let mut out = std::io::stdout().lock();
        out.write_all(&[value])?;
        out.flush()
    }
    pub fn audio_helper() -> bool {
        let mut request = [0; 4];
        if std::io::stdin().read_exact(&mut request).is_err() || &request != b"mute" {
            return false;
        }
        // SAFETY: Non-null ownership transfers immediately to Device below.
        let handle = unsafe { nexdesk_audio_endpoint() };
        if handle.is_null() {
            return false;
        }
        let Some(mut lease) = Mute::acquire(Device(handle)) else {
            return false;
        };
        let (tx, rx) = mpsc::channel();
        if std::thread::Builder::new()
            .spawn(move || {
                let _ = std::io::stdin().read(&mut [0u8]);
                let _ = tx.send(());
            })
            .is_err()
            || signal(1).is_err()
        {
            return false;
        }
        while let Err(mpsc::RecvTimeoutError::Timeout) = rx.recv_timeout(Duration::from_millis(250))
        {
            // SAFETY: The lease still owns handle on this helper thread.
            if unsafe { nexdesk_audio_current(handle) } != 1 || lease.device.read() != Some(true) {
                break;
            }
        }
        // Drivers can report a transient failure during a device change.
        for _ in 0..5 {
            if lease.restore() {
                break;
            }
            std::thread::sleep(Duration::from_millis(100));
        }
        let restored = lease.restore();
        let _ = signal(if restored { 2 } else { 0 });
        restored
    }

    pub struct AudioLease {
        input: ChildStdin,
        status: mpsc::Receiver<u8>,
    }
    impl AudioLease {
        pub fn start() -> Result<Self, PrivacyError> {
            let mut command =
                Command::new(std::env::current_exe().map_err(|_| PrivacyError::Unavailable)?);
            #[cfg(windows)]
            {
                use std::os::windows::process::CommandExt;
                command.creation_flags(0x08000000); // CREATE_NO_WINDOW
            }
            let mut child = command
                .arg("privacy-audio")
                .stdin(Stdio::piped())
                .stdout(Stdio::piped())
                .stderr(Stdio::null())
                .spawn()
                .map_err(|_| PrivacyError::Unavailable)?;
            let mut input = child.stdin.take().ok_or(PrivacyError::Unavailable)?;
            let mut out = child.stdout.take().ok_or(PrivacyError::Unavailable)?;
            let (tx, status) = mpsc::channel();
            std::thread::Builder::new()
                .spawn(move || {
                    let mut b = [0u8];
                    while out.read_exact(&mut b).is_ok() && tx.send(b[0]).is_ok() {}
                    let _ = child.wait();
                })
                .map_err(|_| PrivacyError::Unavailable)?;
            input
                .write_all(b"mute")
                .map_err(|_| PrivacyError::Unavailable)?;
            if status.recv_timeout(Duration::from_secs(3)) != Ok(1) {
                return Err(PrivacyError::Unavailable);
            }
            Ok(Self { input, status })
        }
        pub fn alive(&self) -> bool {
            matches!(self.status.try_recv(), Err(mpsc::TryRecvError::Empty))
        }
        pub fn restore(self) -> Result<(), PrivacyError> {
            drop(self.input);
            if self.status.recv_timeout(Duration::from_secs(2)) == Ok(2) {
                Ok(())
            } else {
                Err(PrivacyError::Unavailable)
            }
        }
    }
}
#[cfg(not(any(windows, target_os = "macos")))]
mod backend {
    use super::*;
    pub fn probe() -> PrivacyCapabilities {
        PrivacyCapabilities::empty()
    }
    pub fn screen(_: bool) -> Result<(), PrivacyError> {
        Err(PrivacyError::Unsupported)
    }
    pub fn visible() -> bool {
        false
    }
    pub fn audio_helper() -> bool {
        false
    }
    pub struct AudioLease;
    impl AudioLease {
        pub fn start() -> Result<Self, PrivacyError> {
            Err(PrivacyError::Unsupported)
        }
        pub fn alive(&self) -> bool {
            false
        }
        pub fn restore(self) -> Result<(), PrivacyError> {
            Ok(())
        }
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    use std::cell::Cell;
    struct Mock<'a>(&'a Cell<bool>, bool);
    impl Endpoint for Mock<'_> {
        fn read(&self) -> Option<bool> {
            Some(self.0.get())
        }
        fn write(&self, value: bool) -> bool {
            self.0.set(value);
            !self.1
        }
    }
    #[test]
    fn drop_preserves_both_initial_states_including_failed_activation() {
        for original in [true, false] {
            let state = Cell::new(original);
            let guard = Mute::acquire(Mock(&state, false)).unwrap();
            assert!(state.get());
            drop(guard);
            assert_eq!(state.get(), original);
        }
        let state = Cell::new(false);
        assert!(Mute::acquire(Mock(&state, true)).is_none());
        assert!(!state.get());
    }
    #[test]
    fn local_exit_clears_state_and_notifies_exactly_once() {
        use std::sync::{
            Arc,
            atomic::{AtomicU32, Ordering},
        };
        let events = Arc::new(AtomicU32::new(0));
        let count = events.clone();
        let mut guard = PrivacyGuard::default();
        guard.set_escape_callback(move || {
            count.fetch_add(1, Ordering::Relaxed);
        });
        guard.screen = true;
        guard.note_local_exit();
        guard.note_local_exit();
        assert_eq!(guard.active(), 0);
        drop(guard);
        assert_eq!(events.load(Ordering::Relaxed), 1);
    }

    #[test]
    fn unsafe_capture_and_input_never_advertised() {
        assert_eq!(PrivacyCapabilities::probe().for_capture(None).bits() & 3, 0);
        assert_eq!(
            PrivacyGuard::default().set_block_input(true),
            Err(PrivacyError::Unsupported)
        );
        #[cfg(target_os = "linux")]
        assert_eq!(PrivacyCapabilities::probe(), PrivacyCapabilities::empty());
    }
}
