use std::{
    ffi::OsString,
    io,
    os::windows::{
        ffi::{OsStrExt, OsStringExt},
        io::{AsRawHandle, FromRawHandle, OwnedHandle},
    },
    path::PathBuf,
    ptr,
    sync::mpsc::{Receiver, SyncSender, sync_channel},
};

use portable_pty::{CommandBuilder, PtySize};
use windows_sys::Win32::{
    Foundation::{INVALID_HANDLE_VALUE, WAIT_TIMEOUT},
    Security::{
        GetTokenInformation, IsValidSid, IsWellKnownSid, SID_AND_ATTRIBUTES, TOKEN_ELEVATION,
        TOKEN_GROUPS, TOKEN_INFORMATION_CLASS, TOKEN_QUERY, TOKEN_USER, TokenElevation,
        TokenGroups, TokenSessionId, TokenUser, WinAnonymousSid, WinBuiltinAdministratorsSid,
        WinLocalServiceSid, WinLocalSystemSid, WinNetworkServiceSid, WinServiceSid,
    },
    System::{
        Console::{
            COORD, ClosePseudoConsole, CreatePseudoConsole, HPCON, PSEUDOCONSOLE_INHERIT_CURSOR,
            ResizePseudoConsole,
        },
        JobObjects::{
            AssignProcessToJobObject, CreateJobObjectW, JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE,
            JOBOBJECT_EXTENDED_LIMIT_INFORMATION, JobObjectExtendedLimitInformation,
            SetInformationJobObject, TerminateJobObject,
        },
        SystemInformation::GetSystemDirectoryW,
        SystemServices::{SE_GROUP_ENABLED, SE_GROUP_USE_FOR_DENY_ONLY},
        Threading::{
            CREATE_SUSPENDED, CREATE_UNICODE_ENVIRONMENT, CreateProcessW,
            DeleteProcThreadAttributeList, EXTENDED_STARTUPINFO_PRESENT, GetCurrentProcess,
            InitializeProcThreadAttributeList, OpenProcessToken,
            PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE, PROCESS_INFORMATION, ResumeThread,
            STARTF_USESTDHANDLES, STARTUPINFOEXW, TerminateProcess, UpdateProcThreadAttribute,
            WaitForSingleObject,
        },
    },
};

#[derive(Default)]
struct Account {
    session: u32,
    service: bool,
    elevated: bool,
    enabled_admin: bool,
}

impl Account {
    fn user_session(&self) -> bool {
        !self.service && self.session != 0 && self.session != u32::MAX
    }

    fn shell_allowed(&self) -> bool {
        self.user_session() && !self.elevated && !self.enabled_admin
    }
}

fn enabled_admin_group(attributes: u32) -> bool {
    attributes & SE_GROUP_ENABLED as u32 != 0 && attributes & SE_GROUP_USE_FOR_DENY_ONLY as u32 == 0
}

fn group_table_fits(count: usize, len: usize) -> bool {
    len.checked_sub(std::mem::offset_of!(TOKEN_GROUPS, Groups))
        .is_some_and(|bytes| count <= bytes / size_of::<SID_AND_ATTRIBUTES>())
}

// These four local queries return structures aligned to at most pointer width.
// Keep their buffers alive while examining SIDs embedded in the token data.
fn token_data(
    token: &OwnedHandle,
    kind: TOKEN_INFORMATION_CLASS,
    min: usize,
) -> Option<(Vec<usize>, usize)> {
    let mut len = 0;
    // SAFETY: A null buffer with zero capacity requests only the required length.
    unsafe { GetTokenInformation(token.as_raw_handle(), kind, ptr::null_mut(), 0, &mut len) };
    if !(min..=1024 * 1024).contains(&(len as usize)) {
        return None;
    }
    let mut data = vec![0usize; (len as usize).div_ceil(size_of::<usize>())];
    let mut written = 0;
    // SAFETY: The allocation contains at least len writable bytes.
    let ok = unsafe {
        GetTokenInformation(
            token.as_raw_handle(),
            kind,
            data.as_mut_ptr().cast(),
            len,
            &mut written,
        )
    };
    (ok != 0 && written == len).then_some((data, written as usize))
}

