//! Narrow authority for the existing video session's reliable file stream.
//! No desktop file-manager capability, no peer-provided absolute path.
use std::{
    path::PathBuf,
    sync::{
        Arc, Mutex, OnceLock,
        atomic::{AtomicBool, AtomicU32, Ordering::SeqCst},
    },
    time::{Duration, Instant},
};

use nexdesk_files::{Conflict, FileError, FileRequest, RelativePath, Root, TransferStore};
use nexdesk_platform::Clipboard;
use nexdesk_session::collaboration::{Problem, QuickFiles};
use tokio::sync::watch;

use crate::desktop_host::FilePolicy;

pub(crate) type Scope = (Arc<Root>, Arc<Mutex<TransferStore>>);

pub(crate) struct QuickSession {
    session: u64,
    grant: AtomicU32,
    limit: QuickFiles,
    asked: AtomicBool,
    stopped: AtomicBool,
    inbox: watch::Receiver<String>,
    policy: watch::Receiver<Option<FilePolicy>>,
    destination: OnceLock<Scope>,
    initial_clipboard: OnceLock<Option<u64>>,
    selection: Mutex<Offers>,
}

#[derive(Default)]
struct Offers {
    pending: Option<Selection>,
    // A copy during an existing paste must not redirect the open reader.
    // Each viewer serializes its readers. Only a new Stat may switch it.
    reading: Option<Selection>,
}

struct Selection {
    version: u64,
    native: u64,
    issued: Instant,
    items: Vec<String>,
    identities: Vec<(u64, u64)>,
    source: Scope,
}

impl QuickSession {
    pub fn new(
        session: u64,
        grant: QuickFiles,
        limit: QuickFiles,
        inbox: watch::Receiver<String>,
        policy: watch::Receiver<Option<FilePolicy>>,
    ) -> Self {
        Self {
            session,
            limit,
            grant: AtomicU32::new(grant.limited(limit) as u32),
            inbox,
            policy,
            asked: AtomicBool::new(false),
            stopped: AtomicBool::new(false),
            destination: OnceLock::new(),
            initial_clipboard: if grant == QuickFiles::Both {
                OnceLock::from(Clipboard::sequence())
            } else {
                OnceLock::new()
            },
            selection: Mutex::default(),
        }
    }

    fn valid(&self) -> bool {
        !self.stopped.load(SeqCst)
            && !self.inbox.has_changed().unwrap_or(true)
            && !self.policy.has_changed().unwrap_or(true)
    }
    pub fn stop(&self) {
        self.stopped.store(true, SeqCst);
    }

    pub fn mode(&self) -> QuickFiles {
        if !self.valid() {
            return QuickFiles::Off;
        }
        match self.grant.load(SeqCst) {
            1 => QuickFiles::Receive,
            3 => QuickFiles::Both,
            _ => QuickFiles::Off,
        }
    }
    pub fn active(&self) -> bool {
        self.mode() != QuickFiles::Off
    }
    pub fn advertised(&self) -> Option<u32> {
        self.valid().then(|| self.mode() as u32)
    }
    pub fn ask(&self) -> Result<(), Problem> {
        if !self.valid() || self.active() || self.limit == QuickFiles::Off {
            return Err(Problem::Denied);
        }
        if self.asked.swap(true, SeqCst) {
            return Err(Problem::Busy);
        }
        crate::desktop_host::report(
            serde_json::json!({"event":"quick_request","request":self.session,"quick_limit":self.limit}),
        );
        Ok(())
    }
    /// Only the host command channel can approve. A later adjustment can
    /// only narrow the grant. Revocation is final for this connection.
    pub fn change(&self, next: QuickFiles) -> bool {
        let current = self.mode();
        if !self.valid()
            || next.limited(self.limit) != next
            || (current == QuickFiles::Off && !self.asked.load(SeqCst))
            || (current != QuickFiles::Off && next.limited(current) != next)
        {
            return false;
        }
        if next == QuickFiles::Off {
            self.stopped.store(true, SeqCst);
        }
        if next == QuickFiles::Both {
            self.initial_clipboard.get_or_init(Clipboard::sequence);
        }
        self.grant.store(next as u32, SeqCst);
        true
    }

    pub fn can_export(&self) -> bool {
        self.mode() == QuickFiles::Both && self.initial_clipboard.get().is_some_and(Option::is_some)
    }

