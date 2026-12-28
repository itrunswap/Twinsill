use std::{
    mem::size_of,
    ptr::null,
    sync::{Mutex, mpsc},
};

use windows_sys::Win32::{
    Graphics::Gdi::{
        DEVMODEW, DISPLAY_DEVICE_ACTIVE, DISPLAY_DEVICEW, ENUM_CURRENT_SETTINGS,
        EnumDisplayDevicesW, EnumDisplaySettingsExW,
    },
    System::{
        Diagnostics::Debug::{GetErrorMode, SEM_NOGPFAULTERRORBOX, SetErrorMode},
        Power::{ES_CONTINUOUS, ES_DISPLAY_REQUIRED, ES_SYSTEM_REQUIRED, SetThreadExecutionState},
        Shutdown::LockWorkStation,
        StationsAndDesktops::{
            CloseDesktop, DESKTOP_READOBJECTS, DESKTOP_WRITEOBJECTS, GetThreadDesktop,
            GetUserObjectInformationW, HDESK, OpenInputDesktop, SetThreadDesktop, UOI_NAME,
        },
        SystemInformation::GetSystemDirectoryW,
        Threading::GetCurrentThreadId,
    },
    UI::{
        HiDpi::{DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2, SetProcessDpiAwarenessContext},
        Input::KeyboardAndMouse::{
            INPUT, INPUT_0, INPUT_KEYBOARD, INPUT_MOUSE, KEYBDINPUT, KEYEVENTF_EXTENDEDKEY,
            KEYEVENTF_KEYUP, KEYEVENTF_SCANCODE, KEYEVENTF_UNICODE, MOUSEEVENTF_ABSOLUTE,
            MOUSEEVENTF_HWHEEL, MOUSEEVENTF_LEFTDOWN, MOUSEEVENTF_LEFTUP, MOUSEEVENTF_MIDDLEDOWN,
            MOUSEEVENTF_MIDDLEUP, MOUSEEVENTF_MOVE, MOUSEEVENTF_RIGHTDOWN, MOUSEEVENTF_RIGHTUP,
            MOUSEEVENTF_VIRTUALDESK, MOUSEEVENTF_WHEEL, MOUSEEVENTF_XDOWN, MOUSEEVENTF_XUP,
            MOUSEINPUT, SendInput,
        },
        WindowsAndMessaging::{
            GetSystemMetrics, SM_CXVIRTUALSCREEN, SM_CYVIRTUALSCREEN, SM_XVIRTUALSCREEN,
            SM_YVIRTUALSCREEN,
        },
    },
};

use crate::{Injector, Input, InputError, Region};

/// Match the desktop runner even when Downloads points to an offline drive.
/// The caller checks the chosen path separately, without falling back to a
/// different location when the shell or drive is unavailable.
pub fn downloads_directory() -> Option<std::path::PathBuf> {
    use std::{ffi::OsString, os::windows::ffi::OsStringExt, path::PathBuf, ptr::null_mut};
    use windows_sys::Win32::{
        Globalization::lstrlenW,
        System::Com::CoTaskMemFree,
        UI::Shell::{FOLDERID_Downloads, KF_FLAG_DONT_VERIFY, SHGetKnownFolderPath},
    };

    let mut raw = null_mut();
    // SAFETY: The GUID and out pointer are valid for the call. The null
    // token selects the current user. On success the shell returns an allocated
    // NUL-terminated UTF-16 buffer which we copy before releasing it.
    unsafe {
        let status = SHGetKnownFolderPath(
            &FOLDERID_Downloads,
            KF_FLAG_DONT_VERIFY as u32,
            null_mut(),
            &mut raw,
        );
        let path = (status >= 0 && !raw.is_null()).then(|| {
            let units = std::slice::from_raw_parts(raw, lstrlenW(raw) as usize);
            PathBuf::from(OsString::from_wide(units))
        });
        // SHGetKnownFolderPath requires this even on failure, and null is safe.
        CoTaskMemFree(raw.cast());
        path.filter(|path| path.is_absolute())
    }
}