fn current_account() -> Option<Account> {
    let mut token = ptr::null_mut();
    // SAFETY: Only inspect this process. A successful query transfers one handle.
    if unsafe { OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &mut token) } == 0 {
        return None;
    }
    // SAFETY: This is the single owner of the handle returned above.
    let token = unsafe { OwnedHandle::from_raw_handle(token) };
    let (session, _) = token_data(&token, TokenSessionId, size_of::<u32>())?;
    let (elevation, _) = token_data(&token, TokenElevation, size_of::<TOKEN_ELEVATION>())?;
    let (user, _) = token_data(&token, TokenUser, size_of::<TOKEN_USER>())?;
    let (groups, group_bytes) = token_data(&token, TokenGroups, size_of::<TOKEN_GROUPS>())?;
    // SAFETY: Each successful query returned the indicated Win32 structure.
    // SIDs are provided by Windows and remain valid in their original allocation.
    unsafe {
        let sid = (*user.as_ptr().cast::<TOKEN_USER>()).User.Sid;
        if sid.is_null() || IsValidSid(sid) == 0 {
            return None;
        }
        let mut account = Account {
            session: *session.as_ptr().cast::<u32>(),
            elevated: (*elevation.as_ptr().cast::<TOKEN_ELEVATION>()).TokenIsElevated != 0,
            service: [
                WinLocalSystemSid,
                WinLocalServiceSid,
                WinNetworkServiceSid,
                WinAnonymousSid,
            ]
            .into_iter()
            .any(|kind| IsWellKnownSid(sid, kind) != 0),
            enabled_admin: false,
        };
        let count = (*groups.as_ptr().cast::<TOKEN_GROUPS>()).GroupCount as usize;
        let offset = std::mem::offset_of!(TOKEN_GROUPS, Groups);
        if !group_table_fits(count, group_bytes) {
            return None;
        }
        let first = groups
            .as_ptr()
            .byte_add(offset)
            .cast::<SID_AND_ATTRIBUTES>();
        for group in std::slice::from_raw_parts(first, count) {
            if group.Sid.is_null() || IsValidSid(group.Sid) == 0 {
                return None;
            }
            // A filtered administrator SID can deny access but grants no privileges.
            account.enabled_admin |= IsWellKnownSid(group.Sid, WinBuiltinAdministratorsSid) != 0
                && enabled_admin_group(group.Attributes);
            account.service |= IsWellKnownSid(group.Sid, WinServiceSid) != 0;
        }
        Some(account)
    }
}

pub(super) fn user_session() -> bool {
    current_account().is_some_and(|account| account.user_session())
}

pub(super) fn ordinary_user() -> bool {
    current_account().is_some_and(|account| account.shell_allowed())
}

pub(super) fn command() -> io::Result<CommandBuilder> {
    let mut buffer = [0; 512];
    // SAFETY: The output buffer has exactly the provided capacity in UTF-16 code units.
    let length = unsafe { GetSystemDirectoryW(buffer.as_mut_ptr(), buffer.len() as u32) } as usize;
    if length == 0 || length >= buffer.len() {
        return Err(io::Error::last_os_error());
    }
    let path = PathBuf::from(OsString::from_wide(&buffer[..length])).join("cmd.exe");
    Ok(CommandBuilder::new(path))
}

pub(super) struct StartupCursor {
    input: Option<(tokio::sync::mpsc::Sender<Vec<u8>>, SyncSender<()>)>,
    matched: usize,
}

impl StartupCursor {
    pub(super) fn new(input: tokio::sync::mpsc::Sender<Vec<u8>>) -> (Self, Receiver<()>) {
        let (ready, receive) = sync_channel(1);
        (
            Self {
                input: Some((input, ready)),
                matched: 0,
            },
            receive,
        )
    }

    pub(super) fn observe(&mut self, output: &[u8]) {
        const QUERY: &[u8] = b"\x1b[6n";
        if self.input.is_none() {
            return;
        }
        for &byte in output {
            if byte == QUERY[self.matched] {
                self.matched += 1;
                if self.matched == QUERY.len() {
                    // The new session starts in the top-left cell. Answer in the
                    // host's PTY so the remote client's terminal is never queried.
                    if let Some((input, ready)) = self.input.take() {
                        let _ = input.blocking_send(b"\x1b[1;1R".to_vec());
                        let _ = ready.send(());
                    }
                    return;
                }
            } else {
                self.matched = usize::from(byte == QUERY[0]);
            }
        }
    }
}

