//! Session-local display resources. Never take ownership of an existing desktop.
use crate::{DisplayMode, InputError};

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct VirtualDisplaySpec {
    pub width: u32,
    pub height: u32,
    pub fps: u32,
    pub scale_percent: u32,
}

impl VirtualDisplaySpec {
    pub fn valid(self) -> bool {
        self.width >= 640
            && self.height >= 640
            && self.width.is_multiple_of(2)
            && self.height.is_multiple_of(2)
            && (30..=120).contains(&self.fps)
            && (100..=300).contains(&self.scale_percent)
            && DisplayMode {
                width: self.width,
                height: self.height,
                refresh_millihz: self.fps * 1000,
            }
            .valid()
    }
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum VirtualDisplayStatus {
    Available { driver: &'static str },
    MissingDriver,
    Unsupported,
}

#[cfg(windows)]
#[path = "virtual_display_windows.rs"]
mod backend;

pub fn probe_virtual_display() -> VirtualDisplayStatus {
    #[cfg(any(windows, target_os = "macos"))]
    {
        backend::probe()
    }
    #[cfg(not(any(windows, target_os = "macos")))]
    {
        VirtualDisplayStatus::Unsupported
    }
}

pub struct VirtualDisplayHandle {
    id: u64,
    #[cfg(windows)]
    monitor_key: String,
    release: Option<Box<dyn FnMut() -> bool + Send>>,
}

impl VirtualDisplayHandle {
    pub fn create(spec: VirtualDisplaySpec) -> Result<Self, InputError> {
        if !spec.valid() {
            return Err(InputError::Rejected);
        }
        #[cfg(any(windows, target_os = "macos"))]
        {
            backend::create(spec)
        }
        #[cfg(not(any(windows, target_os = "macos")))]
        {
            Err(InputError::Unsupported)
        }
    }

    /// CGDirectDisplayID on macOS, GDI capture source index on Windows.
    pub fn display_id(&self) -> u64 {
        self.id
    }

    /// Leave ownership with the caller if the driver rejects a detach.
    pub fn try_close(&mut self) -> bool {
        if let Some(release) = &mut self.release
            && !release()
        {
            return false;
        }
        self.release = None;
        true
    }

    pub fn matches_source(&self, source: u64, platform: i64, key: &str) -> bool {
        #[cfg(windows)]
        if key != self.monitor_key {
            return false;
        }
        #[cfg(not(windows))]
        let _ = key;
        let id = if cfg!(target_os = "macos") && platform > 0 {
            platform as u64
        } else {
            source
        };
        id == self.display_id()
    }
}

impl Drop for VirtualDisplayHandle {
    fn drop(&mut self) {
        if !self.try_close() {
            eprintln!("virtual display driver did not confirm detach");
        }
    }
}

#[cfg(target_os = "macos")]
mod backend {
    use super::*;
    use std::ffi::c_void;

    unsafe extern "C" {
        fn nexdesk_virtual_available() -> bool;
        fn nexdesk_virtual_create(
            width: u32,
            height: u32,
            fps: u32,
            hidpi: bool,
            id: *mut u32,
        ) -> *mut c_void;
        fn nexdesk_virtual_release(handle: *mut c_void);
    }

    pub(super) fn probe() -> VirtualDisplayStatus {
        // SAFETY: Runtime availability check with no pointer arguments.
        if unsafe { nexdesk_virtual_available() } {
            VirtualDisplayStatus::Available {
                driver: "CGVirtualDisplay",
            }
        } else {
            VirtualDisplayStatus::Unsupported
        }
    }

    pub(super) fn create(spec: VirtualDisplaySpec) -> Result<VirtualDisplayHandle, InputError> {
        let mut id = 0;
        // SAFETY: The out parameter is writable. The retained object is opaque,
        // transferable between blocking workers and released exactly once.
        let token = unsafe {
            nexdesk_virtual_create(
                spec.width,
                spec.height,
                spec.fps,
                spec.scale_percent >= 150,
                &mut id,
            )
        };
        if token.is_null() {
            return Err(InputError::Unavailable);
        }
        let address = token.expose_provenance();
        Ok(VirtualDisplayHandle {
            id: id.into(),
            release: Some(Box::new(move || {
                // SAFETY: This closure owns the sole retained reference.
                unsafe { nexdesk_virtual_release(std::ptr::with_exposed_provenance_mut(address)) };
                true
            })),
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn dimensions_rate_and_scale_are_bounded_before_native_calls() {
        let s = VirtualDisplaySpec {
            width: 8192,
            height: 4320,
            fps: 120,
            scale_percent: 300,
        };
        assert!(s.valid());
        assert!(
            VirtualDisplaySpec {
                width: 640,
                height: 640,
                fps: 30,
                scale_percent: 100
            }
            .valid()
        );
        for invalid in [
            VirtualDisplaySpec { width: 639, ..s },
            VirtualDisplaySpec { height: 641, ..s },
            VirtualDisplaySpec { height: 4322, ..s },
            VirtualDisplaySpec {
                width: u32::MAX,
                ..s
            },
            VirtualDisplaySpec { fps: 29, ..s },
            VirtualDisplaySpec { fps: 121, ..s },
            VirtualDisplaySpec {
                scale_percent: 99,
                ..s
            },
            VirtualDisplaySpec {
                scale_percent: 301,
                ..s
            },
        ] {
            assert!(!invalid.valid());
        }
    }

    #[test]
    fn rejected_detach_is_retried_and_success_is_idempotent() {
        let mut attempts = 0;
        let mut handle = VirtualDisplayHandle {
            id: 7,
            #[cfg(windows)]
            monitor_key: "mock".into(),
            release: Some(Box::new(move || {
                attempts += 1;
                attempts == 2
            })),
        };
        assert!(!handle.try_close());
        assert!(handle.try_close());
        assert!(handle.try_close());
    }

    #[test]
    fn handle_owns_one_release_even_on_early_return() {
        use std::sync::{
            Arc,
            atomic::{AtomicUsize, Ordering},
        };
        let count = Arc::new(AtomicUsize::new(0));
        let calls = count.clone();
        let handle = VirtualDisplayHandle {
            id: 12,
            #[cfg(windows)]
            monitor_key: "mock".into(),
            release: Some(Box::new(move || {
                calls.fetch_add(1, Ordering::Relaxed);
                true
            })),
        };
        assert!(handle.matches_source(12, 12, "mock"));
        drop(handle);
        assert_eq!(count.load(Ordering::Relaxed), 1);
    }
}
