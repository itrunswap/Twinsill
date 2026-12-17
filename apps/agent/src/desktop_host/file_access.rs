//! A desktop file manager has its own approval, mount and revocation lifetime.
//! Neither the desktop login nor a delivery manifest authorizes a filesystem.
use std::{
    path::Path,
    sync::Arc,
    time::{Duration, SystemTime, UNIX_EPOCH},
};

use axum::http::StatusCode;
use nexdesk_files::{FileAccessScope, Root};
use nexdesk_session::collaboration::Capabilities;
use tokio::{sync::watch, time::Instant};

use super::{Access, DesktopHost, LocalState};

#[derive(Clone)]
pub(crate) enum FilePolicy {
    Ask,
    Folder(String, Arc<Root>),
    Full,
    Unavailable,
}

impl FilePolicy {
    pub(crate) fn managed(scope: FileAccessScope, path: String) -> Result<Self, &'static str> {
        match scope {
            FileAccessScope::AskEachTime => Ok(Self::Ask),
            FileAccessScope::ShareRoot if path.is_empty() => Ok(Self::Ask),
            FileAccessScope::ShareRoot => {
                let root = Root::open(Path::new(&path)).map_err(|_| "share_root")?;
                Ok(Self::Folder(path, Arc::new(root)))
            }
            FileAccessScope::FullSystem => Ok(Self::Full),
        }
    }

    pub(super) fn binding(&self) -> Option<(FileAccessScope, String, Option<Arc<Root>>)> {
        match self {
            Self::Ask | Self::Unavailable => None,
            Self::Folder(path, root) => {
                Some((FileAccessScope::ShareRoot, path.clone(), Some(root.clone())))
            }
            Self::Full => Some((FileAccessScope::FullSystem, String::new(), None)),
        }
    }

    pub(super) fn label(&self) -> &str {
        match self {
            Self::Folder(path, _) => path,
            _ => "",
        }
    }
}

#[derive(Clone)]
pub(super) struct FileGrant {
    revision: watch::Receiver<Option<FilePolicy>>,
    pub(super) handoff: Option<watch::Receiver<()>>,
    root: Option<Arc<Root>>,
    expiry: Option<(SystemTime, Instant)>,
}

impl FileGrant {
    pub(super) fn new(revision: watch::Receiver<Option<FilePolicy>>) -> Self {
        Self {
            revision,
            handoff: None,
            root: None,
            expiry: None,
        }
    }

    pub(super) fn with_expiry(mut self, seconds: i64) -> Option<Self> {
        let end = UNIX_EPOCH.checked_add(Duration::from_secs(seconds.try_into().ok()?))?;
        let deadline = Instant::now().checked_add(end.duration_since(SystemTime::now()).ok()?)?;
        self.expiry = Some((end, deadline));
        Some(self)
    }

    pub(super) fn valid(&self) -> bool {
        !self.revision.has_changed().unwrap_or(true)
            && self
                .handoff
                .as_ref()
                .is_none_or(|stop| !stop.has_changed().unwrap_or(true))
            && self
                .expiry
                .is_none_or(|(end, limit)| SystemTime::now() < end && Instant::now() < limit)
    }

    pub(super) fn label(&self) -> String {
        self.root
            .as_ref()
            .map(|root| root.display_path(&Default::default()))
            .unwrap_or_default()
    }
}

impl Access {
    pub(super) fn valid_file_access(&self) -> bool {
        self.file_grant.as_ref().is_none_or(FileGrant::valid)
    }

