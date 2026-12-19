//! Directory-scoped file operations and transfer staging.
#![forbid(unsafe_code)]

mod publish;
mod resume;
mod root;
mod transfer;

pub use resume::cleanup_stale_transfers;
pub use root::{Entry, EntryKind, MAX_DIRECTORY_ENTRIES, Page, RelativePath, Root};
pub use transfer::{Incoming, Opened, Outgoing, Stamp, TransferStore};

use serde::{Deserialize, Serialize};
use std::io;

pub const BLOCK: usize = 12 * 1024;
pub const NATIVE_BLOCK: usize = nexdesk_core::NATIVE_FILE_BLOCK;
pub const STREAM_THRESHOLD: u64 = 16 * 1024 * 1024;

/// Negotiated by both peers, never inferred from the size of a received frame.
#[derive(Clone, Copy, Debug, Default, Eq, PartialEq)]
pub enum TransferMode {
    #[default]
    Legacy,
    NativeV3,
}

impl TransferMode {
    pub const fn block_size(self) -> usize {
        match self {
            Self::Legacy => BLOCK,
            Self::NativeV3 => NATIVE_BLOCK,
        }
    }

    pub const fn streaming(self, size: u64) -> bool {
        matches!(self, Self::NativeV3) && size > STREAM_THRESHOLD
    }
}

pub const MAX_ITEMS: usize = 4096;
pub const MAX_TRANSFER_TASKS: usize = 12;
pub const MAX_FILE_SIZE: u64 = 512 * 1024 * 1024 * 1024;

#[derive(Clone, Copy, Debug, Default, Deserialize, Eq, PartialEq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum FileAccessScope {
    /// Legacy or omitted settings never imply access to the whole machine.
    #[default]
    ShareRoot,
    FullSystem,
    /// Host preference only. A successful one-session approval may create a
    /// FullSystem root, but the preference itself is never an access grant.
    AskEachTime,
}

impl FileAccessScope {
    pub fn is_share_root(&self) -> bool {
        *self == Self::ShareRoot
    }
}

#[derive(Clone, Copy, Debug, Deserialize, Eq, PartialEq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum Conflict {
    KeepBoth,
    Replace,
    Skip,
}

#[derive(Clone, Copy, Debug, Deserialize, Eq, PartialEq, thiserror::Error, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum FileError {
    #[error("invalid path or request")]
    Invalid,
    #[error("path is outside the selected scope or unavailable")]
    Denied,
    #[error("the requested item no longer exists")]
    Missing,
    #[error("the source or confirmed range has changed")]
    Changed,
    #[error("the destination has an incompatible item")]
    Conflict,
    #[error("a transfer is writing to the shared filesystem")]
    Busy,
    #[error("the directory changed during deletion")]
    NotEmpty,
    #[error("select a real destination directory first")]
    ChooseDirectory,
    #[error("the transfer was canceled")]
    Canceled,
    #[error("the file connection could not be restored")]
    Disconnected,
    #[error("the peer did not finish the file request in time")]
    Timeout,
    #[error("a directory or file limit was reached")]
    Limit,
    #[error("the destination disk is full")]
    Full,
    #[error("the destination filesystem does not support atomic no-overwrite commits")]
    UnsupportedDestination,
    #[error("the file operation failed")]
    Io,
}

impl From<io::Error> for FileError {
    fn from(error: io::Error) -> Self {
        use io::ErrorKind;
        match error.kind() {
            ErrorKind::NotFound => Self::Missing,
            ErrorKind::AlreadyExists => Self::Conflict,
            ErrorKind::DirectoryNotEmpty => Self::NotEmpty,
            ErrorKind::PermissionDenied | ErrorKind::NotADirectory => Self::Denied,
            ErrorKind::StorageFull => Self::Full,
            _ => Self::Io,
        }
    }
}

#[derive(Debug, Deserialize, Serialize)]
#[serde(tag = "kind", rename_all = "snake_case", deny_unknown_fields)]
pub enum FileRequest {
    Stat {
        path: RelativePath,
    },
    List {
        path: RelativePath,
        after: Option<String>,
    },
    Directory {
        id: u64,
        path: RelativePath,
        conflict: Conflict,
    },
    Rename {
        from: RelativePath,
        to: RelativePath,
    },
    Delete {
        path: RelativePath,
    },
    ReadOpen {
        path: RelativePath,
        expected: Option<Stamp>,
    },
    ReadBlock {
        offset: u64,
    },
    WriteOpen {
        id: u64,
        path: RelativePath,
        stamp: Stamp,
        conflict: Conflict,
    },
    WriteBlock {
        id: u64,
        offset: u64,
    },
    Commit {
        id: u64,
    },
    Suspend {
        id: u64,
    },
    Cancel {
        id: u64,
    },
}

#[derive(Debug, Deserialize, Serialize)]
#[serde(tag = "kind", rename_all = "snake_case", deny_unknown_fields)]
pub enum FileReply {
    Stat { entry: Entry },
    Page { page: Page },
    Directory { name: Option<String> },
    Source { stamp: Stamp },
    Block { offset: u64 },
    FinalBlock { offset: u64, sha256: [u8; 32] },
    Destination { status: Opened },
    Written { offset: u64 },
    Complete { name: Option<String> },
    Renamed,
    Deleted,
    Suspended,
    Canceled,
}
