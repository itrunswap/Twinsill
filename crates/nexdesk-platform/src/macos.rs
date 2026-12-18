use std::{
    ffi::c_void,
    ptr::{NonNull, null},
    sync::Mutex,
};

use crate::{Injector, Input, InputError, Region, macos_keyboard::Keyboard};

#[repr(C)]
#[derive(Clone, Copy, Default)]
struct Point {
    x: f64,
    y: f64,
}

#[repr(C)]
struct Size {
    width: f64,
    height: f64,
}

#[repr(C)]
struct Rect {
    origin: Point,
    size: Size,
}

#[link(name = "CoreGraphics", kind = "framework")]
unsafe extern "C" {
    fn CGDisplayBounds(display: u32) -> Rect;
    fn CGDisplayIsActive(display: u32) -> u32;
    fn CGDisplayMirrorsDisplay(display: u32) -> u32;
    fn CGGetActiveDisplayList(max_displays: u32, displays: *mut u32, count: *mut u32) -> i32;
    fn CGPreflightScreenCaptureAccess() -> bool;
    fn CGRequestScreenCaptureAccess() -> bool;
    fn CGEventCreate(source: *const c_void) -> *mut c_void;
    fn CGEventGetLocation(event: *const c_void) -> Point;
    fn CGEventSetLocation(event: *mut c_void, point: Point);
    fn CGEventCreateMouseEvent(
        source: *const c_void,
        kind: u32,
        point: Point,
        button: u32,
    ) -> *mut c_void;
    fn CGEventCreateKeyboardEvent(source: *const c_void, key: u16, down: bool) -> *mut c_void;
    fn CGEventKeyboardSetUnicodeString(event: *mut c_void, count: usize, text: *const u16);
    fn CGEventCreateScrollWheelEvent2(
        source: *const c_void,
        units: u32,
        count: u32,
        first: i32,
        second: i32,
        third: i32,
    ) -> *mut c_void;
    fn CGEventSetFlags(event: *mut c_void, flags: u64);
    fn CGEventPost(tap: u32, event: *const c_void);
}

#[link(name = "ApplicationServices", kind = "framework")]
unsafe extern "C" {
    static kAXTrustedCheckOptionPrompt: *const c_void;
    fn AXIsProcessTrusted() -> bool;
    fn AXIsProcessTrustedWithOptions(options: *const c_void) -> bool;
}

#[link(name = "CoreFoundation", kind = "framework")]
unsafe extern "C" {
    static kCFBooleanTrue: *const c_void;
    static kCFTypeDictionaryKeyCallBacks: c_void;
    static kCFTypeDictionaryValueCallBacks: c_void;
    fn CFDictionaryCreate(
        allocator: *const c_void,
        keys: *const *const c_void,
        values: *const *const c_void,
        count: isize,
        key_callbacks: *const c_void,
        value_callbacks: *const c_void,
    ) -> *const c_void;
    fn CFRelease(object: *const c_void);
}

pub fn initialize() {}

// Binary property list with one NSString ("com.apple.backupd"), as used by
// Time Machine. Work on the pinned descriptor, including for pre-existing keys.
const BACKUP_ATTRIBUTE: &std::ffi::CStr = c"com.apple.metadata:com_apple_backup_excludeItem";
const BACKUP_EXCLUSION: &[u8] = b"bplist00_\x10\x11com.apple.backupd\
    \x08\x00\x00\x00\x00\x00\x00\x01\x01\
    \x00\x00\x00\x00\x00\x00\x00\x01\
    \x00\x00\x00\x00\x00\x00\x00\x00\
    \x00\x00\x00\x00\x00\x00\x00\x1c";

fn excluded_from_backup(file: &std::fs::File) -> bool {
    use std::os::fd::AsRawFd;
    let mut value = [0; BACKUP_EXCLUSION.len()];
    // SAFETY: The borrowed descriptor and NUL-terminated name stay live, and
    // the writable buffer spans exactly the supplied number of bytes.
    let n = unsafe {
        libc::fgetxattr(
            file.as_raw_fd(),
            BACKUP_ATTRIBUTE.as_ptr(),
            value.as_mut_ptr().cast(),
            value.len(),
            0,
            0,
        )
    };
    n == value.len() as isize && value == BACKUP_EXCLUSION
}

