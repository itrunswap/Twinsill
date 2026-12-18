//! Local, read-only diagnostics. A matching service name does not authenticate
//! its binary or imply that it provides access to a particular desktop.
#![deny(unsafe_code)]

#[cfg(windows)]
#[allow(unsafe_code)]
mod windows;

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Status {
    NotInstalled,
    Running,
    Stopped,
    Paused,
    Pending,
    Denied,
    Unavailable,
    Unsupported,
}

impl Status {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::NotInstalled => "not_installed",
            Self::Running => "running",
            Self::Stopped => "stopped",
            Self::Paused => "paused",
            Self::Pending => "pending",
            Self::Denied => "access_denied",
            Self::Unavailable => "unavailable",
            Self::Unsupported => "unsupported",
        }
    }
}

pub fn status() -> Status {
    #[cfg(windows)]
    {
        windows::query()
    }
    #[cfg(not(windows))]
    {
        Status::Unsupported
    }
}

#[cfg(all(test, not(windows)))]
#[test]
fn non_windows_has_no_service() {
    assert_eq!(status(), Status::Unsupported);
}
