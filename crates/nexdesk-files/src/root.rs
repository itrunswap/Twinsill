use std::{
    cmp::Reverse,
    collections::{BTreeMap, BinaryHeap},
    io,
    path::{Component, Path, PathBuf},
    sync::OnceLock,
    time::UNIX_EPOCH,
};

use cap_fs_ext::{DirExt, FollowSymlinks, OpenOptionsFollowExt, OpenOptionsSyncExt};
#[cfg(windows)]
use cap_std::fs::MetadataExt;
use cap_std::{
    ambient_authority,
    fs::{Dir, File, Metadata, OpenOptions},
};
use ring::rand::{SecureRandom, SystemRandom};
use serde::{Deserialize, Serialize};

use crate::{Conflict, FileAccessScope, FileError, MAX_ITEMS};

const PAGE_SIZE: usize = 64;
// Leave room within the 16 KiB control packet for the reply and wire envelope.
const PAGE_JSON_LIMIT: usize = 12 * 1024;
const MAX_DEPTH: usize = 32;
const MAX_PATH_BYTES: usize = 960;
const INBOX_FOLDER: &str = "Twinsill";
pub const MAX_DIRECTORY_ENTRIES: usize = 200_000;

#[derive(Clone, Debug, Default, Deserialize, Eq, PartialEq, Serialize)]
#[serde(transparent)]
pub struct RelativePath(pub Vec<String>);

impl RelativePath {
    pub const MAX_CLIPBOARD_ITEMS: usize = 32;

    /// Both peers validate clipboard metadata before offering a transfer.
    pub fn validate_clipboard_items(&self, items: &[String]) -> Result<(), FileError> {
        if items.is_empty() {
            return Err(FileError::Invalid);
        }
        if items.len() > Self::MAX_CLIPBOARD_ITEMS {
            return Err(FileError::Limit);
        }
        self.validate()?;
        for (index, name) in items.iter().enumerate() {
            self.child(name.clone())?;
            if items[..index].contains(name) {
                return Err(FileError::Invalid);
            }
        }
        if json_len(&(self, items), &mut Vec::new())? > PAGE_JSON_LIMIT {
            return Err(FileError::Limit);
        }
        Ok(())
    }

    pub fn child(&self, name: String) -> Result<Self, FileError> {
        let mut path = self.clone();
        path.0.push(name);
        path.validate()?;
        Ok(path)
    }

    pub fn validate(&self) -> Result<(), FileError> {
        if self.0.len() > MAX_DEPTH
            || self.0.iter().map(|name| name.len() + 1).sum::<usize>() > MAX_PATH_BYTES
            || self.0.iter().any(|name| !valid_name(name))
        {
            return Err(FileError::Invalid);
        }
        Ok(())
    }
}

fn valid_name(name: &str) -> bool {
    if name.is_empty()
        || name.len() > 255
        || name.ends_with([' ', '.'])
        || name
            .chars()
            .any(|c| c.is_control() || "<>:\"/\\|?*".contains(c))
    {
        return false;
    }
    let lower = name.to_ascii_lowercase();
    let stem = lower.split('.').next().unwrap_or_default().trim_end();
    if lower.starts_with(".nexdesk-")
        || matches!(stem, "con" | "prn" | "aux" | "nul" | "conin$" | "conout$")
    {
        return false;
    }
    !["com", "lpt"].into_iter().any(|prefix| {
        stem.strip_prefix(prefix).is_some_and(|suffix| {
            matches!(
                suffix,
                "1" | "2" | "3" | "4" | "5" | "6" | "7" | "8" | "9" | "¹" | "²" | "³"
            )
        })
    })
}

#[derive(Clone, Copy, Debug, Deserialize, Eq, PartialEq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum EntryKind {
    File,
    Directory,
}

#[derive(Clone, Debug, Deserialize, Serialize)]
pub struct Entry {
    pub name: String,
    pub kind: EntryKind,
    pub size: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub modified_secs: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub label: Option<String>,
}

impl Entry {
    fn from_metadata(name: String, meta: &Metadata) -> Self {
        Self {
            name,
            kind: if meta.is_dir() {
                EntryKind::Directory
            } else {
                EntryKind::File
            },
            size: meta.len(),
            modified_secs: meta.modified().ok().and_then(|time| {
                time.into_std()
                    .duration_since(UNIX_EPOCH)
                    .ok()
                    .map(|elapsed| elapsed.as_secs())
            }),
            label: None,
        }
    }
}

#[derive(Debug, Deserialize, Serialize)]
pub struct Page {
    pub entries: Vec<Entry>,
    pub next: Option<String>,
    /// The first page accounts for the whole directory, without disclosing names.
    #[serde(default, skip_serializing_if = "is_zero")]
    pub omitted: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub scope: Option<FileAccessScope>,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub management: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub default_upload: Option<RelativePath>,
    /// Display hints on an authorized virtual root page only. The keys, never
    /// the absolute paths, are the first segment of subsequent file requests.
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub mount_paths: BTreeMap<String, String>,
}

fn is_zero(value: &u64) -> bool {
    *value == 0
}

impl Page {
    fn bounded(
        candidates: impl Iterator<Item = Entry>,
        scope: Option<FileAccessScope>,
        default_upload: Option<RelativePath>,
        omitted: u64,
    ) -> Result<Self, FileError> {
        let mut page = Self {
            entries: Vec::with_capacity(PAGE_SIZE),
            next: None,
            omitted,
            scope,
            management: true,
            default_upload,
            mount_paths: BTreeMap::new(),
        };
        let mut scratch = Vec::new();
        let mut bytes = json_len(&page, &mut scratch)?;
        let mut candidates = candidates.peekable();
        while let Some(entry) = candidates.next() {
            let entry_bytes =
                json_len(&entry, &mut scratch)? + usize::from(!page.entries.is_empty());
            // If another entry is omitted, this name replaces the null cursor.
            let cursor_bytes = if candidates.peek().is_some() {
                json_len(&entry.name, &mut scratch)?.saturating_sub(b"null".len())
            } else {
                0
            };
            if page.entries.len() == PAGE_SIZE
                || bytes + entry_bytes + cursor_bytes > PAGE_JSON_LIMIT
            {
                let last = page.entries.last().ok_or(FileError::Limit)?;
                page.next = Some(last.name.clone());
                break;
            }
            bytes += entry_bytes;
            page.entries.push(entry);
        }
        Ok(page)
    }
}

fn json_len(value: &impl Serialize, scratch: &mut Vec<u8>) -> Result<usize, FileError> {
    scratch.clear();
    serde_json::to_writer(&mut *scratch, value).map_err(|_| FileError::Io)?;
    Ok(scratch.len())
}

struct Mount {
    label: String,
    path: PathBuf,
    volume: Dir,
    shortcut: Option<Shortcut>,
}

struct Shortcut {
    segments: Vec<String>,
    directory: OnceLock<Dir>,
}

impl Mount {
    // Opening even an empty protected directory can request macOS consent.
    // Resolve only the selected mount, always relative to the pinned volume.
    fn directory(&self) -> Result<&Dir, FileError> {
        let Some(shortcut) = &self.shortcut else {
            return Ok(&self.volume);
        };
        if let Some(directory) = shortcut.directory.get() {
            return Ok(directory);
        }
        let mut directory = self.volume.try_clone()?;
        for name in &shortcut.segments {
            directory = open_child(&directory, name)?;
        }
        // Concurrent opens share the first successful handle. Failures are retryable.
        Ok(shortcut.directory.get_or_init(|| directory))
    }

    fn entry(&self, name: &str) -> Entry {
        Entry {
            name: name.to_owned(),
            kind: EntryKind::Directory,
            size: 0,
            modified_secs: None,
            label: Some(self.label.clone()),
        }
    }
}

enum Scope {
    Shared { path: PathBuf, directory: Dir },
    System(BTreeMap<String, Mount>),
}

