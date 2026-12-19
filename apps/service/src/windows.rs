use super::Status;
use std::ptr;
use windows_sys::Win32::{
    Foundation::{ERROR_ACCESS_DENIED, ERROR_SERVICE_DOES_NOT_EXIST, GetLastError},
    System::Services::{
        CloseServiceHandle, OpenSCManagerW, OpenServiceW, QueryServiceStatus, SC_HANDLE,
        SC_MANAGER_CONNECT, SERVICE_CONTINUE_PENDING, SERVICE_PAUSE_PENDING, SERVICE_PAUSED,
        SERVICE_QUERY_STATUS, SERVICE_RUNNING, SERVICE_START_PENDING, SERVICE_STATUS,
        SERVICE_STOP_PENDING, SERVICE_STOPPED,
    },
};

struct Handle(SC_HANDLE);

impl Drop for Handle {
    fn drop(&mut self) {
        // SAFETY: Only non-null handles owned by this query are wrapped.
        unsafe { CloseServiceHandle(self.0) };
    }
}

fn failure(error: u32) -> Status {
    match error {
        ERROR_SERVICE_DOES_NOT_EXIST => Status::NotInstalled,
        ERROR_ACCESS_DENIED => Status::Denied,
        _ => Status::Unavailable,
    }
}

fn state(value: u32) -> Status {
    match value {
        SERVICE_RUNNING => Status::Running,
        SERVICE_STOPPED => Status::Stopped,
        SERVICE_PAUSED => Status::Paused,
        SERVICE_START_PENDING
        | SERVICE_STOP_PENDING
        | SERVICE_CONTINUE_PENDING
        | SERVICE_PAUSE_PENDING => Status::Pending,
        _ => Status::Unavailable,
    }
}

pub(super) fn query() -> Status {
    // SAFETY: Null machine/database selects the local SCM. The fixed service
    // name is NUL-terminated. Both owned handles outlive the status query.
    unsafe {
        let manager = OpenSCManagerW(ptr::null(), ptr::null(), SC_MANAGER_CONNECT);
        if manager.is_null() {
            return failure(GetLastError());
        }
        let manager = Handle(manager);
        let service = OpenServiceW(
            manager.0,
            windows_sys::w!("TwinsillService"),
            SERVICE_QUERY_STATUS,
        );
        if service.is_null() {
            return failure(GetLastError());
        }
        let service = Handle(service);
        let mut info = SERVICE_STATUS::default();
        if QueryServiceStatus(service.0, &mut info) == 0 {
            return failure(GetLastError());
        }
        state(info.dwCurrentState)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_a_confirmed_running_state_is_reported_as_running() {
        assert_eq!(state(SERVICE_RUNNING), Status::Running);
        assert_eq!(state(SERVICE_STOPPED), Status::Stopped);
        assert_eq!(state(SERVICE_PAUSED), Status::Paused);
        for pending in [
            SERVICE_START_PENDING,
            SERVICE_STOP_PENDING,
            SERVICE_PAUSE_PENDING,
            SERVICE_CONTINUE_PENDING,
        ] {
            assert_eq!(state(pending), Status::Pending);
        }
        assert_eq!(state(u32::MAX), Status::Unavailable);
    }

    #[test]
    fn a_failed_query_does_not_imply_absence() {
        assert_eq!(failure(ERROR_SERVICE_DOES_NOT_EXIST), Status::NotInstalled);
        assert_eq!(failure(ERROR_ACCESS_DENIED), Status::Denied);
        assert_eq!(failure(0), Status::Unavailable);
    }
}
