use std::io;

use portable_pty::{Child, CommandBuilder};

pub(super) fn ordinary_user() -> bool {
    // SAFETY: These calls only read the current process credentials.
    unsafe {
        let user = libc::getuid();
        user != 0 && libc::geteuid() == user && libc::getegid() == libc::getgid()
    }
}

pub(super) fn command() -> io::Result<CommandBuilder> {
    let mut command = CommandBuilder::new("/bin/sh");
    // Commands remain interactive without enabling shell job control.
    command.arg("-i");
    command.arg("+m");
    Ok(command)
}

pub(super) struct ProcessScope(libc::pid_t);

impl ProcessScope {
    pub(super) fn new(child: &dyn Child) -> io::Result<Self> {
        let pid = child
            .process_id()
            .and_then(|id| libc::pid_t::try_from(id).ok())
            .filter(|id| *id > 1)
            .ok_or_else(|| io::Error::other("PTY process ID is unavailable"))?;
        // SAFETY: Query only. portable-pty gives its child a separate session.
        if unsafe { libc::getsid(pid) } != pid {
            return Err(io::Error::other("PTY session was not isolated"));
        }
        Ok(Self(pid))
    }

    pub(super) fn terminate(&self) {
        // Check ancestry before the leader exits and its children are reparented.
        #[cfg(target_os = "linux")]
        terminate_descendants(self.0);
        // Stop the session leader and its group while the PID still belongs to our child.
        // SAFETY: The scope was checked at creation and cannot be the local agent's group.
        unsafe { libc::kill(-self.0, libc::SIGKILL) };
        for pid in process_ids() {
            // SAFETY: Signal only processes in the PTY's isolated session.
            unsafe {
                if pid > 1 && libc::getsid(pid) == self.0 {
                    libc::kill(pid, libc::SIGKILL);
                }
            }
        }
    }

    pub(super) fn has_exited(&self) -> bool {
        // SAFETY: The information buffer is exclusively owned by this call.
        // WNOWAIT leaves the child unreaped until the scope has been cleaned up.
        unsafe {
            let mut info: libc::siginfo_t = std::mem::zeroed();
            libc::waitid(
                libc::P_PID,
                self.0 as libc::id_t,
                &mut info,
                libc::WEXITED | libc::WNOHANG | libc::WNOWAIT,
            ) == 0
                && info.si_pid() == self.0
        }
    }
}

#[cfg(target_os = "linux")]
fn parent_pid(pid: libc::pid_t) -> Option<libc::pid_t> {
    let status = std::fs::read(format!("/proc/{pid}/status")).ok()?;
    let field = status
        .split(|b| *b == b'\n')
        .find_map(|line| line.strip_prefix(b"PPid:"))?;
    std::str::from_utf8(field).ok()?.trim().parse().ok()
}

#[cfg(target_os = "linux")]
fn terminate_descendants(leader: libc::pid_t) {
    use std::{
        collections::HashMap,
        os::fd::{AsRawFd, FromRawFd, OwnedFd},
    };

    // A process-wide subreaper would also adopt unrelated children of the
    // agent. Pin only this PTY's live descendants, including new sessions.
    let mut children = HashMap::<_, Vec<_>>::new();
    for pid in process_ids() {
        if pid > 1
            && let Some(parent) = parent_pid(pid)
        {
            children.entry(parent).or_default().push(pid);
        }
    }
    let mut pending = vec![leader];
    let mut pinned = Vec::new();
    while let Some(parent) = pending.pop() {
        for pid in children.remove(&parent).unwrap_or_default() {
            // SAFETY: pidfd_open only takes a PID and flags. On older kernels
            // the ordinary session/group cleanup below still applies.
            let fd = unsafe { libc::syscall(libc::SYS_pidfd_open, pid, 0) };
            if fd < 0 {
                continue;
            }
            // SAFETY: A successful pidfd_open returns one newly owned fd.
            let fd = unsafe { OwnedFd::from_raw_fd(fd as i32) };
            if parent_pid(pid) == Some(parent) {
                pending.push(pid);
                pinned.push(fd);
            }
        }
    }
    // Children first. A recycled PID cannot retarget a signal sent via pidfd.
    for fd in pinned.iter().rev() {
        // SAFETY: The descriptor is pinned and a null siginfo requests default delivery.
        unsafe {
            libc::syscall(
                libc::SYS_pidfd_send_signal,
                fd.as_raw_fd(),
                libc::SIGKILL,
                std::ptr::null::<libc::siginfo_t>(),
                0,
            );
        }
    }
}

#[cfg(all(test, target_os = "linux"))]
#[test]
fn linux_finds_a_child_that_started_a_new_session() -> io::Result<()> {
    use std::{os::unix::process::CommandExt, process::Command};
    let mut command = Command::new("/bin/sleep");
    command.arg("10");
    // SAFETY: Only the async-signal-safe setsid call runs between fork and exec.
    unsafe {
        command.pre_exec(|| {
            if libc::setsid() < 0 {
                Err(io::Error::last_os_error())
            } else {
                Ok(())
            }
        });
    }
    let mut child = command.spawn()?;
    let parent = parent_pid(child.id() as libc::pid_t);
    let _ = child.kill();
    child.wait()?;
    assert_eq!(parent, Some(std::process::id() as libc::pid_t));
    Ok(())
}

#[cfg(target_os = "linux")]
fn process_ids() -> Vec<libc::pid_t> {
    std::fs::read_dir("/proc")
        .into_iter()
        .flatten()
        .flatten()
        .filter_map(|entry| entry.file_name().to_str()?.parse().ok())
        .collect()
}

#[cfg(target_os = "macos")]
fn process_ids() -> Vec<libc::pid_t> {
    const ALL_PROCESSES: u32 = 1;
    // SAFETY: libproc reports the buffer size in bytes for a null output pointer.
    let estimate = unsafe { libc::proc_listpids(ALL_PROCESSES, 0, std::ptr::null_mut(), 0) };
    if estimate <= 0 || estimate > 4 * 1024 * 1024 {
        return Vec::new();
    }
    let count = (estimate as usize).div_ceil(size_of::<libc::pid_t>()) + 256;
    let mut pids = vec![0; count];
    // SAFETY: pids contains count initialized entries and the byte bound is representable.
    let bytes = unsafe {
        libc::proc_listpids(
            ALL_PROCESSES,
            0,
            pids.as_mut_ptr().cast(),
            (count * size_of::<libc::pid_t>()) as i32,
        )
    };
    pids.truncate((bytes.max(0) as usize) / size_of::<libc::pid_t>());
    pids
}