/// The host builds the roots. All remote path resolution uses pinned directory handles.
pub struct Root(Scope);

// Only the configured root may have another spelling. Never follow the
// clipboard's absolute path or rely on case folding to grant access. Open a
// candidate relative to the trusted common ancestor, rejecting redirects, and
// require its handle to identify the same directory as the original root.
fn clipboard_suffix<'a, 'b>(
    absolute: &'a Path,
    base: &Path,
    pinned: impl FnOnce() -> Option<&'b Dir>,
) -> Option<&'a Path> {
    if let Ok(rest) = absolute.strip_prefix(base) {
        return Some(rest);
    }
    let mut actual = absolute.components();
    let mut common = PathBuf::new();
    let mut variant = Vec::new();
    for configured in base.components() {
        let candidate = actual.next()?;
        if variant.is_empty() && configured == candidate {
            common.push(configured);
            continue;
        }
        let (Component::Normal(left), Component::Normal(right)) = (configured, candidate) else {
            return None;
        };
        let right = right.to_str()?;
        if !valid_name(right) || left.to_str()?.to_lowercase() != right.to_lowercase() {
            return None;
        }
        variant.push(right);
    }
    let mut directory = Dir::open_ambient_dir(common, ambient_authority()).ok()?;
    for name in variant {
        directory = open_child(&directory, name).ok()?;
    }
    (file_identity(&directory.dir_metadata().ok()?)
        == file_identity(&pinned()?.dir_metadata().ok()?))
    .then_some(actual.as_path())
}

impl Root {
    /// Only local trust records use this binding. A replacement at the same
    /// path must be approved separately, including across host restarts.
    pub fn shared_identity(&self, expected: &Path) -> Result<String, FileError> {
        let Scope::Shared { path, directory } = &self.0 else {
            return Err(FileError::Invalid);
        };
        if path != expected || !self.shared_path_is_current() {
            return Err(FileError::Denied);
        }
        let (device, file) = file_identity(&directory.dir_metadata()?);
        Ok(format!("{device:x}:{file:x}"))
    }

    /// A session continues to operate on pinned handles, never on the newly
    /// opened path. Fail closed if the approved folder disappeared or moved.
    pub fn shared_path_is_current(&self) -> bool {
        let Scope::Shared { path, directory } = &self.0 else {
            return true;
        };
        let Ok(pinned) = directory.dir_metadata() else {
            return false;
        };
        pin_inbox_folder(path, false)
            .and_then(|current| current.dir_metadata().map_err(FileError::from))
            .is_ok_and(|current| file_identity(&current) == file_identity(&pinned))
    }

    /// Map an OS clipboard selection to a name under this session's pinned
    /// root. Only the final relative name is used for file operations.
    pub fn clipboard_path(&self, absolute: &Path) -> Result<RelativePath, FileError> {
        if !absolute.is_absolute() {
            return Err(FileError::Invalid);
        }
        let (mut path, rest) = match &self.0 {
            Scope::Shared { path, directory } => (
                RelativePath::default(),
                clipboard_suffix(absolute, path, || Some(directory)).ok_or(FileError::Denied)?,
            ),
            Scope::System(mounts) => {
                // Prefer the closest existing shortcut to exposing parent
                // names through the volume alias.
                let (id, _, rest) = mounts
                    .iter()
                    .filter_map(|(id, mount)| {
                        let rest =
                            clipboard_suffix(absolute, &mount.path, || mount.directory().ok())?;
                        Some((id, mount.path.components().count(), rest))
                    })
                    .max_by_key(|(_, depth, _)| *depth)
                    .ok_or(FileError::Denied)?;
                (RelativePath(vec![id.clone()]), rest)
            }
        };
        if rest.as_os_str().is_empty() {
            return Err(FileError::Denied);
        }
        for part in rest.components() {
            let Component::Normal(name) = part else {
                return Err(FileError::Invalid);
            };
            path.0
                .push(name.to_str().ok_or(FileError::Invalid)?.to_owned());
            path.validate()?;
        }
        // stat traverses pinned handles without following symlinks, junctions
        // or reparse points and rejects non-regular and hard-linked files.
        self.stat(&path)?;
        Ok(path)
    }

    pub fn open(path: &Path) -> Result<Self, FileError> {
        // Open the final component without following it. Metadata on an
        // already resolved target cannot tell us that the root was a link.
        let directory = pin_inbox_folder(path, false)?;
        Ok(Self(Scope::Shared {
            path: path.to_owned(),
            directory,
        }))
    }

    /// Pin the receiving location only after the user has chosen to receive.
    /// Never create or fall back from a missing explicitly configured directory.
    pub fn open_inbox(configured: &str) -> Result<Self, FileError> {
        if configured.is_empty() {
            return Self::open_default_inbox(None);
        }
        let path = Path::new(configured);
        Self::writable_inbox(path.to_owned(), pin_inbox_folder(path, false)?)
    }

    /// A local download may supply the path shown for confirmation. Do not
    /// write elsewhere if the OS download folder changed in the meantime.
    pub fn open_default_inbox(expected: Option<&Path>) -> Result<Self, FileError> {
        // On Windows UserDirs verifies the path, which loses the configured
        // destination when a redirected drive is offline. Fail closed instead.
        #[cfg(windows)]
        let downloads = nexdesk_platform::downloads_directory();
        #[cfg(not(windows))]
        let downloads = directories::UserDirs::new().map(|user| {
            user.download_dir()
                .map_or_else(|| user.home_dir().join("Downloads"), Path::to_owned)
        });
        Self::inbox_under(downloads.as_deref(), expected)
    }

    fn inbox_under(downloads: Option<&Path>, expected: Option<&Path>) -> Result<Self, FileError> {
        let downloads = downloads.ok_or(FileError::ChooseDirectory)?;
        let path = downloads.join(INBOX_FOLDER);
        if expected.is_some_and(|selected| selected != path) {
            return Err(FileError::Changed);
        }
        let parent = pin_inbox_folder(downloads, true)?;
        let directory = inbox_child(&parent, INBOX_FOLDER, true)?;
        Self::writable_inbox(path, directory)
    }

    fn writable_inbox(path: PathBuf, directory: Dir) -> Result<Self, FileError> {
        // Read-only flags do not account for ACLs, macOS privacy or network
        // shares. Exercise the same exclusive creation needed by staging.
        let mut nonce = [0; 16];
        SystemRandom::new()
            .fill(&mut nonce)
            .map_err(|_| FileError::Io)?;
        let probe = format!(".nexdesk-{:032x}.probe", u128::from_le_bytes(nonce));
        let mut options = OpenOptions::new();
        options
            .write(true)
            .create_new(true)
            .follow(FollowSymlinks::No);
        drop(directory.open_with(&probe, &options)?);
        directory.remove_file(&probe)?;
        Ok(Self(Scope::Shared { path, directory }))
    }

    /// Only pass volumes discovered locally by the host, never paths from the wire.
    pub fn full_system(volumes: Vec<PathBuf>) -> Result<Self, FileError> {
        let user = directories::UserDirs::new();
        let shortcuts = user.iter().flat_map(|user| {
            [
                ("home", "主目录", Some(user.home_dir())),
                ("desktop", "桌面", user.desktop_dir()),
                ("downloads", "下载", user.download_dir()),
                ("documents", "文档", user.document_dir()),
                ("pictures", "图片", user.picture_dir()),
                ("videos", "视频", user.video_dir()),
                ("music", "音乐", user.audio_dir()),
            ]
        });
        Self::full_system_with_shortcuts(volumes, shortcuts)
    }