pub fn exclude_from_backup(file: &std::fs::File) -> std::io::Result<()> {
    use std::os::fd::AsRawFd;
    if excluded_from_backup(file) {
        return Ok(());
    }
    // SAFETY: Both static buffers and the borrowed descriptor remain valid
    // throughout this synchronous call. No path is resolved a second time.
    let result = unsafe {
        libc::fsetxattr(
            file.as_raw_fd(),
            BACKUP_ATTRIBUTE.as_ptr(),
            BACKUP_EXCLUSION.as_ptr().cast(),
            BACKUP_EXCLUSION.len(),
            0,
            0,
        )
    };
    if result == 0 {
        Ok(())
    } else {
        Err(std::io::Error::last_os_error())
    }
}

#[test]
fn backup_exclusion_stays_with_the_published_file() -> std::io::Result<()> {
    let temp = tempfile::tempdir()?;
    let path = temp.path().join("key.tmp");
    let key = temp.path().join("vault.key");
    exclude_from_backup(&std::fs::File::create(&path)?)?;
    std::fs::rename(path, &key)?;
    let file = std::fs::File::open(key)?;
    assert!(excluded_from_backup(&file));
    exclude_from_backup(&file)
}

unsafe extern "C" {
    fn nexdesk_prevent_idle_sleep(assertion: *mut u32) -> bool;
    fn nexdesk_prevent_idle_display_sleep(assertion: *mut u32) -> bool;
    fn IOPMAssertionRelease(assertion: u32) -> i32;
}

pub fn set_prevent_sleep(enabled: bool) -> bool {
    static ASSERTION: Mutex<Option<u32>> = Mutex::new(None);
    set_idle_assertion(&ASSERTION, enabled, nexdesk_prevent_idle_sleep)
}

pub fn set_keep_display_awake(enabled: bool) -> bool {
    static ASSERTION: Mutex<Option<u32>> = Mutex::new(None);
    set_idle_assertion(&ASSERTION, enabled, nexdesk_prevent_idle_display_sleep)
}

fn set_idle_assertion(
    assertion: &Mutex<Option<u32>>,
    enabled: bool,
    create: unsafe extern "C" fn(*mut u32) -> bool,
) -> bool {
    let Ok(mut assertion) = assertion.lock() else {
        return false;
    };
    match (*assertion, enabled) {
        (None, true) => {
            let mut id = 0;
            // SAFETY: The shim writes to this live IOPMAssertionID and retains
            // no pointer. IOKit clears the assertion when the process exits.
            if !unsafe { create(&mut id) } {
                return false;
            }
            *assertion = Some(id);
        }
        (Some(id), false) => {
            // SAFETY: This ID was acquired by this process under ASSERTION.
            if unsafe { IOPMAssertionRelease(id) } != 0 {
                return false;
            }
            *assertion = None;
        }
        _ => {}
    }
    true
}

pub fn lock_screen() -> bool {
    use std::process::{Command, Stdio};

    let suspended = Command::new(
        "/System/Library/CoreServices/Menu Extras/User.menu/Contents/Resources/CGSession",
    )
    .arg("-suspend")
    .stdin(Stdio::null())
    .stdout(Stdio::null())
    .stderr(Stdio::null())
    .status()
    .is_ok_and(|status| status.success());
    suspended || crate::remote_devices::lock_with_login_framework()
}