pub fn file_volumes() -> Vec<std::path::PathBuf> {
    use windows_sys::Win32::{
        Storage::FileSystem::{GetDriveTypeW, GetLogicalDrives},
        System::WindowsProgramming::{DRIVE_CDROM, DRIVE_FIXED, DRIVE_RAMDISK, DRIVE_REMOVABLE},
    };

    // SAFETY: GetLogicalDrives has no pointer arguments.
    let drives = unsafe { GetLogicalDrives() };
    (b'A'..=b'Z')
        .filter(|letter| drives & (1 << (letter - b'A')) != 0)
        .filter_map(|letter| {
            let root = [u16::from(letter), b':' as u16, b'\\' as u16, 0];
            // SAFETY: root is a nul-terminated UTF-16 drive root.
            let kind = unsafe { GetDriveTypeW(root.as_ptr()) };
            matches!(
                kind,
                DRIVE_FIXED | DRIVE_REMOVABLE | DRIVE_CDROM | DRIVE_RAMDISK
            )
            .then(|| format!("{}:\\", char::from(letter)).into())
        })
        .collect()
}

pub fn initialize() {
    // SAFETY: The process calls this before creating any windows or capturers.
    unsafe {
        SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
    }
}

/// Let the desktop supervisor receive a fatal exit code without a modal Win32 dialog.
pub fn prepare_managed_receiver() {
    // SAFETY: The agent calls this once, before launching any receiver workers.
    // These flags affect only this process and its descendants.
    unsafe {
        SetErrorMode(GetErrorMode() | SEM_NOGPFAULTERRORBOX);
    }
}

pub fn request_permissions() -> bool {
    true
}

pub fn lock_screen() -> bool {
    // SAFETY: This Win32 API takes no inputs and requests a lock of the
    // caller's interactive desktop.
    unsafe { LockWorkStation() != 0 }
}

pub fn restart_computer() -> bool {
    request_shutdown("/r")
}

pub fn shutdown_computer() -> bool {
    request_shutdown("/s")
}

fn request_shutdown(action: &str) -> bool {
    use std::{
        ffi::OsString,
        os::windows::{ffi::OsStringExt, process::CommandExt},
        path::PathBuf,
        process::{Command, Stdio},
    };

    const CREATE_NO_WINDOW: u32 = 0x0800_0000;
    let mut path = [0; 260];
    // SAFETY: The buffer is writable for the supplied number of UTF-16 units.
    let length = unsafe { GetSystemDirectoryW(path.as_mut_ptr(), path.len() as u32) } as usize;
    if length == 0 || length >= path.len() {
        return false;
    }
    let system = PathBuf::from(OsString::from_wide(&path[..length]));
    Command::new(system.join("shutdown.exe"))
        .args([action, "/t", "0"])
        .creation_flags(CREATE_NO_WINDOW)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status()
        .is_ok_and(|status| status.success())
}

type SleepCommand = (u32, bool, mpsc::SyncSender<bool>);

fn sleep_worker(
    mut apply: impl FnMut(u32) -> bool + Send + 'static,
) -> std::io::Result<mpsc::Sender<SleepCommand>> {
    let (send, receive) = mpsc::channel::<SleepCommand>();
    std::thread::Builder::new()
        .name("twinsill-power".into())
        .spawn(move || {
            // The execution state belongs to this thread. Keep each active
            // flag when changing the other one or when Windows rejects a call.
            let mut flags = ES_CONTINUOUS;
            for (flag, enabled, done) in receive {
                let requested = if enabled { flags | flag } else { flags & !flag };
                let applied = apply(requested);
                if applied {
                    flags = requested;
                }
                let _ = done.send(applied);
            }
        })?;
    Ok(send)
}

pub fn set_prevent_sleep(enabled: bool) -> bool {
    set_execution_flag(ES_SYSTEM_REQUIRED, enabled)
}

pub fn set_keep_display_awake(enabled: bool) -> bool {
    set_execution_flag(ES_DISPLAY_REQUIRED, enabled)
}

fn set_execution_flag(flag: u32, enabled: bool) -> bool {
    static WORKER: Mutex<Option<mpsc::Sender<SleepCommand>>> = Mutex::new(None);
    let Ok(mut worker) = WORKER.lock() else {
        return false;
    };
    if worker.is_none() {
        if !enabled {
            return true;
        }
        *worker = sleep_worker(|flags| {
            // SAFETY: The flags are supported and modify only the worker thread.
            unsafe { SetThreadExecutionState(flags) != 0 }
        })
        .ok();
    }
    let Some(send) = worker.as_ref() else {
        return false;
    };
    let (done, result) = mpsc::sync_channel(1);
    if send.send((flag, enabled, done)).is_ok()
        && let Ok(applied) = result.recv()
    {
        return applied;
    }
    *worker = None;
    false
}