    fn full_system_with_shortcuts<'a>(
        volumes: Vec<PathBuf>,
        shortcuts: impl IntoIterator<Item = (&'static str, &'static str, Option<&'a Path>)>,
    ) -> Result<Self, FileError> {
        let mut mounts = BTreeMap::new();
        let mut roots = Vec::new();
        for path in volumes {
            let label = path.to_str().ok_or(FileError::Invalid)?.to_owned();
            #[cfg(windows)]
            let id = format!("drive-{}", label.chars().next().ok_or(FileError::Invalid)?);
            #[cfg(not(windows))]
            let id = "filesystem".to_owned();
            if let Ok(directory) = Dir::open_ambient_dir(&path, ambient_authority())
                && let Ok(metadata) = directory.dir_metadata()
                && !redirected(&metadata)
                && let Ok(shortcuts) = directory.try_clone()
            {
                roots.push((path.clone(), shortcuts));
                mounts.insert(
                    id,
                    Mount {
                        label,
                        path,
                        volume: directory,
                        shortcut: None,
                    },
                );
            }
        }
        if mounts.is_empty() {
            return Err(FileError::Denied);
        }
        for (id, label, path) in shortcuts {
            if let Some(path) = path
                && let Some((volume, segments)) = roots.iter().find_map(|(volume, root)| {
                    let relative = path.strip_prefix(volume).ok()?;
                    let mut segments = Vec::new();
                    for part in relative.components() {
                        let Component::Normal(name) = part else {
                            return None;
                        };
                        let name = name.to_str().filter(|name| valid_name(name))?;
                        segments.push(name.to_owned());
                    }
                    Some((root.try_clone().ok()?, segments))
                })
            {
                mounts.insert(
                    id.to_owned(),
                    Mount {
                        label: label.into(),
                        path: path.to_owned(),
                        volume,
                        shortcut: Some(Shortcut {
                            segments,
                            directory: OnceLock::new(),
                        }),
                    },
                );
            }
        }
        Ok(Self(Scope::System(mounts)))
    }

    /// Display only. File operations always use the pinned directory handles.
    pub fn display_path(&self, path: &RelativePath) -> String {
        if path.validate().is_err() {
            return String::new();
        }
        self.display_parts(&path.0)
    }

    pub fn display_parent(&self, path: &RelativePath) -> String {
        if path.validate().is_err() {
            return String::new();
        }
        self.display_parts(path.0.split_last().map_or(&[], |(_, parent)| parent))
    }

    fn display_parts(&self, parts: &[String]) -> String {
        let (root, names) = match &self.0 {
            Scope::Shared { path, .. } => (path, parts),
            Scope::System(mounts) => {
                let Some((id, names)) = parts.split_first() else {
                    return String::new();
                };
                let Some(mount) = mounts.get(id) else {
                    return String::new();
                };
                (&mount.path, names)
            }
        };
        let mut path = root.clone();
        path.extend(names);
        let path = path.to_string_lossy();
        #[cfg(windows)]
        return path.replace('/', "\\");
        #[cfg(not(windows))]
        path.into_owned()
    }

    /// Look up one selected entry without scanning its siblings. Mount IDs
    /// use the same host-provided names as the virtual root listing.
    pub fn selection_identity(&self, path: &RelativePath) -> Result<(u64, u64), FileError> {
        let (parent, name) = self.parent(path)?;
        Ok(file_identity(&item_metadata(&parent, name)?))
    }

    /// Look up a single file or directory without exposing sibling entries.
    pub fn stat(&self, path: &RelativePath) -> Result<Entry, FileError> {
        if let (Scope::System(mounts), [id]) = (&self.0, path.0.as_slice()) {
            path.validate()?;
            return Ok(mounts.get(id).ok_or(FileError::Missing)?.entry(id));
        }
        let (parent, name) = self.parent(path)?;
        let meta = item_metadata(&parent, name)?;
        #[cfg(windows)]
        require_listed_name(&parent, name, &|| false)?;
        Ok(Entry::from_metadata(name.to_owned(), &meta))
    }

    pub fn page(&self, path: &RelativePath, after: Option<&str>) -> Result<Page, FileError> {
        if after.is_some_and(|name| !valid_name(name)) {
            return Err(FileError::Invalid);
        }
        path.validate()?;
        let scope = match &self.0 {
            Scope::Shared { .. } => None,
            Scope::System(mounts) if path.0.is_empty() => {
                let entries = mounts
                    .iter()
                    .filter(|(name, _)| after.is_none_or(|cursor| name.as_str() > cursor))
                    .take(PAGE_SIZE + 1)
                    .map(|(name, mount)| mount.entry(name));
                let mut page = Page::bounded(
                    entries,
                    Some(FileAccessScope::FullSystem),
                    ["downloads", "home"]
                        .into_iter()
                        .find(|id| mounts.contains_key(*id))
                        .map(|id| RelativePath(vec![id.into()])),
                    0,
                )?;
                // Keep the listing and its cursor usable even for unusually long
                // paths. Clients without a hint can still navigate by mount ID.
                let mut scratch = Vec::new();
                let mut bytes = json_len(&page, &mut scratch)?;
                for entry in &page.entries {
                    let path = &mounts[&entry.name].path;
                    let Some(value) = path.to_str().filter(|_| path.is_absolute()) else {
                        continue;
                    };
                    let extra = if page.mount_paths.is_empty() {
                        br#","mount_paths":{}"#.len()
                    } else {
                        1 // comma
                    } + json_len(&entry.name, &mut scratch)?
                        + 1
                        + json_len(&value, &mut scratch)?;
                    if bytes + extra <= PAGE_JSON_LIMIT {
                        page.mount_paths
                            .insert(entry.name.clone(), value.to_owned());
                        bytes += extra;
                    }
                }
                return Ok(page);
            }
            Scope::System(_) => Some(FileAccessScope::FullSystem),
        };
        let directory = self.directory(&path.0)?;
        let mut names = Vec::new();
        let count = u64::from(after.is_none());
        let mut omitted = 0;
        for (index, item) in directory.entries()?.enumerate() {
            if index >= MAX_DIRECTORY_ENTRIES {
                return Err(FileError::Limit);
            }
            let item = item?;
            let Ok(name) = item.file_name().into_string() else {
                omitted += count;
                continue;
            };
            if !valid_name(&name) {
                if !name.to_ascii_lowercase().starts_with(".nexdesk-") {
                    omitted += count;
                }
                continue;
            }
            if after.is_none_or(|cursor| name.as_str() > cursor) {
                names.push(Reverse(name));
            }
        }
        // Name ordering needs no stat calls. Resolve only the visible entries
        // and one lookahead, including inaccessible entries in their own page.
        let mut names = BinaryHeap::from(names);
        let mut candidates = Vec::with_capacity(PAGE_SIZE + 1);
        let mut inaccessible = Vec::new();
        while let Some(Reverse(name)) = names.pop() {
            match item_metadata(&directory, &name) {
                Ok(meta) => candidates.push(Entry::from_metadata(name, &meta)),
                Err(FileError::Missing) => continue,
                Err(_) => inaccessible.push(name),
            }
            if candidates.len() > PAGE_SIZE {
                break;
            }
        }
        let mut page = Page::bounded(
            candidates.into_iter(),
            scope,
            None,
            omitted + inaccessible.len() as u64,
        )?;
        if let Some(cursor) = &page.next {
            page.omitted = omitted + inaccessible.partition_point(|name| name <= cursor) as u64;
        }
        Ok(page)
    }

    pub fn create_directory(
        &self,
        path: &RelativePath,
        conflict: Conflict,
    ) -> Result<Option<String>, FileError> {
        let (parent, basename) = self.parent(path)?;
        Self::create_directory_in(&parent, basename, conflict)
    }

