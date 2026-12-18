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
    Foundation::WAIT_TIMEOUT,
    Security::{GetTokenInformation, TOKEN_ELEVATION, TOKEN_QUERY, TokenElevation},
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
        Threading::{
            CREATE_SUSPENDED, CREATE_UNICODE_ENVIRONMENT, CreateProcessW,
            DeleteProcThreadAttributeList, EXTENDED_STARTUPINFO_PRESENT, GetCurrentProcess,
            InitializeProcThreadAttributeList, OpenProcessToken,
            PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE, PROCESS_INFORMATION, ResumeThread, STARTUPINFOEXW,
            TerminateProcess, UpdateProcThreadAttribute, WaitForSingleObject,
        },
    },
};

pub(super) fn ordinary_user() -> bool {
    let mut token = ptr::null_mut();
    // SAFETY: The output points to a writable HANDLE and success transfers ownership.
    if unsafe { OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &mut token) } == 0 {
        return false;
    }
    let token = unsafe { OwnedHandle::from_raw_handle(token) };
    let mut elevation = TOKEN_ELEVATION::default();
    let mut written = 0;
    // SAFETY: The buffer and size correspond to TOKEN_ELEVATION for this token query.
    let ok = unsafe {
        GetTokenInformation(
            token.as_raw_handle(),
            TokenElevation,
            (&mut elevation as *mut TOKEN_ELEVATION).cast(),
            size_of::<TOKEN_ELEVATION>() as u32,
            &mut written,
        )
    };
    ok != 0 && elevation.TokenIsElevated == 0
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
}