#[cfg(test)]
#[test]
fn system_and_display_assertions_are_independent_on_one_worker() {
    let (send, calls) = mpsc::channel();
    let worker = sleep_worker(move |flags| {
        send.send((std::thread::current().id(), flags)).unwrap();
        true
    })
    .unwrap();
    for (flag, enabled) in [
        (ES_SYSTEM_REQUIRED, true),
        (ES_DISPLAY_REQUIRED, true),
        (ES_SYSTEM_REQUIRED, false),
        (ES_DISPLAY_REQUIRED, false),
        (ES_DISPLAY_REQUIRED, true),
        (ES_SYSTEM_REQUIRED, true),
        (ES_DISPLAY_REQUIRED, false),
        (ES_SYSTEM_REQUIRED, false),
    ] {
        let worker = worker.clone();
        std::thread::spawn(move || {
            let (ack, result) = mpsc::sync_channel(1);
            worker.send((flag, enabled, ack)).unwrap();
            assert!(result.recv().unwrap());
        })
        .join()
        .unwrap();
    }
    let (thread, flags) = calls.recv().unwrap();
    let both = ES_SYSTEM_REQUIRED | ES_DISPLAY_REQUIRED;
    assert_eq!(flags, ES_CONTINUOUS | ES_SYSTEM_REQUIRED);
    for flags in [
        both,
        ES_DISPLAY_REQUIRED,
        0,
        ES_DISPLAY_REQUIRED,
        both,
        ES_SYSTEM_REQUIRED,
        0,
    ] {
        assert_eq!(calls.recv().unwrap(), (thread, ES_CONTINUOUS | flags));
    }
}

pub fn screen_region(id: u64, _platform_id: i64, _captured: Region) -> Option<Region> {
    let id = u32::try_from(id).ok()?;
    let mut device = DISPLAY_DEVICEW {
        cb: size_of::<DISPLAY_DEVICEW>() as u32,
        ..DISPLAY_DEVICEW::default()
    };
    let mut mode = DEVMODEW {
        dmSize: size_of::<DEVMODEW>() as u16,
        ..DEVMODEW::default()
    };
    // SAFETY: Both initialized structs have SDK sizes. DeviceName is NUL-terminated by Windows.
    let position = unsafe {
        if EnumDisplayDevicesW(null(), id, &mut device, 0) == 0
            || device.StateFlags & DISPLAY_DEVICE_ACTIVE == 0
            || EnumDisplaySettingsExW(
                device.DeviceName.as_ptr(),
                ENUM_CURRENT_SETTINGS,
                &mut mode,
                0,
            ) == 0
        {
            return None;
        }
        mode.Anonymous1.Anonymous2.dmPosition
    };
    (mode.dmPelsWidth > 0 && mode.dmPelsHeight > 0).then_some(Region {
        left: position.x,
        top: position.y,
        width: mode.dmPelsWidth,
        height: mode.dmPelsHeight,
    })
}

struct InputDesktop(HDESK);

impl Drop for InputDesktop {
    fn drop(&mut self) {
        // SAFETY: This wrapper uniquely owns a successful OpenInputDesktop result.
        unsafe { CloseDesktop(self.0) };
    }
}

fn thread_desktop() -> HDESK {
    // SAFETY: Query only the calling thread. The returned handle is borrowed.
    unsafe { GetThreadDesktop(GetCurrentThreadId()) }
}

fn desktop_name(desktop: HDESK, buffer: &mut [u16; 256]) -> Option<&[u16]> {
    if desktop.is_null() {
        return None;
    }
    let mut bytes = 0;
    // SAFETY: The caller keeps the desktop open. The length is the exact byte
    // capacity of the aligned UTF-16 array, and bytes is writable.
    let ok = unsafe {
        GetUserObjectInformationW(
            desktop,
            UOI_NAME,
            buffer.as_mut_ptr().cast(),
            size_of_val(buffer) as u32,
            &mut bytes,
        )
    };
    if ok == 0 || bytes % 2 != 0 {
        return None;
    }
    let name = buffer.get(..bytes as usize / 2)?.strip_suffix(&[0])?;
    (!name.is_empty() && !name.contains(&0)).then_some(name)
}