    pub(crate) fn create_directory_in(
        parent: &Dir,
        basename: &str,
        conflict: Conflict,
    ) -> Result<Option<String>, FileError> {
        for index in 1..=256 {
            let name = collision_name(basename, index, false)?;
            match parent.create_dir(&name) {
                Ok(()) => return Ok(Some(name)),
                Err(error) if error.kind() == io::ErrorKind::AlreadyExists => match conflict {
                    Conflict::KeepBoth => {}
                    Conflict::Skip => return Ok(None),
                    Conflict::Replace => {
                        open_child(parent, &name)?;
                        return Ok(Some(name));
                    }
                },
                Err(error) => return Err(error.into()),
            }
        }
        Err(FileError::Conflict)
    }

    pub(crate) fn source(
        &self,
        path: &RelativePath,
        canceled: &impl Fn() -> bool,
    ) -> Result<File, FileError> {
        let (parent, name) = self.parent(path)?;
        if canceled() {
            return Err(FileError::Canceled);
        }
        if !regular(&parent.symlink_metadata(name)?) {
            return Err(FileError::Denied);
        }
        #[cfg(windows)]
        require_listed_name(&parent, name, canceled)?;
        let mut options = OpenOptions::new();
        options.read(true).follow(FollowSymlinks::No).nonblock(true);
        let file = parent.open_with(name, &options)?;
        if !regular(&file.metadata()?) {
            return Err(FileError::Denied);
        }
        Ok(file)
    }

    pub fn rename(
        &self,
        from: &RelativePath,
        to: &RelativePath,
        directory_allowed: bool,
        canceled: impl Fn() -> bool,
    ) -> Result<(), FileError> {
        to.validate()?;
        let (parent, source) = self.parent(from)?;
        let (destination, ancestors) = to.0.split_last().ok_or(FileError::Invalid)?;
        if ancestors != &from.0[..from.0.len() - 1] {
            return Err(FileError::Invalid);
        }
        let metadata = item_metadata(&parent, source)?;
        #[cfg(windows)]
        require_listed_name(&parent, source, &canceled)?;
        if metadata.is_dir() && !directory_allowed {
            return Err(FileError::Busy);
        }
        if source == destination {
            return Ok(());
        }
        if canceled() {
            return Err(FileError::Canceled);
        }
        if let Err(err) = crate::publish::rename(&parent, source, destination, false) {
            // Case-insensitive APFS can reject a case-only change with EEXIST.
            // Never retry a collision with another file or a hard-link alias.
            if err.kind() == io::ErrorKind::AlreadyExists
                && source.to_lowercase() == destination.to_lowercase()
                && (metadata.is_dir() || cap_fs_ext::MetadataExt::nlink(&metadata) == 1)
                && parent
                    .symlink_metadata(destination)
                    .is_ok_and(|target| file_identity(&target) == file_identity(&metadata))
            {
                parent.rename(source, &parent, destination)?;
            } else {
                return Err(err.into());
            }
        }
        Ok(())
    }

    pub fn delete(
        &self,
        path: &RelativePath,
        canceled: impl Fn() -> bool,
    ) -> Result<(), FileError> {
        #[cfg(windows)]
        {
            let (parent, name) = self.parent(path)?;
            require_listed_name(&parent, name, &canceled)?;
        }
        let mut removals = Vec::new();
        self.plan_removal(path, &mut removals, &canceled)?;
        for (path, directory, identity) in removals {
            let (parent, name) = self.parent(&path)?;
            if file_identity(&item_metadata(&parent, name)?) != identity {
                return Err(FileError::Changed);
            }
            if canceled() {
                return Err(FileError::Canceled);
            }
            if directory {
                parent.remove_dir(name)?;
            } else {
                parent.remove_file(name)?;
            }
        }
        Ok(())
    }

    fn plan_removal(
        &self,
        path: &RelativePath,
        removals: &mut Vec<(RelativePath, bool, (u64, u64))>,
        canceled: &impl Fn() -> bool,
    ) -> Result<(), FileError> {
        if canceled() {
            return Err(FileError::Canceled);
        }
        let (parent, name) = self.parent(path)?;
        let metadata = item_metadata(&parent, name)?;
        let identity = file_identity(&metadata);
        if metadata.is_dir() {
            let directory = open_child(&parent, name)?;
            if file_identity(&directory.dir_metadata()?) != identity {
                return Err(FileError::Changed);
            }
            for entry in directory.entries()? {
                let name = entry?
                    .file_name()
                    .into_string()
                    .map_err(|_| FileError::Denied)?;
                if !valid_name(&name) {
                    return Err(FileError::Denied);
                }
                self.plan_removal(&path.child(name)?, removals, canceled)?;
            }
        }
        if removals.len() >= MAX_ITEMS {
            return Err(FileError::Limit);
        }
        removals.push((path.clone(), metadata.is_dir(), identity));
        Ok(())
    }

    pub(crate) fn parent<'a>(&self, path: &'a RelativePath) -> Result<(Dir, &'a str), FileError> {
        path.validate()?;
        let (name, ancestors) = path.0.split_last().ok_or(FileError::Invalid)?;
        Ok((self.directory(ancestors)?, name))
    }

    fn directory(&self, names: &[String]) -> Result<Dir, FileError> {
        let (mut directory, names) = match &self.0 {
            Scope::Shared { directory, .. } => (directory.try_clone()?, names),
            Scope::System(mounts) => {
                let (id, rest) = names.split_first().ok_or(FileError::Denied)?;
                let mount = mounts.get(id).ok_or(FileError::Missing)?;
                (mount.directory()?.try_clone()?, rest)
            }
        };
        for name in names {
            directory = open_child(&directory, name)?;
        }
        Ok(directory)
    }
}

#[cfg(windows)]
pub(crate) fn require_listed_name(
    parent: &Dir,
    name: &str,
    canceled: &impl Fn() -> bool,
) -> Result<(), FileError> {
    use cap_fs_ext::{OpenOptionsExt, OpenOptionsMaybeDirExt};

    if canceled() {
        return Err(FileError::Canceled);
    }
    // Compare the normalized long name of this handle, never an ambient
    // path. A short alias must not resolve to a protected staging file.
    let mut options = OpenOptions::new();
    options
        .access_mode(0)
        .maybe_dir(true)
        .follow(FollowSymlinks::No);
    let file = parent.open_with(name, &options)?.into_std();
    let resolved = winx::file::get_file_path(&file)?;
    if !resolved
        .file_name()
        .and_then(|s| s.to_str())
        .is_some_and(|listed| listed.eq_ignore_ascii_case(name))
    {
        return Err(FileError::Denied);
    }
    Ok(())
}

fn item_metadata(parent: &Dir, name: &str) -> Result<Metadata, FileError> {
    let metadata = parent.symlink_metadata(name)?;
    if redirected(&metadata) || !(metadata.is_dir() || regular(&metadata)) {
        return Err(FileError::Denied);
    }
    Ok(metadata)
}

pub(crate) fn file_identity(metadata: &Metadata) -> (u64, u64) {
    use cap_fs_ext::MetadataExt;
    (metadata.dev(), metadata.ino())
}

pub(crate) fn pin_inbox_folder(path: &Path, create: bool) -> Result<Dir, FileError> {
    if !path.is_absolute() || path.components().any(|part| part == Component::ParentDir) {
        return Err(FileError::Invalid);
    }
    if let Some(parent) = path.parent() {
        let folder = path
            .file_name()
            .and_then(|name| name.to_str())
            .ok_or(FileError::Invalid)?;
        let parent = Dir::open_ambient_dir(parent, ambient_authority())?;
        return inbox_child(&parent, folder, create);
    }
    // An explicitly selected volume root has no parent.
    let directory = Dir::open_ambient_dir(path, ambient_authority())?;
    if redirected(&directory.dir_metadata()?) {
        return Err(FileError::Denied);
    }
    Ok(directory)
}

fn inbox_child(parent: &Dir, name: &str, create: bool) -> Result<Dir, FileError> {
    match open_child(parent, name) {
        Err(FileError::Missing) if create => {
            match parent.create_dir(name) {
                Ok(()) => {}
                Err(error) if error.kind() == io::ErrorKind::AlreadyExists => {}
                Err(error) => return Err(error.into()),
            }
            open_child(parent, name)
        }
        result => result,
    }
}