// portable-pty discards the initial thread handle before returning the child.
// Keep that handle until the suspended process has joined its kill-on-close job.
pub(super) struct Console(HPCON);

fn dimensions(size: PtySize) -> COORD {
    COORD {
        X: size.cols as i16,
        Y: size.rows as i16,
    }
}

impl Console {
    pub(super) fn open(size: PtySize) -> io::Result<(Self, io::PipeReader, io::PipeWriter)> {
        let (input, writer) = io::pipe()?;
        let (reader, output) = io::pipe()?;
        let mut console = 0;
        // SAFETY: The synchronous pipe ends live through creation. Success
        // gives us one HPCON, owned exclusively by Console until Drop.
        let result = unsafe {
            CreatePseudoConsole(
                dimensions(size),
                input.as_raw_handle(),
                output.as_raw_handle(),
                PSEUDOCONSOLE_INHERIT_CURSOR,
                &mut console,
            )
        };
        if result < 0 {
            return Err(io::Error::other(format!(
                "ConPTY creation failed ({result:#x})"
            )));
        }
        Ok((Self(console), reader, writer))
    }

    pub(super) fn resize(&self, size: PtySize) -> io::Result<()> {
        // SAFETY: The console remains live and the application validates both dimensions.
        if unsafe { ResizePseudoConsole(self.0, dimensions(size)) } < 0 {
            return Err(io::Error::other("ConPTY resize failed"));
        }
        Ok(())
    }

    fn spawn_suspended(&self, command: &CommandBuilder) -> io::Result<Suspended> {
        let exe = &command.get_argv()[0];
        let application: Vec<_> = exe.encode_wide().chain([0]).collect();
        let mut line: Vec<_> = [b'"' as u16]
            .into_iter()
            .chain(exe.encode_wide())
            .chain("\" /D /Q\0".encode_utf16())
            .collect();
        let mut environment = Vec::new();
        for (name, value) in command.iter_full_env_as_str() {
            environment.extend(name.encode_utf16());
            environment.push(b'=' as u16);
            environment.extend(value.encode_utf16());
            environment.push(0);
        }
        if environment.is_empty() {
            environment.push(0);
        }
        environment.push(0);
        let home = command
            .get_env("USERPROFILE")
            .filter(|path| std::path::Path::new(path).is_dir())
            .map(|path| path.encode_wide().chain([0]).collect::<Vec<_>>());
        let mut info = STARTUPINFOEXW::default();
        info.StartupInfo.cb = size_of::<STARTUPINFOEXW>() as u32;
        // As in portable-pty, prevent redirected Agent IPC handles from
        // becoming the shell's stdio. ConPTY supplies all three handles.
        info.StartupInfo.dwFlags = STARTF_USESTDHANDLES;
        info.StartupInfo.hStdInput = INVALID_HANDLE_VALUE;
        info.StartupInfo.hStdOutput = INVALID_HANDLE_VALUE;
        info.StartupInfo.hStdError = INVALID_HANDLE_VALUE;
        let mut child = PROCESS_INFORMATION::default();
        let mut bytes = 0;
        // SAFETY: A null list queries the required size without initializing a list.
        unsafe { InitializeProcThreadAttributeList(ptr::null_mut(), 1, 0, &mut bytes) };
        if bytes == 0 {
            return Err(io::Error::last_os_error());
        }
        let mut storage = vec![0usize; bytes.div_ceil(size_of::<usize>())];
        info.lpAttributeList = storage.as_mut_ptr().cast();
        // SAFETY: The aligned allocation covers bytes and stays live through deletion.
        if unsafe { InitializeProcThreadAttributeList(info.lpAttributeList, 1, 0, &mut bytes) } == 0
        {
            return Err(io::Error::last_os_error());
        }
        // SAFETY: This attribute takes the HPCON value directly. All UTF-16
        // strings are terminated, the command line is writable, and the
        // environment contains only the allowlisted entries plus a final NUL.
        let ok = unsafe {
            UpdateProcThreadAttribute(
                info.lpAttributeList,
                0,
                PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE as usize,
                self.0 as *const _,
                size_of::<HPCON>(),
                ptr::null_mut(),
                ptr::null(),
            ) != 0
                && CreateProcessW(
                    application.as_ptr(),
                    line.as_mut_ptr(),
                    ptr::null(),
                    ptr::null(),
                    0,
                    EXTENDED_STARTUPINFO_PRESENT | CREATE_UNICODE_ENVIRONMENT | CREATE_SUSPENDED,
                    environment.as_ptr().cast(),
                    home.as_ref().map_or(ptr::null(), |path| path.as_ptr()),
                    &info.StartupInfo,
                    &mut child,
                ) != 0
        };
        let error = (!ok).then(io::Error::last_os_error);
        // SAFETY: The list was initialized and is no longer in use.
        unsafe { DeleteProcThreadAttributeList(info.lpAttributeList) };
        if let Some(error) = error {
            return Err(error);
        }
        // SAFETY: CreateProcessW succeeded and transferred both handles to us.
        Ok(unsafe {
            Suspended {
                child: OwnedHandle::from_raw_handle(child.hProcess),
                thread: OwnedHandle::from_raw_handle(child.hThread),
            }
        })
    }
}