#[derive(Debug, PartialEq, Eq)]
enum DesktopAction {
    Current,
    RestoreDefault,
    Unavailable,
}

fn desktop_action(current: &[u16], input: &[u16]) -> DesktopAction {
    let default = "Default".encode_utf16();
    if current.is_empty() || input.is_empty() {
        DesktopAction::Unavailable
    } else if current == input {
        DesktopAction::Current
    } else if input.iter().copied().eq(default) {
        // Never follow an input switch into a secure or unrelated desktop.
        DesktopAction::RestoreDefault
    } else {
        DesktopAction::Unavailable
    }
}

// Windows cannot close a handle still assigned to a thread. Keep a successful
// binding for this worker only. Temporary probes are closed immediately.
struct WorkerDesktop {
    input: InputDesktop,
    previous: HDESK,
}

impl Drop for WorkerDesktop {
    fn drop(&mut self) {
        if thread_desktop() == self.input.0 {
            // SAFETY: This thread-local guard restores the same thread's borrowed
            // prior association before its owned input handle is dropped.
            unsafe { SetThreadDesktop(self.previous) };
        }
    }
}

/// Best-effort recovery on input and capture workers after a local unlock.
/// No privilege changes, visible desktop switch, or interaction with Flutter.
pub fn sync_input_desktop() -> bool {
    thread_local! {
        static BINDING: std::cell::RefCell<Option<WorkerDesktop>> = const { std::cell::RefCell::new(None) };
    }
    let current = thread_desktop();
    if current.is_null() {
        return false;
    }
    // SAFETY: Open a non-inheritable handle in the caller's window station.
    // Switching the visible desktop is unnecessary and not requested.
    let raw = unsafe { OpenInputDesktop(0, 0, DESKTOP_READOBJECTS | DESKTOP_WRITEOBJECTS) };
    if raw.is_null() {
        return false;
    }
    let input = InputDesktop(raw);
    let mut first = [0; 256];
    let mut second = [0; 256];
    let (Some(current_name), Some(input_name)) = (
        desktop_name(current, &mut first),
        desktop_name(input.0, &mut second),
    ) else {
        return false;
    };
    match desktop_action(current_name, input_name) {
        DesktopAction::Current => true,
        DesktopAction::Unavailable => false,
        DesktopAction::RestoreDefault => BINDING
            .try_with(|binding| {
                let Ok(mut slot) = binding.try_borrow_mut() else {
                    return false;
                };
                // SAFETY: The live handle identifies the ordinary input desktop
                // of this process's window station. A busy worker may reject it.
                if unsafe { SetThreadDesktop(input.0) } == 0 {
                    return false;
                }
                // Replacing a binding closes its owned handle. Only the first
                // borrowed desktop remains valid for the worker's final restore.
                let previous = slot.as_ref().map_or(current, |old| old.previous);
                *slot = Some(WorkerDesktop { input, previous });
                true
            })
            .unwrap_or(false),
    }
}

pub struct NativeInput;

impl NativeInput {
    pub fn open() -> Result<Self, InputError> {
        Ok(Self)
    }
}

impl Injector for NativeInput {
    fn insert_text(&mut self, text: &str) -> Result<(), InputError> {
        let events: Vec<_> = text
            .encode_utf16()
            .flat_map(|unit| {
                [KEYEVENTF_UNICODE, KEYEVENTF_UNICODE | KEYEVENTF_KEYUP].map(|flags| INPUT {
                    r#type: INPUT_KEYBOARD,
                    Anonymous: INPUT_0 {
                        ki: KEYBDINPUT {
                            wScan: unit,
                            dwFlags: flags,
                            ..Default::default()
                        },
                    },
                })
            })
            .collect();
        if events.is_empty() {
            return Ok(());
        }
        let _ = sync_input_desktop();
        // SAFETY: All elements are initialized Win32 keyboard INPUT values.
        let accepted = unsafe {
            SendInput(
                events.len() as u32,
                events.as_ptr(),
                size_of::<INPUT>() as i32,
            )
        };
        if accepted as usize != events.len() {
            return Err(InputError::Rejected);
        }
        Ok(())
    }

