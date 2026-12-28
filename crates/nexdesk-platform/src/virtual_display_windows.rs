use super::*;
use std::{
    mem::size_of,
    ptr::{null, null_mut},
    sync::{Arc, Mutex, Weak},
};
use windows_sys::Win32::Graphics::Gdi::{
    CDS_TEST, ChangeDisplaySettingsExW, DEVMODEW, DISP_CHANGE_SUCCESSFUL, DISPLAY_DEVICE_ACTIVE,
    DISPLAY_DEVICE_MIRRORING_DRIVER, DISPLAY_DEVICE_PRIMARY_DEVICE, DISPLAY_DEVICEW,
    DM_DISPLAYFREQUENCY, DM_PELSHEIGHT, DM_PELSWIDTH, DM_POSITION, ENUM_CURRENT_SETTINGS,
    EnumDisplayDevicesW, EnumDisplaySettingsExW,
};

unsafe extern "C" {
    fn nexdesk_signed_display(gdi: *const u16, description: *const u16) -> bool;
}

// Serialize topology changes and reserve the output until the lease is gone.
// External disconnection must not let a second session reuse an output while
// the first session can still detach it.
#[derive(Default)]
struct Topology {
    leased: Vec<Weak<[u16; 32]>>,
}

impl Topology {
    fn available(&mut self, name: &[u16; 32]) -> bool {
        self.leased.retain(|entry| entry.strong_count() > 0);
        !self
            .leased
            .iter()
            .filter_map(Weak::upgrade)
            .any(|n| *n == *name)
    }
    fn reserve(&mut self, name: [u16; 32]) -> Arc<[u16; 32]> {
        let lease = Arc::new(name);
        self.leased.push(Arc::downgrade(&lease));
        lease
    }
}
static TOPOLOGY: Mutex<Topology> = Mutex::new(Topology { leased: Vec::new() });

fn adapters() -> impl Iterator<Item = (u32, DISPLAY_DEVICEW)> {
    (0..128).map_while(|index| {
        let mut device = DISPLAY_DEVICEW {
            cb: size_of::<DISPLAY_DEVICEW>() as u32,
            ..Default::default()
        };
        // SAFETY: Valid output storage initialized with the SDK-required size.
        (unsafe { EnumDisplayDevicesW(null(), index, &mut device, 0) } != 0)
            .then_some((index, device))
    })
}

fn driver(description: &str) -> Option<&'static str> {
    let name = description.trim().to_ascii_lowercase();
    if name.starts_with("parsec virtual display") {
        Some("Parsec VDD")
    } else if name.starts_with("virtual display driver")
        || name.contains("mttvdd")
        || name == "mtt virtual display adapter"
    {
        Some("VDD")
    } else {
        None
    }
}

fn mode(device: &DISPLAY_DEVICEW, index: u32) -> Option<DEVMODEW> {
    let mut mode = DEVMODEW {
        dmSize: size_of::<DEVMODEW>() as u16,
        ..Default::default()
    };
    // SAFETY: NUL-terminated adapter name from GDI and sized output structure.
    (unsafe { EnumDisplaySettingsExW(device.DeviceName.as_ptr(), index, &mut mode, 0) } != 0)
        .then_some(mode)
}

fn distance(spec: VirtualDisplaySpec, width: u32, height: u32, rate: u32) -> Option<(u64, u32)> {
    let candidate = VirtualDisplaySpec {
        width,
        height,
        fps: rate,
        ..spec
    };
    candidate.valid().then(|| {
        (
            u64::from(spec.width.abs_diff(width)).pow(2)
                + u64::from(spec.height.abs_diff(height)).pow(2),
            rate.abs_diff(spec.fps),
        )
    })
}

// Some drivers round the enumerated mode and the active timing differently.
// Values 0 and 1 denote the default timing, not measured refresh rates.
fn refresh_matches(current: u32, requested: u32) -> bool {
    current > 1 && requested > 1 && current.abs_diff(requested) <= 1
}

fn change(device: &DISPLAY_DEVICEW, mode: &DEVMODEW, flags: u32) -> bool {
    // SAFETY: Both pointers are valid throughout this synchronous GDI call.
    unsafe {
        ChangeDisplaySettingsExW(device.DeviceName.as_ptr(), mode, null_mut(), flags, null())
            == DISP_CHANGE_SUCCESSFUL
    }
}

