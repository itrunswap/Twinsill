use serde::{Deserialize, Serialize};

#[derive(Clone, Debug, Default, Serialize, Deserialize, Eq, PartialEq)]
#[serde(default)]
pub struct RemoteDevices {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub speaker: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub microphone: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub camera: Option<String>,
}

/// Enumerate display names only. No audio stream or camera capture is opened.
pub fn probe_devices() -> RemoteDevices {
    #[cfg(any(target_os = "windows", target_os = "macos"))]
    return platform::probe();
    #[cfg(not(any(target_os = "windows", target_os = "macos")))]
    RemoteDevices::default()
}

#[cfg(any(target_os = "windows", target_os = "macos"))]
fn name(text: &str) -> Option<String> {
    let text = text.trim();
    (!text.is_empty()).then(|| text.chars().take(256).collect())
}

#[cfg(target_os = "windows")]
#[allow(unsafe_code)]
mod platform {
    use wasapi::{DeviceEnumerator, Direction};

    use super::{RemoteDevices, name};

    struct Apartment;

    impl Drop for Apartment {
        fn drop(&mut self) {
            wasapi::deinitialize();
        }
    }

    unsafe extern "C" {
        fn nexdesk_camera_name(out: *mut u16, capacity: usize) -> usize;
    }

    pub(super) fn probe() -> RemoteDevices {
        if wasapi::initialize_mta().is_err() {
            return RemoteDevices::default();
        }
        let _apartment = Apartment;
        let audio = DeviceEnumerator::new().ok();
        let default_name = |direction| {
            let device = audio.as_ref()?.get_default_device(direction).ok()?;
            name(&device.get_friendlyname().ok()?)
        };
        let mut camera = [0u16; 512];
        // SAFETY: The caller owns this COM apartment and supplies a writable
        // UTF-16 buffer that the bridge uses only until it returns.
        let length = unsafe { nexdesk_camera_name(camera.as_mut_ptr(), camera.len()) };
        RemoteDevices {
            speaker: default_name(Direction::Render),
            microphone: default_name(Direction::Capture),
            camera: camera
                .get(..length)
                .and_then(|text| name(&String::from_utf16_lossy(text))),
        }
    }
}

#[cfg(target_os = "macos")]
#[allow(unsafe_code)]
mod platform {
    use std::ffi::{CStr, c_char};

    use super::{RemoteDevices, name};

    unsafe extern "C" {
        fn nexdesk_av_device_name(kind: u32, out: *mut c_char, capacity: usize) -> bool;
        fn nexdesk_lock_with_login_framework() -> bool;
    }

    pub(super) fn probe() -> RemoteDevices {
        fn device(kind: u32) -> Option<String> {
            let mut text = [0u8; 1024];
            // SAFETY: The native reader copies at most capacity bytes into this
            // writable buffer and does not retain it.
            if !unsafe { nexdesk_av_device_name(kind, text.as_mut_ptr().cast(), text.len()) } {
                return None;
            }
            name(CStr::from_bytes_until_nul(&text).ok()?.to_str().ok()?)
        }
        RemoteDevices {
            speaker: device(0),
            microphone: device(1),
            camera: device(2),
        }
    }

    pub(super) fn lock() -> bool {
        // SAFETY: The native shim checks and retains the system library before
        // calling its argument-free lock routine.
        unsafe { nexdesk_lock_with_login_framework() }
    }
}

#[cfg(target_os = "macos")]
pub(super) fn lock_with_login_framework() -> bool {
    platform::lock()
}