    fn send(&mut self, input: Input) -> Result<(), InputError> {
        let _ = sync_input_desktop();
        match input {
            Input::Move { x, y } => {
                // SAFETY: Read-only Win32 metrics, with checked nonzero extents.
                let (left, top, width, height) = unsafe {
                    (
                        GetSystemMetrics(SM_XVIRTUALSCREEN),
                        GetSystemMetrics(SM_YVIRTUALSCREEN),
                        GetSystemMetrics(SM_CXVIRTUALSCREEN),
                        GetSystemMetrics(SM_CYVIRTUALSCREEN),
                    )
                };
                if width < 1 || height < 1 {
                    return Err(InputError::Unavailable);
                }
                let axis = |point: i32, start: i32, pixels: i32| {
                    let length = i64::from(pixels);
                    let offset = (i64::from(point) - i64::from(start)).clamp(0, length - 1);
                    ((offset * 65536 + length / 2) / length).min(65535) as i32
                };
                emit(mouse(
                    MOUSEEVENTF_VIRTUALDESK | MOUSEEVENTF_ABSOLUTE | MOUSEEVENTF_MOVE,
                    axis(x, left, width),
                    axis(y, top, height),
                    0,
                ))
            }
            Input::Button { button, down } => {
                let (flags, value) = match (button, down) {
                    (1, true) => (MOUSEEVENTF_LEFTDOWN, 0),
                    (1, false) => (MOUSEEVENTF_LEFTUP, 0),
                    (2, true) => (MOUSEEVENTF_RIGHTDOWN, 0),
                    (2, false) => (MOUSEEVENTF_RIGHTUP, 0),
                    (3, true) => (MOUSEEVENTF_MIDDLEDOWN, 0),
                    (3, false) => (MOUSEEVENTF_MIDDLEUP, 0),
                    (4 | 5, true) => (MOUSEEVENTF_XDOWN, u32::from(button - 3)),
                    (4 | 5, false) => (MOUSEEVENTF_XUP, u32::from(button - 3)),
                    _ => return Err(InputError::Unsupported),
                };
                emit(mouse(flags, 0, 0, value))
            }
            Input::Wheel {
                horizontal,
                vertical,
            } => {
                if vertical != 0 {
                    emit(mouse(MOUSEEVENTF_WHEEL, 0, 0, vertical as u32))?;
                }
                if horizontal != 0 {
                    emit(mouse(MOUSEEVENTF_HWHEEL, 0, 0, horizontal as u32))?;
                }
                Ok(())
            }
            Input::Key { usage, down } => {
                let mut flags = if down { 0 } else { KEYEVENTF_KEYUP };
                let (vk, code) = match usage {
                    0x0007_0046 => (0x2c, 0),
                    0x0007_0048 => (0x13, 0),
                    _ => {
                        let scan = scan_code(usage).ok_or(InputError::Unsupported)?;
                        flags |= KEYEVENTF_SCANCODE;
                        if scan >> 8 == 0xe0 {
                            flags |= KEYEVENTF_EXTENDEDKEY;
                        }
                        (0, scan & 0xff)
                    }
                };
                emit(INPUT {
                    r#type: INPUT_KEYBOARD,
                    Anonymous: INPUT_0 {
                        ki: KEYBDINPUT {
                            wVk: vk,
                            wScan: code,
                            dwFlags: flags,
                            ..KEYBDINPUT::default()
                        },
                    },
                })
            }
        }
    }
}

fn mouse(flags: u32, dx: i32, dy: i32, value: u32) -> INPUT {
    INPUT {
        r#type: INPUT_MOUSE,
        Anonymous: INPUT_0 {
            mi: MOUSEINPUT {
                dx,
                dy,
                mouseData: value,
                dwFlags: flags,
                ..MOUSEINPUT::default()
            },
        },
    }
}

fn emit(input: INPUT) -> Result<(), InputError> {
    // SAFETY: The pointer refers to one initialized INPUT for the duration of this call.
    if unsafe { SendInput(1, &input, size_of::<INPUT>() as i32) } == 1 {
        Ok(())
    } else {
        Err(InputError::Rejected)
    }
}