fn detached(device: &DISPLAY_DEVICEW) -> bool {
    device.StateFlags
        & (DISPLAY_DEVICE_ACTIVE | DISPLAY_DEVICE_PRIMARY_DEVICE | DISPLAY_DEVICE_MIRRORING_DRIVER)
        == 0
}

fn same(a: &DISPLAY_DEVICEW, b: &DISPLAY_DEVICEW) -> bool {
    a.DeviceName == b.DeviceName && a.DeviceString == b.DeviceString
}

fn candidate(
    topology: &mut Topology,
    spec: VirtualDisplaySpec,
) -> Result<(&'static str, DISPLAY_DEVICEW, DEVMODEW), VirtualDisplayStatus> {
    let right = adapters()
        .filter(|(_, d)| d.StateFlags & DISPLAY_DEVICE_ACTIVE != 0)
        .filter_map(|(_, d)| mode(&d, ENUM_CURRENT_SETTINGS))
        // SAFETY: EnumDisplaySettingsExW returned the display variant of DEVMODEW.
        .map(|m| {
            let position = unsafe { m.Anonymous1.Anonymous2.dmPosition };
            (position.x.saturating_add(m.dmPelsWidth as i32), position.y)
        })
        .max();
    let mut failure = VirtualDisplayStatus::MissingDriver;
    for (index, device) in adapters() {
        let description = String::from_utf16_lossy(
            device
                .DeviceString
                .split(|v| *v == 0)
                .next()
                .unwrap_or_default(),
        );
        let Some(label) = driver(&description) else {
            // Other applications also install private virtual adapters. Report
            // their presence without ever using them as candidate outputs.
            if description.to_ascii_lowercase().contains("virtual display") {
                failure = VirtualDisplayStatus::Unsupported;
            }
            continue;
        };
        failure = VirtualDisplayStatus::Unsupported;
        let Some((x, y)) = right else { continue };
        if index >= 32
            || !detached(&device)
            || !topology.available(&device.DeviceName)
            || !device.DeviceName.contains(&0)
            || !device.DeviceString.contains(&0)
        {
            continue;
        }
        // SAFETY: Both NUL-terminated fields live through the synchronous SetupAPI check.
        if !unsafe {
            nexdesk_signed_display(device.DeviceName.as_ptr(), device.DeviceString.as_ptr())
        } {
            continue;
        }
        let mut modes: Vec<_> = (0..1024)
            .map_while(|i| mode(&device, i))
            .filter(|m| m.dmBitsPerPel == 32)
            .filter_map(|m| {
                Some((
                    distance(spec, m.dmPelsWidth, m.dmPelsHeight, m.dmDisplayFrequency)?,
                    m,
                ))
            })
            .collect();
        modes.sort_by_key(|(key, _)| *key);
        for (_, mut m) in modes {
            m.dmFields = DM_POSITION | DM_PELSWIDTH | DM_PELSHEIGHT | DM_DISPLAYFREQUENCY;
            m.Anonymous1.Anonymous2.dmPosition.x = x;
            m.Anonymous1.Anonymous2.dmPosition.y = y;
            if change(&device, &m, CDS_TEST) {
                return Ok((label, device, m));
            }
        }
    }
    Err(failure)
}

pub(super) fn probe() -> VirtualDisplayStatus {
    let mut topology = TOPOLOGY.lock().unwrap_or_else(|e| e.into_inner());
    match candidate(
        &mut topology,
        VirtualDisplaySpec {
            width: 1920,
            height: 1080,
            fps: 60,
            scale_percent: 100,
        },
    ) {
        Ok((driver, _, _)) => VirtualDisplayStatus::Available { driver },
        Err(reason) => reason,
    }
}