    /// Resumes keep their original handles. Never rebuild a broader mount from
    /// a later configuration or resolve an untrusted path from the offer.
    pub(crate) async fn approved_root(&mut self, host: &DesktopHost) -> Option<Arc<Root>> {
        let Some(lease) = &mut self.file_grant else {
            return host.share();
        };
        if !lease.valid() {
            return None;
        }
        let policy = lease.revision.borrow().clone()?;
        let pinned = lease.root.clone();
        let root = tokio::task::spawn_blocking(move || {
            let root = match (pinned, policy) {
                (_, FilePolicy::Unavailable) => return None,
                (Some(root), _) | (None, FilePolicy::Folder(_, root)) => root,
                (None, FilePolicy::Full | FilePolicy::Ask) => {
                    Arc::new(Root::full_system(nexdesk_platform::file_volumes()).ok()?)
                }
            };
            root.shared_path_is_current().then_some(root)
        })
        .await
        .ok()??;
        if !lease.valid() {
            return None;
        }
        lease.root = Some(root.clone());
        Some(root)
    }
}

impl DesktopHost {
    pub(crate) fn offers_file_manager(&self, video: bool) -> bool {
        match self.file_policy.borrow().as_ref() {
            None => self.share().is_some(), // Standalone fixed-share agent.
            Some(FilePolicy::Unavailable) => false,
            Some(_) => !video,
        }
    }

    pub(crate) fn configure_files(&self, policy: FilePolicy) {
        if let Ok(mut local) = self.local.lock() {
            self.file_policy.send_replace(Some(policy));
            Self::retire_quick_files(&mut local);
            Self::close_file_managers(&mut local);
        }
    }

    pub(super) fn invalidate_files(&self) {
        if let Ok(mut local) = self.local.lock() {
            self.file_policy.send_modify(|_| {});
            Self::retire_quick_files(&mut local);
            Self::close_file_managers(&mut local);
        }
    }

    fn close_file_managers(local: &mut LocalState) {
        local.file_handoffs.clear();
        local.pending.retain(|_, pending| !pending.file_manager);
        local
            .active
            .retain(|_, active| active.access.file_grant.is_none());
        local
            .resume
            .retain(|_, resume| resume.access.file_grant.is_none());
    }

    pub(super) fn stop_file_access(&self, id: u64) {
        if let Ok(mut local) = self.local.lock() {
            local.file_handoffs.remove(&id);
            local.active.retain(|key, active| {
                active
                    .access
                    .file_grant
                    .as_ref()
                    .is_none_or(|grant| *key != id && grant.valid())
            });
            local.resume.retain(|_, resume| {
                resume
                    .access
                    .file_grant
                    .as_ref()
                    .is_none_or(|grant| resume.id != id && grant.valid())
            });
        }
    }

    /// Replace the mode-wide listener only after begin() put this grant under
    /// the active map lock. Global revocations remove it from the same map.
    pub(crate) fn watch_session(
        self: &Arc<Self>,
        id: u64,
        revoked: &mut watch::Receiver<u64>,
    ) -> Result<(), StatusCode> {
        let local = self
            .local
            .lock()
            .map_err(|_| StatusCode::SERVICE_UNAVAILABLE)?;
        let active = local.active.get(&id).ok_or(StatusCode::FORBIDDEN)?;
        *revoked = active.lifetime.subscribe();
        let Some(lease) = &active.access.file_grant else {
            return Ok(());
        };
        if let Some((end, limit)) = lease.expiry {
            let owner = Arc::downgrade(self);
            let mut stopped = revoked.clone();
            tokio::spawn(async move {
                loop {
                    let remaining = end
                        .duration_since(SystemTime::now())
                        .unwrap_or_default()
                        .min(limit.saturating_duration_since(Instant::now()));
                    if remaining.is_zero() {
                        if let Some(owner) = owner.upgrade() {
                            owner.stop_file_access(id);
                        }
                        break;
                    }
                    tokio::select! {
                        _ = stopped.changed() => break,
                        _ = tokio::time::sleep(remaining.min(Duration::from_secs(30))) => {}
                    }
                }
            });
        }
        Ok(())
    }
}

pub(super) fn manager_bits() -> Capabilities {
    Capabilities::FILE_READ.with(Capabilities::FILE_WRITE)
}