fn scan_code(usage: u32) -> Option<u16> {
    if usage >> 16 != 7 {
        return None;
    }
    let id = (usage & 0xffff) as usize;
    Some(match id {
        4..=29 => [
            30, 48, 46, 32, 18, 33, 34, 35, 23, 36, 37, 38, 50, 49, 24, 25, 16, 19, 31, 20, 22, 47,
            17, 45, 21, 44,
        ][id - 4],
        30..=39 => (id - 28) as u16,
        40..=57 => [
            28, 1, 14, 15, 57, 12, 13, 26, 27, 43, 86, 39, 40, 41, 51, 52, 53, 58,
        ][id - 40],
        58..=67 => (id + 1) as u16,
        68 => 0x57,
        69 => 0x58,
        71 => 0x46,
        73..=82 => [
            0xe052, 0xe047, 0xe049, 0xe053, 0xe04f, 0xe051, 0xe04d, 0xe04b, 0xe050, 0xe048,
        ][id - 73],
        83..=99 => [
            0x45, 0xe035, 0x37, 0x4a, 0x4e, 0xe01c, 0x4f, 0x50, 0x51, 0x4b, 0x4c, 0x4d, 0x47, 0x48,
            0x49, 0x52, 0x53,
        ][id - 83],
        100 => 0x56,
        101 => 0xe05d,
        224..=231 => [0x1d, 0x2a, 0x38, 0xe05b, 0xe01d, 0x36, 0xe038, 0xe05c][id - 224],
        _ => return None,
    })
}

/// Rename within a pinned parent. MoveFileExW does not replace a destination
/// unless MOVEFILE_REPLACE_EXISTING was explicitly requested.
pub fn move_file(
    source: &std::path::Path,
    target: &std::path::Path,
    replace: bool,
) -> std::io::Result<()> {
    use std::os::windows::ffi::OsStrExt;
    use windows_sys::Win32::Storage::FileSystem::{MOVEFILE_REPLACE_EXISTING, MoveFileExW};
    let wide = |path: &std::path::Path| -> std::io::Result<Vec<u16>> {
        let mut text: Vec<_> = path.as_os_str().encode_wide().collect();
        if text.contains(&0) {
            return Err(std::io::ErrorKind::InvalidInput.into());
        }
        text.push(0);
        Ok(text)
    };
    let from = wide(source)?;
    let to = wide(target)?;
    let flags = if replace {
        MOVEFILE_REPLACE_EXISTING
    } else {
        0
    };
    // SAFETY: both NUL-terminated UTF-16 buffers remain alive through the call.
    if unsafe { MoveFileExW(from.as_ptr(), to.as_ptr(), flags) } == 0 {
        return Err(std::io::Error::last_os_error());
    }
    Ok(())
}

#[cfg(test)]
mod desktop_tests {
    use super::*;

    #[test]
    fn compares_utf16_names_and_only_recovers_to_the_user_desktop() {
        let name = |value: &str| value.encode_utf16().collect::<Vec<_>>();
        let default = name("Default");
        let other = name("测试桌面");
        assert_eq!(desktop_action(&default, &default), DesktopAction::Current);
        assert_eq!(desktop_action(&other, &other), DesktopAction::Current);
        assert_eq!(
            desktop_action(&other, &default),
            DesktopAction::RestoreDefault
        );
        for unavailable in [name("Winlogon"), name("Default2"), other, Vec::new()] {
            assert_eq!(
                desktop_action(&default, &unavailable),
                DesktopAction::Unavailable
            );
        }
    }

    #[test]
    fn worker_probe_tolerates_inaccessible_or_changing_desktops() {
        let before = thread_desktop();
        // SAFETY: Read-only non-inheritable probe, with ownership transferred
        // to InputDesktop on success. CI may not have an interactive desktop.
        let raw = unsafe { OpenInputDesktop(0, 0, DESKTOP_READOBJECTS | DESKTOP_WRITEOBJECTS) };
        if raw.is_null() {
            let _ = sync_input_desktop();
            return;
        }
        let input = InputDesktop(raw);
        let mut first = [0; 256];
        let mut second = [0; 256];
        if let (Some(a), Some(b)) = (
            desktop_name(before, &mut first),
            desktop_name(input.0, &mut second),
        ) && a == b
        {
            assert!(sync_input_desktop());
            assert_eq!(before, thread_desktop());
        } else {
            let _ = sync_input_desktop();
        }
    }
}