    pub fn offer(
        &self,
        version: u64,
        native: u64,
        paths: &[PathBuf],
    ) -> Result<(Vec<String>, Vec<String>), Problem> {
        if !self.can_export()
            || self.initial_clipboard.get() == Some(&Some(native))
            || Clipboard::sequence() != Some(native)
            || version == 0
        {
            return Err(Problem::Changed);
        }
        if paths.len() > 32 {
            return Err(Problem::ClipboardLimit);
        }
        let dir = paths
            .first()
            .and_then(|p| p.parent())
            .ok_or(Problem::ClipboardScope)?;
        let policy = self.policy.borrow().clone();
        let limit = match policy {
            Some(FilePolicy::Folder(_, root)) => Some(root),
            Some(FilePolicy::Full | FilePolicy::Ask) => None,
            _ => return Err(Problem::Denied),
        };
        let root = Root::open(dir).map_err(|_| Problem::ClipboardScope)?;
        let mut items = Vec::with_capacity(paths.len());
        let mut identities = Vec::with_capacity(paths.len());
        for path in paths {
            if path.parent() != Some(dir) {
                return Err(Problem::ClipboardScope);
            }
            if let Some(limit) = &limit {
                if !limit.shared_path_is_current() {
                    return Err(Problem::Changed);
                }
                limit
                    .clipboard_path(path)
                    .map_err(|_| Problem::ClipboardScope)?;
            }
            let relative = root
                .clipboard_path(path)
                .map_err(|_| Problem::ClipboardScope)?;
            let [name] = relative.0.as_slice() else {
                return Err(Problem::ClipboardScope);
            };
            identities.push(
                root.selection_identity(&relative)
                    .map_err(|_| Problem::ClipboardScope)?,
            );
            items.push(name.clone());
        }
        let source = RelativePath(vec![format!("copy-{version}")]);
        source
            .validate_clipboard_items(&items)
            .map_err(|_| Problem::ClipboardScope)?;
        if !self.can_export() || Clipboard::sequence() != Some(native) {
            return Err(Problem::Changed);
        }
        let mut slot = self.selection.lock().map_err(|_| Problem::Unavailable)?;
        let existing = slot
            .pending
            .iter()
            .chain(slot.reading.iter())
            .find(|s| s.version == version);
        if let Some(old) = existing {
            if old.native != native
                || old.items != items
                || old.identities != identities
                || old.issued.elapsed() > Duration::from_secs(600)
            {
                return Err(Problem::Changed);
            }
        } else {
            slot.pending = Some(Selection {
                version,
                native,
                issued: Instant::now(),
                items: items.clone(),
                identities,
                source: (Arc::new(root), Arc::default()),
            });
        }
        Ok((source.0, items))
    }

    pub fn allows(&self, request: &FileRequest) -> bool {
        if !self.active() {
            return false;
        }
        match request {
            FileRequest::Directory {
                conflict: Conflict::KeepBoth,
                ..
            }
            | FileRequest::WriteOpen {
                conflict: Conflict::KeepBoth,
                ..
            }
            | FileRequest::WriteBlock { .. }
            | FileRequest::Commit { .. }
            | FileRequest::Cancel { id: 1.. }
            | FileRequest::Suspend { id: 1.. } => true,
            FileRequest::Stat { .. }
            | FileRequest::List { .. }
            | FileRequest::ReadOpen { .. }
            | FileRequest::ReadBlock { .. }
            | FileRequest::Cancel { id: 0 }
            | FileRequest::Suspend { id: 0 } => self.can_export(),
            _ => false,
        }
    }

    // Called only on a blocking worker. Never touch the user's Downloads
    // directory (or trigger a privacy prompt) when simply opening a desktop.
    pub fn resolve(&self, request: &mut FileRequest) -> Result<Scope, FileError> {
        if !self.allows(request) {
            return Err(FileError::Denied);
        }
        match request {
            FileRequest::Stat { .. }
            | FileRequest::List { .. }
            | FileRequest::ReadOpen { .. }
            | FileRequest::ReadBlock { .. }
            | FileRequest::Cancel { id: 0 }
            | FileRequest::Suspend { id: 0 } => {
                let mut offers = self.selection.lock().map_err(|_| FileError::Io)?;
                if let FileRequest::Stat { path } = request
                    && let Some(pending) = &offers.pending
                    && pending.contains(path)
                {
                    if pending.issued.elapsed() > Duration::from_secs(600)
                        || Clipboard::sequence() != Some(pending.native)
                    {
                        return Err(FileError::Changed);
                    }
                    offers.reading = offers.pending.take();
                }
                let selection = offers.reading.as_ref().ok_or(FileError::Denied)?;
                if selection.issued.elapsed() > Duration::from_secs(2400) {
                    return Err(FileError::Changed);
                }
                selection.resolve(request)
            }
            _ => {
                if self.destination.get().is_none() {
                    if !matches!(
                        request,
                        FileRequest::Directory { .. } | FileRequest::WriteOpen { .. }
                    ) {
                        return Err(FileError::Denied);
                    }
                    let path = self.inbox.borrow().clone();
                    let root = Root::open_inbox(&path)?;
                    let _ = self.destination.set((
                        Arc::new(root),
                        Arc::new(Mutex::new(TransferStore::session_inbox())),
                    ));
                }
                self.destination.get().cloned().ok_or(FileError::Io)
            }
        }
    }

