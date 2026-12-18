use nexdesk_core::CursorKind;

unsafe extern "C" {
    fn nexdesk_system_cursor() -> i32;
}

unsafe extern "C" {
    fn nexdesk_prepare_agent_app();
    fn nexdesk_run_agent_loop();
    fn nexdesk_stop_agent_loop();
}

/// Only for the agent executable, before starting its worker threads.
pub fn prepare_agent_app() {
    // SAFETY: The native function checks the main thread and takes no pointers.
    unsafe { nexdesk_prepare_agent_app() }
}

pub fn run_agent_loop() {
    // SAFETY: Called on the process main thread, once, with no borrowed data.
    unsafe { nexdesk_run_agent_loop() }
}
pub fn stop_agent_loop() {
    // SAFETY: Schedules termination on the main run loop without accessing Rust storage.
    unsafe { nexdesk_stop_agent_loop() }
}

fn decode(value: i32) -> Result<CursorKind, &'static str> {
    // CursorStatus in native/macos/system_cursor.m. No exception details or
    // system-provided strings cross this boundary.
    u32::try_from(value)
        .map(|code| match code {
            0..=10 => CursorKind::from_wire(code),
            // The native sampler's 11 means CGCursorIsVisible() was false.
            // Only capture fallback sends wire 11 for a cursor baked into video.
            11 => CursorKind::TemporarilyHidden,
            _ => CursorKind::Arrow,
        })
        .map_err(|_| match value {
            -1 => "cursor_arrow_missing",
            -2 => "cursor_arrow_exception",
            -3 => "cursor_current_missing",
            -4 => "cursor_sample_exception",
            -5 => "cursor_no_gui_session",
            -6 => "cursor_appkit_unavailable",
            -7 => "cursor_appkit_exception",
            -8 => "cursor_main_timeout",
            -9 => "cursor_off_main",
            _ => "cursor_unavailable",
        })
}

fn read_cursor() -> Result<CursorKind, &'static str> {
    // SAFETY: no borrowed pointers cross the bridge; AppKit objects stay on the main queue.
    decode(unsafe { nexdesk_system_cursor() })
}

pub struct SystemCursor;
impl SystemCursor {
    pub fn open() -> Option<Self> {
        Self::try_open().ok()
    }

    /// Report only the initial probe to the session. Transient failures during
    /// polling leave the last shape in place without producing repeated logs.
    pub fn try_open() -> Result<Self, &'static str> {
        read_cursor().map(|_| Self)
    }

    pub fn sample(&mut self) -> Option<CursorKind> {
        read_cursor().ok()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn cursor_probe_preserves_shapes_and_only_returns_known_failure_codes() {
        for code in 0..=10 {
            assert_eq!(decode(code), Ok(CursorKind::from_wire(code as u32)));
        }
        assert_eq!(decode(11), Ok(CursorKind::TemporarilyHidden));
        assert_eq!(decode(12), Ok(CursorKind::Arrow));
        assert_eq!(decode(-1), Err("cursor_arrow_missing"));
        assert_eq!(decode(-2), Err("cursor_arrow_exception"));
        assert_eq!(decode(-3), Err("cursor_current_missing"));
        assert_eq!(decode(-4), Err("cursor_sample_exception"));
        assert_eq!(decode(-5), Err("cursor_no_gui_session"));
        assert_eq!(decode(-6), Err("cursor_appkit_unavailable"));
        assert_eq!(decode(-7), Err("cursor_appkit_exception"));
        assert_eq!(decode(-8), Err("cursor_main_timeout"));
        assert_eq!(decode(-9), Err("cursor_off_main"));
        assert_eq!(decode(i32::MIN), Err("cursor_unavailable"));
    }
}
