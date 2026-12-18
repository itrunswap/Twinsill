//! All names have already been validated as single path components.
use std::io;

use cap_std::fs::Dir;

#[cfg(windows)]
pub(crate) fn rename(parent: &Dir, from: &str, to: &str, replace: bool) -> io::Result<()> {
    let handle = parent.try_clone()?.into_std_file();
    let path = winx::file::get_file_path(&handle)?;
    nexdesk_platform::move_file(&path.join(from), &path.join(to), replace)
}

#[cfg(not(windows))]
pub(crate) fn rename(parent: &Dir, from: &str, to: &str, replace: bool) -> io::Result<()> {
    if replace {
        return parent.rename(from, parent, to);
    }
    #[cfg(any(target_os = "linux", target_os = "android", target_vendor = "apple"))]
    {
        use rustix::fs::{RenameFlags, renameat_with};
        match renameat_with(parent, from, parent, to, RenameFlags::NOREPLACE) {
            Ok(()) => return Ok(()),
            Err(
                rustix::io::Errno::NOSYS | rustix::io::Errno::OPNOTSUPP | rustix::io::Errno::INVAL,
            ) => {}
            Err(err) => return Err(err.into()),
        }
    }
    // Only regular files have a safe fallback when exclusive rename is absent.
    if !crate::root::regular(&parent.symlink_metadata(from)?) {
        return Err(io::ErrorKind::Unsupported.into());
    }
    parent.hard_link(from, parent, to)?;
    parent.remove_file(from)
}

fn unavailable(error: &io::Error) -> bool {
    matches!(
        error.kind(),
        io::ErrorKind::Unsupported
            | io::ErrorKind::PermissionDenied
            | io::ErrorKind::CrossesDevices
    ) || cfg!(windows) && matches!(error.raw_os_error(), Some(1 | 50))
}

/// True when the source name has already been consumed.
pub(crate) fn exclusive(
    parent: &Dir,
    from: &str,
    to: &str,
    link: io::Result<()>,
) -> io::Result<bool> {
    match link {
        Ok(()) => return Ok(false),
        Err(e) if unavailable(&e) => {}
        Err(e) => return Err(e),
    }
    match rename(parent, from, to, false) {
        Ok(()) => Ok(true),
        #[cfg(not(windows))]
        Err(e) if unavailable(&e) => copy_exclusive(parent, from, to).map(|()| false),
        Err(e) => Err(e),
    }
}

// A placeholder followed by ordinary rename could overwrite a concurrent
// replacement. Write through the exclusive handle instead on legacy mounts.
#[cfg(not(windows))]
fn copy_exclusive(parent: &Dir, from: &str, to: &str) -> io::Result<()> {
    use cap_fs_ext::{FollowSymlinks, OpenOptionsFollowExt};
    use cap_std::fs::OpenOptions;
    let mut input = parent.open_with(
        from,
        OpenOptions::new().read(true).follow(FollowSymlinks::No),
    )?;
    let meta = input.metadata()?;
    if !crate::root::regular(&meta) {
        return Err(io::ErrorKind::InvalidData.into());
    }
    let mut output = parent.open_with(
        to,
        OpenOptions::new()
            .write(true)
            .create_new(true)
            .follow(FollowSymlinks::No),
    )?;
    let id = crate::root::file_identity(&output.metadata()?);
    let written = io::copy(&mut input, &mut output).and_then(|n| {
        if n != meta.len() {
            return Err(io::ErrorKind::UnexpectedEof.into());
        }
        output.sync_all()
    });
    if !parent
        .symlink_metadata(to)
        .is_ok_and(|m| crate::root::file_identity(&m) == id)
    {
        return Err(io::ErrorKind::AlreadyExists.into());
    }
    if written.is_err() {
        let _ = parent.remove_file(to);
    }
    written
}