impl Drop for Console {
    fn drop(&mut self) {
        // SAFETY: This is the sole owner. The output thread drains ConPTY until EOF.
        unsafe { ClosePseudoConsole(self.0) };
    }
}

struct Suspended {
    child: OwnedHandle,
    thread: OwnedHandle,
}

impl Suspended {
    fn resume_in(self, job: &OwnedHandle) -> io::Result<OwnedHandle> {
        let process = self.child.as_raw_handle();
        // SAFETY: Both handles remain owned here. Never resume on assignment
        // failure, including when a parent job prevents nesting.
        let started = unsafe {
            AssignProcessToJobObject(job.as_raw_handle(), process) != 0
                && ResumeThread(self.thread.as_raw_handle()) != u32::MAX
        };
        if !started {
            let error = io::Error::last_os_error();
            // SAFETY: A failed assignment leaves our suspended child outside the job.
            unsafe { TerminateProcess(process, 1) };
            return Err(error);
        }
        Ok(self.child)
    }
}

pub(super) struct Process {
    pub(super) master: Console,
    child: OwnedHandle,
    job: OwnedHandle,
}

impl Process {
    pub(super) fn start(master: Console, command: &CommandBuilder) -> io::Result<Self> {
        // SAFETY: No inherited access or name is supplied for the new job.
        let job = unsafe { CreateJobObjectW(ptr::null(), ptr::null()) };
        if job.is_null() {
            return Err(io::Error::last_os_error());
        }
        // SAFETY: The successful call transferred this handle to us.
        let job = unsafe { OwnedHandle::from_raw_handle(job) };
        let mut limits = JOBOBJECT_EXTENDED_LIMIT_INFORMATION::default();
        limits.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
        // SAFETY: The handle is live and the information buffer has the specified layout.
        if unsafe {
            SetInformationJobObject(
                job.as_raw_handle(),
                JobObjectExtendedLimitInformation,
                (&limits as *const JOBOBJECT_EXTENDED_LIMIT_INFORMATION).cast(),
                size_of::<JOBOBJECT_EXTENDED_LIMIT_INFORMATION>() as u32,
            )
        } == 0
        {
            return Err(io::Error::last_os_error());
        }
        let child = master.spawn_suspended(command)?.resume_in(&job)?;
        Ok(Self { master, child, job })
    }

    pub(super) fn has_exited(&self) -> bool {
        // SAFETY: The child handle remains valid throughout this nonblocking wait.
        unsafe { WaitForSingleObject(self.child.as_raw_handle(), 0) != WAIT_TIMEOUT }
    }
}