pub(crate) fn open_child(parent: &Dir, name: &str) -> Result<Dir, FileError> {
    let directory = parent.open_dir_nofollow(name).map_err(|error| {
        if error.kind() == io::ErrorKind::NotFound {
            FileError::Missing
        } else {
            FileError::Denied
        }
    })?;
    if redirected(&directory.dir_metadata()?) {
        return Err(FileError::Denied);
    }
    Ok(directory)
}

pub(crate) fn regular(meta: &Metadata) -> bool {
    meta.is_file() && !redirected(meta) && cap_fs_ext::MetadataExt::nlink(meta) == 1
}

fn redirected(meta: &Metadata) -> bool {
    #[cfg(windows)]
    if meta.file_attributes() & 0x400 != 0 {
        return true;
    }
    meta.is_symlink()
}

pub(crate) fn collision_name(name: &str, index: u16, file: bool) -> Result<String, FileError> {
    if index == 1 {
        return Ok(name.to_owned());
    }
    let (body, extension) = match name.rsplit_once('.') {
        Some((body, extension)) if file && !body.is_empty() => (body, format!(".{extension}")),
        _ => (name, String::new()),
    };
    let suffix = format!(" ({index}){extension}");
    let mut cut = body.len().min(255usize.saturating_sub(suffix.len()));
    while !body.is_char_boundary(cut) {
        cut -= 1;
    }
    let result = format!("{}{suffix}", &body[..cut]);
    if valid_name(&result) {
        Ok(result)
    } else {
        Err(FileError::Conflict)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{FileReply, FileRequest, TransferStore};

    fn path(parts: &[&str]) -> RelativePath {
        RelativePath(parts.iter().map(|part| (*part).to_owned()).collect())
    }

    #[test]
    fn inbox_creates_only_the_default_and_pins_the_displayed_folder()
    -> Result<(), Box<dyn std::error::Error>> {
        let temp = tempfile::tempdir()?;
        let base = temp.path().join("Moved Downloads");
        let target = base.join("Twinsill");
        assert!(matches!(
            Root::inbox_under(Some(&base), Some(&base)),
            Err(FileError::Changed)
        ));
        assert!(!base.exists());
        let inbox = Root::inbox_under(Some(&base), Some(&target))?;
        assert_eq!(inbox.display_path(&path(&[])), target.to_string_lossy());
        assert_eq!(std::fs::read_dir(&target)?.count(), 0);
        std::fs::write(base.join("other.txt"), b"unrelated")?;
        std::fs::write(target.join("received.txt"), b"test")?;
        assert!(inbox.stat(&path(&["other.txt"])).is_err());
        let reopened = Root::inbox_under(Some(&base), None)?;
        assert_eq!(reopened.stat(&path(&["received.txt"]))?.size, 4);
        assert_eq!(std::fs::read_dir(&target)?.count(), 1);
        Ok(())
    }

    #[test]
    fn inbox_never_substitutes_an_unknown_or_offline_downloads_location()
    -> Result<(), Box<dyn std::error::Error>> {
        let temp = tempfile::tempdir()?;
        let redirected = temp.path().join("offline-volume").join("Downloads");
        let expected = redirected.join("Twinsill");
        for confirmation in [None, Some(expected.as_path())] {
            assert!(matches!(
                Root::inbox_under(None, confirmation),
                Err(FileError::ChooseDirectory)
            ));
            assert!(Root::inbox_under(Some(&redirected), confirmation).is_err());
        }
        assert_eq!(std::fs::read_dir(temp.path())?.count(), 0);
        Ok(())
    }

    #[test]
    fn inbox_preserves_custom_path_and_refuses_unavailable_locations()
    -> Result<(), Box<dyn std::error::Error>> {
        let temp = tempfile::tempdir()?;
        let target = temp.path().join("Selected");
        let selected = target.to_str().unwrap();
        assert!(Root::open_inbox("relative").is_err());
        assert!(Root::open_inbox(selected).is_err());
        assert!(!target.exists());
        std::fs::create_dir(&target)?;
        let inbox = Root::open_inbox(selected)?;
        assert_eq!(inbox.display_path(&path(&[])), selected);
        assert_eq!(std::fs::read_dir(&target)?.count(), 0);
        let occupied = target.join("Twinsill");
        std::fs::write(&occupied, b"existing")?;
        assert!(Root::inbox_under(Some(&target), None).is_err());
        assert_eq!(std::fs::read(&occupied)?, b"existing");
        Ok(())
    }

    #[test]
    fn shared_and_inbox_roots_do_not_follow_linked_destinations()
    -> Result<(), Box<dyn std::error::Error>> {
        let temp = tempfile::tempdir()?;
        let other = temp.path().join("target");
        std::fs::create_dir(&other)?;
        let link = temp.path().join("Twinsill");
        #[cfg(unix)]
        std::os::unix::fs::symlink(&other, &link)?;
        #[cfg(windows)]
        if let Err(error) = std::os::windows::fs::symlink_dir(&other, &link) {
            if error.raw_os_error() != Some(1314) {
                return Err(error.into());
            }
            // Without SeCreateSymbolicLinkPrivilege, exercise a real NTFS reparse point.
            let junction = std::process::Command::new("cmd.exe")
                .current_dir(temp.path())
                .args(["/D", "/C", "mklink", "/J", "Twinsill", "target"])
                .output()?;
            assert!(junction.status.success(), "{junction:?}");
        }
        assert_eq!(link.canonicalize()?, other.canonicalize()?);
        let system = Root::full_system_with_shortcuts(
            vec![temp.path().to_owned()],
            [("documents", "文档", Some(link.as_path()))],
        )?;
        assert_eq!(
            system.stat(&path(&["documents"]))?.kind,
            EntryKind::Directory
        );
        assert!(matches!(
            system.page(&path(&["documents"]), None),
            Err(FileError::Denied)
        ));
        assert!(matches!(
            system.stat(&path(&["documents", "file"])),
            Err(FileError::Denied)
        ));
        assert!(Root::inbox_under(Some(temp.path()), None).is_err());
        assert!(matches!(Root::open(&link), Err(FileError::Denied)));
        assert!(Root::open_inbox(link.to_str().unwrap()).is_err());
        assert_eq!(std::fs::read_dir(&other)?.count(), 0);
        Ok(())
    }

    #[test]
    fn shared_folder_replacement_requires_new_approval() -> Result<(), Box<dyn std::error::Error>> {
        let base = tempfile::tempdir()?;
        let path = base.path().join("shared");
        std::fs::create_dir(&path)?;
        let shared = Root::open(&path)?;
        assert!(shared.shared_path_is_current());
        let identity = shared.shared_identity(&path)?;
        assert_eq!(shared.shared_identity(base.path()), Err(FileError::Denied));
        // Windows does not allow renaming an open directory. Reopen the
        // original handle under its new name to model the stale binding.
        drop(shared);
        let original = base.path().join("original");
        std::fs::rename(&path, &original)?;
        let shared = Root(Scope::Shared {
            path: path.clone(),
            directory: Dir::open_ambient_dir(original, ambient_authority())?,
        });
        assert_eq!(shared.shared_identity(&path), Err(FileError::Denied));
        assert!(!shared.shared_path_is_current());
        std::fs::create_dir(&path)?;
        assert!(!shared.shared_path_is_current());
        let replacement = Root::open(&path)?;
        assert_ne!(identity, replacement.shared_identity(&path)?);
        assert!(replacement.shared_path_is_current());
        Ok(())
    }

    #[test]
    fn clipboard_case_variants_require_the_pinned_identity()
    -> Result<(), Box<dyn std::error::Error>> {
        let temp = tempfile::tempdir()?;
        let folder = temp.path().join("Work");
        let alternate = temp.path().join("work");
        std::fs::create_dir(&folder)?;
        std::fs::write(folder.join("one.txt"), [])?;
        if alternate.is_dir() {
            let root = Root::open(&alternate)?;
            assert_eq!(
                root.clipboard_path(&folder.join("one.txt"))?,
                path(&["one.txt"])
            );
        } else {
            std::fs::create_dir(&alternate)?;
            std::fs::write(alternate.join("one.txt"), [])?;
            let root = Root::open(&alternate)?;
            assert_eq!(
                root.clipboard_path(&folder.join("one.txt")),
                Err(FileError::Denied)
            );
        }
        let unrelated = Root::open(temp.path())?;
        let Scope::Shared { directory, .. } = &unrelated.0 else {
            return Err(FileError::Invalid.into());
        };
        assert!(
            clipboard_suffix(&folder.join("one.txt"), &alternate, || Some(directory)).is_none()
        );
        Ok(())
    }

    #[test]
    fn clipboard_selection_uses_pinned_roots_and_existing_shortcuts()
    -> Result<(), Box<dyn std::error::Error>> {
        let temp = tempfile::tempdir()?;
        let base = temp.path().join("share");
        let folder = base.join("private folder");
        std::fs::create_dir_all(&folder)?;
        let file = folder.join("report.txt");
        std::fs::write(&file, [])?;
        let shared = Root::open(&base)?;
        assert_eq!(
            shared.clipboard_path(&file)?,
            path(&["private folder", "report.txt"])
        );
        assert_eq!(shared.clipboard_path(&folder)?, path(&["private folder"]));
        let system = Root::full_system_with_shortcuts(
            vec![base.clone()],
            [("downloads", "下载", Some(folder.as_path()))],
        )?;
        assert_eq!(
            system.clipboard_path(&file)?,
            path(&["downloads", "report.txt"])
        );
        assert!(system.clipboard_path(&folder).is_err());
        for invalid in [
            base.clone(),
            temp.path().join("share2").join("report.txt"),
            folder.join("..").join("private folder").join("report.txt"),
            folder.join("missing"),
            folder.join(".nexdesk-secret"),
            PathBuf::from("report.txt"),
            folder.join("a".repeat(256)),
        ] {
            assert!(shared.clipboard_path(&invalid).is_err());
            assert!(system.clipboard_path(&invalid).is_err());
        }
        assert!(
            path(&[])
                .validate_clipboard_items(&["x".into(), "x".into()])
                .is_err()
        );
        assert_eq!(
            path(&[]).validate_clipboard_items(&vec!["x".into(); 33]),
            Err(FileError::Limit)
        );
        std::fs::hard_link(&file, folder.join("another"))?;
        assert!(shared.clipboard_path(&file).is_err());
        Ok(())
    }

    #[test]
    fn stat_only_resolves_a_valid_selected_entry() -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempfile::tempdir()?;
        let root = Root::open(dir.path())?;
        std::fs::create_dir(dir.path().join("folder"))?;
        let selected = path(&["folder", "item.txt"]);
        let file = dir.path().join("folder").join("item.txt");
        std::fs::write(&file, b"ok")?;
        assert_eq!(root.stat(&path(&["folder"]))?.kind, EntryKind::Directory);
        let entry = root.stat(&selected)?;
        assert_eq!(entry.kind, EntryKind::File);
        assert_eq!(entry.size, 2);
        assert_eq!(entry.name, "item.txt");
        assert!(matches!(
            root.stat(&path(&["missing"])),
            Err(FileError::Missing)
        ));
        for bad in [
            path(&[]),
            path(&["..", "item.txt"]),
            path(&[".nexdesk-temp.part"]),
        ] {
            assert!(matches!(root.stat(&bad), Err(FileError::Invalid)));
        }
        std::fs::hard_link(file, dir.path().join("alias"))?;
        assert!(matches!(root.stat(&selected), Err(FileError::Denied)));
        Ok(())
    }

    #[test]
    fn directory_pages_fit_sixty_four_short_entries() -> Result<(), Box<dyn std::error::Error>> {
        let directory = tempfile::tempdir()?;
        for index in 0..130 {
            std::fs::write(directory.path().join(format!("{index:03}.txt")), [])?;
        }
        let root = Root::open(directory.path())?;
        let base = RelativePath::default();
        let first = root.page(&base, None)?;
        assert_eq!(first.entries.len(), 64);
        assert_eq!(first.next.as_deref(), Some("063.txt"));
        let second = root.page(&base, first.next.as_deref())?;
        assert_eq!(second.entries.len(), 64);
        assert_eq!(second.entries[0].name, "064.txt");
        assert_eq!(second.next.as_deref(), Some("127.txt"));
        let last = root.page(&base, second.next.as_deref())?;
        assert_eq!(last.entries.len(), 2);
        assert_eq!(last.entries[1].name, "129.txt");
        assert_eq!(last.next, None);
        Ok(())
    }

    #[test]
    fn long_utf8_names_fit_the_control_packet_on_every_page()
    -> Result<(), Box<dyn std::error::Error>> {
        let directory = tempfile::tempdir()?;
        let names: Vec<_> = (0..130)
            .map(|index| format!("{index:04}{}.file", "界".repeat(82)))
            .collect();
        for name in &names {
            assert_eq!(name.len(), 255);
            std::fs::write(directory.path().join(name), [])?;
        }
        let too_long = format!("{}.txt", "界".repeat(86));
        assert!(!valid_name(&too_long));
        assert!(!valid_name(&format!("{}x", "界".repeat(85))));
        #[cfg(windows)]
        std::fs::write(directory.path().join(too_long), [])?;
        // APFS rejects invalid UTF-8 at creation. Use a protocol-reserved name instead.
        #[cfg(target_vendor = "apple")]
        std::fs::write(directory.path().join("con.txt"), [])?;
        #[cfg(all(unix, not(target_vendor = "apple")))]
        {
            use std::os::unix::ffi::OsStringExt;
            std::fs::write(
                directory
                    .path()
                    .join(std::ffi::OsString::from_vec(vec![0xff])),
                [],
            )?;
        }
        std::fs::write(directory.path().join(".NexDesk-temp.part"), [])?;
        let denied = directory.path().join("zz-denied");
        std::fs::write(&denied, [])?;
        std::fs::hard_link(&denied, directory.path().join("zz-link"))?;
        let root = Root::open(directory.path())?;
        let base = RelativePath::default();
        let mut after = None;
        let mut seen = 0;
        let mut omitted = 0;
        loop {
            let page = root.page(&base, after.as_deref())?;
            omitted += page.omitted;
            assert!(!page.entries.is_empty());
            assert!(page.entries.len() < PAGE_SIZE);
            assert!(serde_json::to_vec(&page)?.len() <= PAGE_JSON_LIMIT);
            for entry in &page.entries {
                assert_eq!(entry.name, names[seen]);
                seen += 1;
            }
            after = page.next.clone();
            if let Some(cursor) = &after {
                assert_eq!(cursor, &names[seen - 1]);
            }
            let reply = serde_json::to_vec(&FileReply::Page { page })?;
            assert!(reply.len() + 32 <= 16 * 1024);
            if after.is_none() {
                break;
            }
        }
        assert_eq!(omitted, 3);
        assert_eq!(seen, names.len());
        Ok(())
    }

    #[test]
    fn full_system_lists_only_host_mounts_and_rejects_root_mutation()
    -> Result<(), Box<dyn std::error::Error>> {
        let directory = tempfile::tempdir()?;
        std::fs::write(directory.path().join("item.txt"), b"files")?;
        let root = Root(Scope::System(BTreeMap::from([(
            "downloads".into(),
            Mount {
                label: "下载".into(),
                path: directory.path().to_owned(),
                volume: Dir::open_ambient_dir(directory.path(), ambient_authority())?,
                shortcut: None,
            },
        )])));
        let page = root.page(&path(&[]), None)?;
        assert!(root.shared_path_is_current());
        assert_eq!(page.scope, Some(FileAccessScope::FullSystem));
        assert_eq!(page.default_upload, Some(path(&["downloads"])));
        assert_eq!(
            page.mount_paths["downloads"],
            directory.path().to_string_lossy()
        );
        assert!(
            root.page(&path(&["downloads"]), None)?
                .mount_paths
                .is_empty()
        );
        let shared = Root::open(directory.path())?.page(&path(&[]), None)?;
        assert!(serde_json::to_value(shared)?.get("mount_paths").is_none());
        assert_eq!(page.entries.len(), 1);
        assert_eq!(page.entries[0].name, "downloads");
        assert_eq!(
            root.stat(&path(&["downloads"]))?.label,
            page.entries[0].label
        );
        assert!(matches!(
            root.stat(&path(&["forged"])),
            Err(FileError::Missing)
        ));
        assert_eq!(page.entries[0].label.as_deref(), Some("下载"));
        assert_eq!(page.entries[0].modified_secs, None);
        assert_eq!(
            root.page(&path(&["downloads"]), None)?.entries[0].name,
            "item.txt"
        );
        assert!(matches!(
            root.page(&path(&["forged"]), None),
            Err(FileError::Missing)
        ));
        assert!(matches!(
            root.page(&path(&["downloads", ".."]), None),
            Err(FileError::Invalid)
        ));
        assert!(matches!(
            root.page(&path(&["C:\\"]), None),
            Err(FileError::Invalid)
        ));
        assert_eq!(
            root.delete(&path(&["downloads"]), || false),
            Err(FileError::Denied)
        );
        assert_eq!(
            root.rename(&path(&["downloads"]), &path(&["forged"]), true, || false),
            Err(FileError::Denied)
        );
        assert!(directory.path().join("item.txt").exists());
        Ok(())
    }

    #[test]
    fn mount_paths_are_optional_per_page_and_bounded() -> Result<(), Box<dyn std::error::Error>> {
        let directory = tempfile::tempdir()?;
        let mut mounts = BTreeMap::new();
        for (name, path) in [
            ("a", directory.path().to_owned()),
            ("b", directory.path().join("x".repeat(PAGE_JSON_LIMIT))),
            ("c", directory.path().to_owned()),
        ] {
            mounts.insert(
                name.to_owned(),
                Mount {
                    label: name.to_owned(),
                    path,
                    volume: Dir::open_ambient_dir(directory.path(), ambient_authority())?,
                    shortcut: None,
                },
            );
        }
        let root = Root(Scope::System(mounts));
        let page = root.page(&RelativePath::default(), Some("a"))?;
        assert_eq!(page.entries.len(), 2);
        assert_eq!(page.mount_paths.len(), 1);
        assert_eq!(page.mount_paths["c"], directory.path().to_string_lossy());
        assert!(serde_json::to_vec(&page)?.len() <= PAGE_JSON_LIMIT);
        Ok(())
    }

    #[test]
    fn notification_paths_use_host_roots_and_native_separators()
    -> Result<(), Box<dyn std::error::Error>> {
        let directory = tempfile::tempdir()?;
        let folder = directory.path().join("downloads");
        std::fs::create_dir(&folder)?;
        let expected = folder.join("archive.zip");
        let shared = Root::open(directory.path())?;
        let entry = path(&["downloads", "archive.zip"]);
        assert_eq!(shared.display_path(&entry), expected.to_string_lossy());
        assert_eq!(shared.display_parent(&entry), folder.to_string_lossy());
        assert!(shared.display_path(&path(&["..", "private"])).is_empty());

        let system = Root::full_system_with_shortcuts(
            vec![directory.path().to_owned()],
            [("downloads", "下载", Some(folder.as_path()))],
        )?;
        assert_eq!(system.display_path(&entry), expected.to_string_lossy());
        assert_eq!(system.display_parent(&entry), folder.to_string_lossy());
        let volume = &system.page(&RelativePath::default(), None)?.entries;
        let volume = volume
            .iter()
            .find(|entry| entry.name != "downloads")
            .ok_or(FileError::Missing)?;
        let by_volume = path(&[&volume.name, "downloads", "archive.zip"]);
        assert_eq!(system.display_path(&by_volume), expected.to_string_lossy());
        assert!(
            system
                .display_path(&path(&["unlisted", "private"]))
                .is_empty()
        );
        assert!(system.display_path(&RelativePath::default()).is_empty());
        Ok(())
    }

    #[test]
    fn shortcut_metadata_never_opens_a_directory_and_access_pins_only_the_selection()
    -> Result<(), Box<dyn std::error::Error>> {
        let directory = tempfile::tempdir()?;
        let volume = directory.path().join("volume");
        let pictures = volume.join("Pictures");
        let videos = volume.join("Videos");
        let invalid = volume.join("..").join("Music");
        let outside = directory.path().join("Music");
        std::fs::create_dir_all(&pictures)?;
        std::fs::create_dir(&videos)?;
        std::fs::create_dir(&outside)?;
        std::fs::write(pictures.join("photo.jpg"), b"image")?;

        let root = Root::full_system_with_shortcuts(
            vec![volume.clone()],
            [
                ("pictures", "图片", Some(pictures.as_path())),
                ("videos", "视频", Some(videos.as_path())),
                ("music", "音乐", Some(outside.as_path())),
                ("desktop", "桌面", Some(invalid.as_path())),
            ],
        )?;
        let Scope::System(mounts) = &root.0 else {
            unreachable!()
        };
        let opened = |id: &str| {
            mounts[id]
                .shortcut
                .as_ref()
                .unwrap()
                .directory
                .get()
                .is_some()
        };
        assert!(!opened("pictures") && !opened("videos"));
        let page = root.page(&path(&[]), None)?;
        assert_eq!(root.stat(&path(&["pictures"]))?.kind, EntryKind::Directory);
        assert!(!opened("pictures") && !opened("videos"));
        assert!(
            page.entries.iter().any(|entry| {
                entry.name == "pictures" && entry.label.as_deref() == Some("图片")
            })
        );
        assert!(
            !page
                .entries
                .iter()
                .any(|entry| matches!(entry.name.as_str(), "desktop" | "music"))
        );
        assert!(matches!(
            root.page(&path(&["pictures", ".."]), None),
            Err(FileError::Invalid)
        ));
        assert!(!opened("pictures"));
        assert_eq!(
            root.page(&path(&["pictures"]), None)?.entries[0].name,
            "photo.jpg"
        );
        assert!(opened("pictures") && !opened("videos"));
        assert_eq!(
            root.clipboard_path(&pictures.join("photo.jpg"))?,
            path(&["pictures", "photo.jpg"])
        );
        assert!(!opened("videos"));
        Ok(())
    }

    #[test]
    fn missing_shortcut_can_be_retried_without_reopening_the_system()
    -> Result<(), Box<dyn std::error::Error>> {
        let temp = tempfile::tempdir()?;
        let folder = temp.path().join("user").join("Documents");
        let root = Root::full_system_with_shortcuts(
            vec![temp.path().to_owned()],
            [
                ("documents", "文档", Some(folder.as_path())),
                ("home", "主目录", Some(temp.path())),
            ],
        )?;
        let documents = path(&["documents"]);
        assert!(
            root.page(&path(&[]), None)?
                .entries
                .iter()
                .any(|item| item.name == "documents")
        );
        assert_eq!(root.stat(&documents)?.label.as_deref(), Some("文档"));
        assert!(matches!(
            root.page(&documents, None),
            Err(FileError::Missing)
        ));
        assert!(root.page(&path(&["home"]), None)?.entries.is_empty());
        std::fs::create_dir_all(&folder)?;
        std::fs::write(folder.join("note.txt"), b"ok")?;
        assert_eq!(root.stat(&path(&["documents", "note.txt"]))?.size, 2);
        assert_eq!(root.page(&documents, None)?.entries[0].name, "note.txt");
        Ok(())
    }

    #[test]
    fn full_system_keeps_accessible_volumes_when_another_is_unavailable()
    -> Result<(), Box<dyn std::error::Error>> {
        let directory = tempfile::tempdir()?;
        let available = directory.path().join("available");
        let unavailable = directory.path().join("unavailable");
        std::fs::create_dir(&available)?;
        std::fs::write(available.join("example.txt"), b"available")?;

        let label = available.to_string_lossy().into_owned();
        let root = Root::full_system(vec![available, unavailable.clone()])?;
        let page = root.page(&path(&[]), None)?;
        let mount = page
            .entries
            .iter()
            .find(|entry| entry.label.as_ref() == Some(&label))
            .ok_or(FileError::Missing)?;
        assert_eq!(
            root.page(&path(&[&mount.name]), None)?.entries[0].name,
            "example.txt"
        );
        assert!(matches!(
            Root::full_system(vec![unavailable]),
            Err(FileError::Denied)
        ));
        Ok(())
    }

    #[test]
    fn rename_can_change_only_filename_case() -> Result<(), Box<dyn std::error::Error>> {
        let directory = tempfile::tempdir()?;
        std::fs::write(directory.path().join("readme.txt"), b"contents")?;
        let root = Root::open(directory.path())?;

        root.rename(&path(&["readme.txt"]), &path(&["README.txt"]), true, || {
            false
        })?;

        let page = root.page(&path(&[]), None)?;
        assert_eq!(page.entries.len(), 1);
        assert_eq!(page.entries[0].name, "README.txt");
        assert_eq!(
            std::fs::read(directory.path().join("README.txt"))?,
            b"contents"
        );
        Ok(())
    }

    #[test]
    fn management_does_not_replace_files_and_rejects_illegal_or_canceled_requests()
    -> Result<(), Box<dyn std::error::Error>> {
        let directory = tempfile::tempdir()?;
        let root = Root::open(directory.path())?;
        std::fs::write(directory.path().join("from.txt"), b"source")?;
        std::fs::write(directory.path().join("existing.txt"), b"existing")?;
        let mut store = TransferStore::default();
        let rename = |to| FileRequest::Rename {
            from: path(&["from.txt"]),
            to: path(&[to]),
        };
        assert!(matches!(
            store.execute(&root, rename("existing.txt"), &[], || false),
            Err(FileError::Conflict)
        ));
        for target in ["..", ".", "C:", "a/b", "NUL.txt", ".nexdesk-test.part"] {
            assert!(matches!(
                store.execute(&root, rename(target), &[], || false),
                Err(FileError::Invalid)
            ));
        }
        assert!(matches!(
            store.execute(&root, FileRequest::Delete { path: path(&[]) }, &[], || {
                false
            }),
            Err(FileError::Invalid)
        ));
        assert!(matches!(
            store.execute(&root, rename("new.txt"), &[], || true),
            Err(FileError::Canceled)
        ));
        assert!(matches!(
            store.execute(&root, rename("new.txt"), &[], || false)?.0,
            FileReply::Renamed
        ));
        assert_eq!(std::fs::read(directory.path().join("new.txt"))?, b"source");
        assert_eq!(
            std::fs::read(directory.path().join("existing.txt"))?,
            b"existing"
        );
        assert!(matches!(
            store
                .execute(
                    &root,
                    FileRequest::Delete {
                        path: path(&["new.txt"])
                    },
                    &[],
                    || false,
                )?
                .0,
            FileReply::Deleted
        ));
        assert!(!directory.path().join("new.txt").exists());
        Ok(())
    }

    #[test]
    fn recursive_delete_leaves_staged_subtrees_untouched() -> Result<(), Box<dyn std::error::Error>>
    {
        let directory = tempfile::tempdir()?;
        let root = Root::open(directory.path())?;
        let folder = directory.path().join("folder").join("nested");
        std::fs::create_dir_all(&folder)?;
        let protected = folder.join(".nexdesk-test.part");
        std::fs::write(&protected, b"staged")?;
        std::fs::write(folder.join("note.txt"), b"keep until confirmed")?;
        assert_eq!(
            root.delete(&path(&["folder"]), || false),
            Err(FileError::Denied)
        );
        assert_eq!(
            root.delete(&path(&["folder", "nested", ".nexdesk-test.part"]), || false),
            Err(FileError::Invalid)
        );
        assert!(folder.join("note.txt").exists());
        assert!(protected.exists());
        std::fs::remove_file(protected)?;
        root.delete(&path(&["folder"]), || false)?;
        assert!(!folder.exists());
        Ok(())
    }

    #[test]
    fn legacy_directory_pages_decode_as_shared_without_management() -> Result<(), serde_json::Error>
    {
        let page: Page = serde_json::from_str(r#"{"entries":[],"next":null}"#)?;
        assert_eq!(page.omitted, 0);
        assert!(page.mount_paths.is_empty());
        assert!(serde_json::to_value(&page)?.get("omitted").is_none());
        assert_eq!(page.scope, None);
        assert!(!page.management);
        assert_eq!(page.default_upload, None);
        Ok(())
    }

    #[test]
    fn directory_entries_report_unix_mtime_and_accept_legacy_json()
    -> Result<(), Box<dyn std::error::Error>> {
        let legacy: Entry =
            serde_json::from_str(r#"{"name":"example.txt","kind":"file","size":2}"#)?;
        assert_eq!(legacy.modified_secs, None);
        assert!(serde_json::to_value(legacy)?.get("modified_secs").is_none());

        let directory = tempfile::tempdir()?;
        let file = directory.path().join("example.txt");
        std::fs::write(&file, b"ok")?;
        let expected = std::fs::metadata(&file)?
            .modified()?
            .duration_since(UNIX_EPOCH)?
            .as_secs();
        let root = Root::open(directory.path())?;
        let entry = &root.page(&path(&[]), None)?.entries[0];
        assert_eq!(entry.modified_secs, Some(expected));
        let json = serde_json::to_value(entry)?;
        assert_eq!(json["modified_secs"].as_u64(), Some(expected));
        assert_eq!(
            serde_json::from_value::<Entry>(json)?.modified_secs,
            Some(expected)
        );
        Ok(())
    }

    #[test]
    fn symlink_or_junction_cannot_redirect_scoped_management()
    -> Result<(), Box<dyn std::error::Error>> {
        let directory = tempfile::tempdir()?;
        let outside = tempfile::tempdir()?;
        let root = Root::open(directory.path())?;
        let link = directory.path().join("link");
        let target = outside.path().join("outside.txt");
        std::fs::write(&target, b"untouched")?;
        #[cfg(unix)]
        std::os::unix::fs::symlink(outside.path(), &link)?;
        #[cfg(windows)]
        if let Err(error) = std::os::windows::fs::symlink_dir(outside.path(), &link) {
            if error.raw_os_error() == Some(1314) {
                return Ok(());
            }
            return Err(error.into());
        }
        let page = root.page(&path(&[]), None)?;
        assert!(page.entries.is_empty());
        assert_eq!(page.omitted, 1);
        assert!(root.page(&path(&["link"]), None).is_err());
        assert!(root.stat(&path(&["link"])).is_err());
        assert!(root.stat(&path(&["link", "outside.txt"])).is_err());
        assert!(root.clipboard_path(&link).is_err());
        assert!(root.clipboard_path(&link.join("outside.txt")).is_err());
        assert!(
            root.delete(&path(&["link", "outside.txt"]), || false)
                .is_err()
        );
        assert_eq!(
            root.rename(&path(&["link"]), &path(&["moved"]), true, || false),
            Err(FileError::Denied)
        );
        assert_eq!(std::fs::read(target)?, b"untouched");
        Ok(())
    }
}