fn detach(device: &DISPLAY_DEVICEW, expected: Option<&str>) -> bool {
    let off = DEVMODEW {
        dmSize: size_of::<DEVMODEW>() as u16,
        dmFields: DM_POSITION | DM_PELSWIDTH | DM_PELSHEIGHT,
        ..Default::default()
    };
    for attempt in 0..=3 {
        let Some((index, current)) =
            adapters().find(|(_, d)| same(d, device) && d.StateFlags & DISPLAY_DEVICE_ACTIVE != 0)
        else {
            return true;
        };
        // A GDI name may be recycled after hotplug. Never turn off a different
        // monitor, or a screen the local user has made primary.
        if let Some(key) = expected {
            let Some(monitor) = crate::Monitor::locate(index.into(), 0) else {
                return false;
            };
            if monitor.key() != key {
                return true;
            }
        }
        if attempt == 3 || current.StateFlags & DISPLAY_DEVICE_PRIMARY_DEVICE != 0 {
            return false;
        }
        change(&current, &off, 0);
        std::thread::sleep(std::time::Duration::from_millis(75));
    }
    false
}

pub(super) fn create(spec: VirtualDisplaySpec) -> Result<VirtualDisplayHandle, InputError> {
    let mut topology = TOPOLOGY.lock().map_err(|_| InputError::Unavailable)?;
    let (_, device, requested) =
        candidate(&mut topology, spec).map_err(|_| InputError::Unsupported)?;
    if !adapters().any(|(_, d)| same(&d, &device) && detached(&d))
        || !change(&device, &requested, 0)
    {
        return Err(InputError::Rejected);
    }
    for _ in 0..20 {
        if let Some((index, _)) =
            adapters().find(|(_, d)| same(d, &device) && d.StateFlags & DISPLAY_DEVICE_ACTIVE != 0)
            && let Some(current) = mode(&device, ENUM_CURRENT_SETTINGS)
            && current.dmPelsWidth == requested.dmPelsWidth
            && current.dmPelsHeight == requested.dmPelsHeight
            && refresh_matches(current.dmDisplayFrequency, requested.dmDisplayFrequency)
            && let Some(monitor) = crate::Monitor::locate(index.into(), 0)
        {
            let reservation = topology.reserve(device.DeviceName);
            let key = monitor.key().to_owned();
            return Ok(VirtualDisplayHandle {
                id: index.into(),
                monitor_key: key.clone(),
                release: Some(Box::new(move || {
                    let _lock = TOPOLOGY.lock().unwrap_or_else(|e| e.into_inner());
                    let _reservation = &reservation;
                    detach(&device, Some(&key))
                })),
            });
        }
        std::thread::sleep(std::time::Duration::from_millis(50));
    }
    if !detach(&device, None) {
        eprintln!("virtual display driver did not confirm rollback");
    }
    Err(InputError::Unavailable)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn refresh_confirmation_tolerates_rounding_but_rejects_other_modes() {
        for pair in [(59, 60), (60, 59), (60, 60), (119, 120)] {
            assert!(refresh_matches(pair.0, pair.1));
        }
        for pair in [
            (58, 60),
            (62, 60),
            (60, 120),
            (0, 1),
            (1, 2),
            (u32::MAX, 60),
        ] {
            assert!(!refresh_matches(pair.0, pair.1));
        }
    }

    #[test]
    fn reappearing_outputs_are_reserved_until_the_old_lease_expires() {
        let mut topology = Topology::default();
        let name = [1; 32];
        let lease = topology.reserve(name);
        assert!(!topology.available(&name));
        assert!(topology.available(&[2; 32]));
        drop(lease);
        assert!(topology.available(&name));
        assert!(topology.leased.is_empty());
    }

    #[test]
    fn only_idle_known_adapters_and_bounded_nearest_modes() {
        assert_eq!(driver("Parsec Virtual Display Adapter"), Some("Parsec VDD"));
        assert_eq!(driver("Virtual Display Driver by MTT"), Some("VDD"));
        assert_eq!(driver("Microsoft Basic Display Adapter"), None);
        assert_eq!(driver("MuMu Virtual Display Adapter"), None);
        assert_eq!(driver("Todesk Virtual Display Adapter"), None);
        let mut d = DISPLAY_DEVICEW::default();
        assert!(detached(&d));
        d.StateFlags = DISPLAY_DEVICE_ACTIVE;
        assert!(!detached(&d));
        let s = VirtualDisplaySpec {
            width: 1920,
            height: 1080,
            fps: 60,
            scale_percent: 150,
        };
        assert!(distance(s, 8192, 8192, 60).is_none());
        assert!(distance(s, 1920, 1080, 59) < distance(s, 1920, 1080, 120));
        assert!(distance(s, 1920, 1080, 59) < distance(s, 1280, 720, 60));
    }
}