impl Drop for Process {
    fn drop(&mut self) {
        // SAFETY: The job only contains this shell and its descendants.
        unsafe { TerminateJobObject(self.job.as_raw_handle(), 1) };
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use windows_sys::Win32::{Foundation::WAIT_OBJECT_0, System::JobObjects::IsProcessInJob};

    #[test]
    fn current_process_token_is_readable_without_elevation() {
        let account = current_account().expect("query own process identity");
        assert_eq!(account.shell_allowed(), ordinary_user());
        assert_eq!(account.user_session(), user_session());
    }

    #[test]
    fn group_count_must_fit_the_returned_bytes_without_alignment_padding() {
        let bytes = std::mem::offset_of!(TOKEN_GROUPS, Groups) + size_of::<SID_AND_ATTRIBUTES>();
        assert!(group_table_fits(1, bytes));
        assert!(!group_table_fits(1, bytes - 1));
        assert!(!group_table_fits(usize::MAX, bytes));
        assert!(!group_table_fits(0, 0));
    }

    #[test]
    fn remote_terminal_uses_effective_admin_rights_and_user_session() {
        let regular = || Account {
            session: 1,
            ..Default::default()
        };
        assert!(regular().shell_allowed());
        let deny_only = SE_GROUP_USE_FOR_DENY_ONLY as u32;
        let enabled = SE_GROUP_ENABLED as u32;
        for attributes in [deny_only, 0, enabled | deny_only] {
            let filtered = Account {
                enabled_admin: enabled_admin_group(attributes),
                ..regular()
            };
            assert!(filtered.shell_allowed());
        }
        for account in [
            Account {
                service: true,
                ..regular()
            },
            Account {
                session: 0,
                ..regular()
            },
            Account {
                session: u32::MAX,
                ..regular()
            },
        ] {
            assert!(!account.user_session());
            assert!(!account.shell_allowed());
        }
        for account in [
            Account {
                elevated: true,
                ..regular()
            },
            Account {
                enabled_admin: enabled_admin_group(enabled),
                ..regular()
            },
        ] {
            assert!(account.user_session());
            assert!(!account.shell_allowed());
        }
    }

    #[test]
    fn shell_is_in_its_job_and_failed_assignment_terminates_the_child() -> io::Result<()> {
        let command = super::super::command()?;
        let (master, mut output, _input) = Console::open(PtySize::default())?;
        let drain = std::thread::spawn(move || io::copy(&mut output, &mut io::sink()));
        let process = Process::start(master, &command)?;
        let mut member = 0;
        // SAFETY: These are live handles and member is a writable BOOL.
        assert_ne!(
            unsafe {
                IsProcessInJob(
                    process.child.as_raw_handle(),
                    process.job.as_raw_handle(),
                    &mut member,
                )
            },
            0
        );
        assert_ne!(member, 0);
        let child = process.child.try_clone()?;
        drop(process);
        // SAFETY: The duplicate is still owned after dropping the job.
        assert_eq!(
            unsafe { WaitForSingleObject(child.as_raw_handle(), 3000) },
            WAIT_OBJECT_0
        );
        let _ = drain.join();

        let (master, mut output, _input) = Console::open(PtySize::default())?;
        let drain = std::thread::spawn(move || io::copy(&mut output, &mut io::sink()));
        let suspended = master.spawn_suspended(&command)?;
        let child = suspended.child.try_clone()?;
        // A process handle is not a job, so assignment must fail before resume.
        assert!(suspended.resume_in(&child).is_err());
        // SAFETY: The duplicated child handle remains live.
        assert_eq!(
            unsafe { WaitForSingleObject(child.as_raw_handle(), 3000) },
            WAIT_OBJECT_0
        );
        drop(master);
        let _ = drain.join();
        Ok(())
    }

    #[tokio::test]
    async fn command_output_returns_through_conpty_when_agent_stdio_is_redirected()
    -> Result<(), Box<dyn std::error::Error + Send + Sync>> {
        if !ordinary_user() {
            return Ok(());
        }
        use super::super::{Pty, Size};
        let mut pty = Pty::start(Size { cols: 80, rows: 24 })?;
        // cmd removes the caret. The echoed keystrokes alone cannot satisfy the check.
        pty.input.send(b"echo Twin^sillConPTY\r".to_vec()).await?;
        let expected = b"TwinsillConPTY";
        tokio::time::timeout(std::time::Duration::from_secs(5), async {
            let mut output = Vec::new();
            while let Some(bytes) = pty.output.recv().await {
                output.extend_from_slice(&bytes);
                if output.windows(expected.len()).any(|part| part == expected) {
                    return;
                }
            }
            panic!("ConPTY closed before returning the command output");
        })
        .await?;
        Ok(())
    }
}