    pub fn destination(&self) -> Option<Scope> {
        self.destination.get().cloned()
    }

    pub fn abort_read(&self) {
        if let Ok(slot) = self.selection.lock()
            && let Some(s) = slot.reading.as_ref()
            && let Ok(mut store) = s.source.1.lock()
        {
            store.abort_active(None);
        }
    }
}

impl Selection {
    fn contains(&self, path: &RelativePath) -> bool {
        matches!(path.0.as_slice(),[key,item,..] if key==&format!("copy-{}",self.version) && self.items.contains(item))
    }
    fn resolve(&self, request: &mut FileRequest) -> Result<Scope, FileError> {
        match request {
            FileRequest::Stat { path }
            | FileRequest::List { path, .. }
            | FileRequest::ReadOpen { path, .. } => {
                path.validate()?;
                if !self.contains(path) {
                    return Err(FileError::Denied);
                }
                let name = &path.0[1];
                let pos = self
                    .items
                    .iter()
                    .position(|n| n == name)
                    .ok_or(FileError::Denied)?;
                let actual = self
                    .source
                    .0
                    .selection_identity(&RelativePath(vec![name.clone()]))?;
                if self.identities.get(pos) != Some(&actual) {
                    return Err(FileError::Changed);
                }
                path.0.remove(0);
            }
            FileRequest::ReadBlock { .. }
            | FileRequest::Cancel { id: 0 }
            | FileRequest::Suspend { id: 0 } => {}
            _ => return Err(FileError::Denied),
        }
        Ok(self.source.clone())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_the_selected_object_can_be_read() -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempfile::tempdir()?;
        let item = dir.path().join("selected");
        std::fs::write(&item, "first")?;
        let root = Arc::new(Root::open(dir.path())?);
        let selection = Selection {
            version: 9,
            native: 1,
            issued: Instant::now(),
            items: vec!["selected".into()],
            identities: vec![root.selection_identity(&RelativePath(vec!["selected".into()]))?],
            source: (root, Arc::default()),
        };
        let stat = |id: &str, name: &str| FileRequest::Stat {
            path: RelativePath(vec![id.to_owned(), name.to_owned()]),
        };
        assert!(selection.resolve(&mut stat("copy-9", "selected")).is_ok());
        assert!(selection.resolve(&mut stat("copy-9", "sibling")).is_err());
        assert!(selection.resolve(&mut stat("copy-8", "selected")).is_err());
        assert!(
            selection
                .resolve(&mut FileRequest::List {
                    path: RelativePath(vec!["copy-9".into()]),
                    after: None
                })
                .is_err()
        );
        std::fs::rename(&item, dir.path().join("old"))?;
        std::fs::write(&item, "other")?;
        assert!(matches!(
            selection.resolve(&mut stat("copy-9", "selected")),
            Err(FileError::Changed)
        ));
        Ok(())
    }

    #[test]
    fn receive_only_is_revoked_by_inbox_or_scope_changes() {
        let (inbox, _) = watch::channel(String::new());
        let (policy, _) = watch::channel(Some(FilePolicy::Ask));
        let make = || {
            QuickSession::new(
                9,
                QuickFiles::Receive,
                QuickFiles::Receive,
                inbox.subscribe(),
                policy.subscribe(),
            )
        };
        let grant = make();
        assert!(grant.active());
        assert!(!grant.allows(&FileRequest::ReadBlock { offset: 0 }));
        assert!(!grant.allows(&FileRequest::Delete {
            path: RelativePath::default()
        }));
        inbox.send_replace(String::from("new"));
        assert!(!grant.active());
        let grant = make();
        policy.send_replace(Some(FilePolicy::Full));
        assert!(!grant.active());
        assert_eq!(grant.advertised(), None);
    }
}