pub fn restart_computer() -> bool {
    system_events_power(r#"tell application "System Events" to restart"#)
}

pub fn shutdown_computer() -> bool {
    system_events_power(r#"tell application "System Events" to shut down"#)
}

fn system_events_power(script: &str) -> bool {
    use std::process::{Command, Stdio};

    Command::new("/usr/bin/osascript")
        .args(["-e", script])
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status()
        .is_ok_and(|status| status.success())
}

pub fn request_permissions() -> bool {
    // Legacy CLI users explicitly ask for both, even if one is declined.
    let capture = request_screen_recording();
    let input = request_accessibility();
    capture && input
}

pub fn screen_recording_allowed() -> bool {
    // SAFETY: This query takes no arguments and never prompts for permission.
    unsafe { CGPreflightScreenCaptureAccess() }
}

pub fn accessibility_allowed() -> bool {
    // SAFETY: Read-only query matching the check in NativeInput::open.
    unsafe { AXIsProcessTrusted() }
}

pub fn request_screen_recording() -> bool {
    // SAFETY: Only called in response to the operator's request to share.
    screen_recording_allowed() || unsafe { CGRequestScreenCaptureAccess() }
}

pub fn request_accessibility() -> bool {
    if accessibility_allowed() {
        return true;
    }
    // SAFETY: The key and value are CF objects. CoreFoundation's standard
    // callbacks retain them until the dictionary is released below.
    // AX borrows the dictionary for this call, even when the prompt is asynchronous.
    unsafe {
        let options = CFDictionaryCreate(
            null(),
            &raw const kAXTrustedCheckOptionPrompt,
            &raw const kCFBooleanTrue,
            1,
            &raw const kCFTypeDictionaryKeyCallBacks,
            &raw const kCFTypeDictionaryValueCallBacks,
        );
        if options.is_null() {
            return false;
        }
        let trusted = AXIsProcessTrustedWithOptions(options);
        CFRelease(options);
        trusted
    }
}

pub fn capture_display_ids() -> Option<Vec<u32>> {
    let mut displays = [0; 32];
    let mut count = 0;
    // SAFETY: The query is read-only and both output buffers are valid for the call.
    unsafe {
        if !screen_recording_allowed() {
            return Some(Vec::new());
        }
        if CGGetActiveDisplayList(displays.len() as u32, displays.as_mut_ptr(), &mut count) != 0 {
            return None;
        }
    }
    Some(
        displays
            .get(..count as usize)?
            .iter()
            .copied()
            // SAFETY: Each ID comes from the active-display list.
            .filter(|&id| id != 0 && unsafe { CGDisplayMirrorsDisplay(id) } == 0)
            .collect(),
    )
}

pub fn screen_region(id: u64, platform_id: i64, _captured: Region) -> Option<Region> {
    let id = if platform_id > 0 {
        u32::try_from(platform_id).ok()?
    } else {
        u32::try_from(id).ok()?
    };
    // SAFETY: CoreGraphics validates the ID. Bounds are logical display coordinates.
    let rect = unsafe {
        if CGDisplayIsActive(id) == 0 {
            return None;
        }
        CGDisplayBounds(id)
    };
    (rect.size.width > 0.0 && rect.size.height > 0.0).then_some(Region {
        left: rect.origin.x.round() as i32,
        top: rect.origin.y.round() as i32,
        width: rect.size.width.round() as u32,
        height: rect.size.height.round() as u32,
    })
}

pub struct NativeInput {
    point: Point,
    buttons: [bool; 5],
    keyboard: Keyboard,
}

impl NativeInput {
    pub fn open() -> Result<Self, InputError> {
        // SAFETY: The OS permission check is local and never requests elevation.
        if !accessibility_allowed() {
            return Err(InputError::Unavailable);
        }
        // SAFETY: A null source uses the default event source. The new event owns itself.
        let initial = Event::from_raw(unsafe { CGEventCreate(null()) })?;
        // SAFETY: `initial` keeps the event alive for this call.
        let point = unsafe { CGEventGetLocation(initial.0.as_ptr()) };
        Ok(Self {
            point,
            buttons: [false; 5],
            keyboard: Keyboard::default(),
        })
    }
}

impl Injector for NativeInput {
    fn insert_text(&mut self, text: &str) -> Result<(), InputError> {
        // SAFETY: Accessibility is checked before posting any keyboard events.
        if !accessibility_allowed() {
            return Err(InputError::Unavailable);
        }
        for character in text.chars() {
            let mut units = [0; 2];
            let encoded = character.encode_utf16(&mut units);
            for down in [true, false] {
                // SAFETY: The event and the UTF-16 buffer live through the synchronous calls.
                let event =
                    Event::from_raw(unsafe { CGEventCreateKeyboardEvent(null(), 0, down) })?;
                unsafe {
                    // Text commits already contain the desired case and punctuation.
                    CGEventSetFlags(event.0.as_ptr(), 0);
                    CGEventKeyboardSetUnicodeString(
                        event.0.as_ptr(),
                        encoded.len(),
                        encoded.as_ptr(),
                    );
                    CGEventPost(0, event.0.as_ptr());
                }
            }
        }
        Ok(())
    }

    fn send(&mut self, input: Input) -> Result<(), InputError> {
        // SAFETY: A revoked Accessibility permission fails closed and new events use an owned object.
        if !accessibility_allowed() {
            return Err(InputError::Unavailable);
        }
        let event = match input {
            Input::Move { x, y } => {
                self.point = Point {
                    x: f64::from(x),
                    y: f64::from(y),
                };
                let (kind, button) = match self.buttons.iter().position(|down| *down) {
                    Some(0) => (6, 0),
                    Some(1) => (7, 1),
                    Some(index) => (27, index as u32),
                    None => (5, 0),
                };
                // SAFETY: CGPoint and event constants match the CoreGraphics ABI.
                unsafe { CGEventCreateMouseEvent(null(), kind, self.point, button) }
            }
            Input::Button { button, down } => {
                if !(1..=5).contains(&button) {
                    return Err(InputError::Unsupported);
                }
                let index = usize::from(button - 1);
                let kind = match (index, down) {
                    (0, true) => 1,
                    (0, false) => 2,
                    (1, true) => 3,
                    (1, false) => 4,
                    (_, true) => 25,
                    (_, false) => 26,
                };
                self.buttons[index] = down;
                // SAFETY: The button number is within the supported range.
                unsafe { CGEventCreateMouseEvent(null(), kind, self.point, index as u32) }
            }
            Input::Wheel {
                horizontal,
                vertical,
            } => {
                // SAFETY: Pixel scroll event expects two signed axis values.
                unsafe { CGEventCreateScrollWheelEvent2(null(), 0, 2, vertical, horizontal, 0) }
            }
            Input::Key { usage, down } => {
                if let Some(event) = Event::keyboard(&mut self.keyboard, usage, down)? {
                    event.post();
                }
                return Ok(());
            }
        };
        let event = Event::from_raw(event)?;
        // SAFETY: Event is retained until CoreGraphics has consumed the post call.
        unsafe {
            if matches!(input, Input::Wheel { .. }) {
                CGEventSetLocation(event.0.as_ptr(), self.point);
            }
            CGEventSetFlags(event.0.as_ptr(), self.keyboard.flags());
        }
        event.post();
        Ok(())
    }
}

struct Event(NonNull<c_void>);

impl Event {
    fn post(&self) {
        // SAFETY: self owns a live Quartz reference through this call.
        unsafe { CGEventPost(0, self.0.as_ptr()) };
    }

    fn keyboard(
        keyboard: &mut Keyboard,
        usage: u32,
        down: bool,
    ) -> Result<Option<Self>, InputError> {
        // Commit the lock and modifiers only if Quartz created the event.
        let mut next = *keyboard;
        let Some(key) = next.key(usage, down)? else {
            return Ok(None);
        };
        // SAFETY: The key code is validated and the event owns its reference.
        let event =
            Self::from_raw(unsafe { CGEventCreateKeyboardEvent(null(), key.code, key.down) })?;
        // SAFETY: The event is live and flags is a CGEventFlags bit mask.
        unsafe { CGEventSetFlags(event.0.as_ptr(), key.flags) };
        *keyboard = next;
        Ok(Some(event))
    }

    fn from_raw(pointer: *mut c_void) -> Result<Self, InputError> {
        NonNull::new(pointer).map(Self).ok_or(InputError::Rejected)
    }
}

impl Drop for Event {
    fn drop(&mut self) {
        // SAFETY: Each CGEventCreate* success transfers exactly one reference.
        unsafe { CFRelease(self.0.as_ptr()) };
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    unsafe extern "C" {
        fn CGEventGetFlags(event: *const c_void) -> u64;
        fn CGEventGetIntegerValueField(event: *const c_void, field: u32) -> i64;
    }

    #[test]
    fn quartz_caps_events_retain_the_physical_code_and_flags() -> Result<(), InputError> {
        // Inspect real Quartz events without posting input to a developer's Mac.
        const KEYCODE: u32 = 9; // kCGKeyboardEventKeycode
        let mut keyboard = Keyboard::default();
        for (usage, down, code, flags) in [
            (0x70039, true, 0x39, 1 << 16),
            (0x70039, false, 0x39, 0),
            (0x70004, true, 0, 1 << 16),
            (0x70004, false, 0, 1 << 16),
            (0x70039, true, 0x39, 1 << 16),
            (0x70039, false, 0x39, 0),
            (0x70004, true, 0, 0),
        ] {
            let event = Event::keyboard(&mut keyboard, usage, down)?.ok_or(InputError::Rejected)?;
            // SAFETY: Both queries borrow a live CGEvent.
            unsafe {
                assert_eq!(CGEventGetIntegerValueField(event.0.as_ptr(), KEYCODE), code);
                assert_eq!(CGEventGetFlags(event.0.as_ptr()), flags);
            }
        }
        Ok(())
    }
}
