use std::{
    io,
    net::{SocketAddr, SocketAddrV4},
    path::Path,
    sync::{Arc, atomic::Ordering},
    time::Duration,
};

use nexdesk_directory::ServerOrigin;
use nexdesk_files::Root;
use nexdesk_session::discovery::{Advertisement, advertise};
use nexdesk_store::{ApprovalPolicy, DesktopPreferences, FileAccessScope, Store};
use serde::Deserialize;
use serde_json::json;
use tokio::{net::TcpListener, sync::watch};

use crate::{
    desktop_host::{DesktopHost, FilePolicy, probe_capture_target, report},
    directory_host,
    server::{Host, serve_http},
};

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct ReceiverSettings {
    pub request: u64,
    pub settings: DesktopPreferences,
    pub default_directory: String,
    pub lan_address: Option<String>,
    pub source: String,
    pub save: bool,
}

#[derive(Default)]
pub(crate) struct ManagedReceivers {
    lan: Option<Receiver<SocketAddr>>,
    discovery: Option<watch::Sender<Option<SocketAddrV4>>>,
    directory: Option<Receiver<DirectoryReceiver>>,
    share: Option<(FileAccessScope, String)>,
    source: Option<String>,
    last_result: Option<(u64, serde_json::Value)>,
}

impl Drop for ManagedReceivers {
    fn drop(&mut self) {
        if let Some(discovery) = &self.discovery {
            discovery.send_replace(None);
        }
    }
}

struct Receiver<T> {
    value: T,
    close: watch::Sender<bool>,
}

impl<T> Drop for Receiver<T> {
    fn drop(&mut self) {
        self.close.send_replace(true);
    }
}

struct DirectoryReceiver {
    origin: ServerOrigin,
    allow_shell: bool,
    generation: u64,
    enrollment: Arc<directory_host::Enrollment>,
}

impl ManagedReceivers {
    pub(crate) fn enroll(
        &self,
        generation: u64,
        origin: &str,
        key: zeroize::Zeroizing<String>,
    ) -> bool {
        self.directory.as_ref().is_some_and(|receiver| {
            let link = &receiver.value;
            link.generation == generation
                && link.origin.as_str() == origin
                && link.enrollment.submit(key)
        })
    }

    pub(crate) async fn refresh_source(
        &mut self,
        desktop: &DesktopHost,
        request: u64,
        source: String,
    ) {
        let selection = source.clone();
        let result = tokio::task::spawn_blocking(move || probe_capture_target(&selection)).await;
        let error = match result {
            Ok(Err("recording_denied")) => {
                desktop.deny_capture();
                self.source = None;
                Some("recording_denied")
            }
            Err(_) | Ok(Err(_)) => Some("discovery"),
            Ok(Ok(target)) if !desktop.refresh_capture(target) => Some("busy"),
            Ok(Ok(target)) => {
                // An unavailable display must be validated again on the next attempt.
                self.source = (target.is_some() || source.is_empty()).then_some(source);
                self.source.is_none().then_some("source")
            }
        };
        report(json!({"event":"settings_result", "request":request, "error":error}));
    }

    pub(crate) async fn apply(
        &mut self,
        desktop: &DesktopHost,
        host: &Arc<Host>,
        request: ReceiverSettings,
    ) {
        let id = request.request;
        let response = match self.configure(desktop, host, request).await {
            Ok(status) => status,
            Err(error) => json!({"event":"settings_result", "request":id, "error":error}),
        };
        self.last_result = Some((id, response.clone()));
        report(response);
    }

    pub(crate) fn settings_status(&self, request: u64) -> Option<serde_json::Value> {
        // Serialize readback with configuration commands. A late read must
        // never acknowledge a different revision or revive a failed listener.
        let (id, result) = self.last_result.as_ref()?;
        if *id != request {
            return None;
        }
        let mut status = result.clone();
        if status["endpoint"].is_string()
            && self.lan.as_ref().is_none_or(|lan| lan.close.is_closed())
        {
            status["endpoint"] = serde_json::Value::Null;
            status["lan_issue"] = json!("listen");
        }
        Some(status)
    }

    async fn configure(
        &mut self,
        desktop: &DesktopHost,
        host: &Arc<Host>,
        request: ReceiverSettings,
    ) -> Result<serde_json::Value, &'static str> {
        let settings = request.settings.validated().map_err(|_| "invalid")?;
        let origin = settings
            .active_origin(&request.default_directory)
            .map_err(|_| "directory")?
            .filter(|_| !settings.id_receive_disabled);
        let address = if settings.lan_allowed {
            request
                .lan_address
                .as_deref()
                .map(|address| settings.lan_endpoint(address))
                .transpose()
                .map_err(|_| "address")?
        } else {
            None
        };
        let replace_lan = self.lan.as_ref().map(|lan| lan.value) != address
            || self.lan.as_ref().is_some_and(|lan| lan.close.is_closed());
        let mut lan_issue = (settings.lan_allowed && address.is_none()).then_some("address");
        let listener = if let Some(address) = address.filter(|_| replace_lan) {
            match TcpListener::bind(address).await {
                Ok(listener) => Some(listener),
                Err(error) => {
                    let issue = if error.kind() == io::ErrorKind::AddrInUse {
                        "port_in_use"
                    } else {
                        "listen"
                    };
                    if request.save {
                        return Err(issue);
                    }
                    lan_issue = Some(issue);
                    None
                }
            }
        } else {
            None
        };

        let save = request.save;
        let scope = settings.file_access_scope;
        let share = (
            scope,
            if scope == FileAccessScope::ShareRoot {
                settings.share_root.clone()
            } else {
                String::new()
            },
        );
        let replace_share = self.share.as_ref() != Some(&share);
        let narrowing_share = scope == FileAccessScope::ShareRoot && replace_share;
        let source = request.source;
        let new_source = (self.source.as_ref() != Some(&source)).then(|| source.clone());
        let (settings, probe, share, share_issue) = tokio::task::spawn_blocking(move || {
            let target = new_source.as_deref().map(probe_capture_target);
            let mut warning = None;
            let share = if replace_share {
                // A missing configured folder is never equivalent to a blank
                // legacy preference. Mounts are opened only after approval.
                let root = FilePolicy::managed(scope, share.1);
                match root {
                    Ok(root) => Some(root),
                    Err(error) if !save || narrowing_share => {
                        warning = Some(error);
                        Some(FilePolicy::Unavailable)
                    }
                    Err(error) => return Err(error),
                }
            } else {
                None
            };
            if save {
                let store = Store::open().map_err(|_| "storage")?;
                // An offline inbox cannot block revoking an unrelated file
                // manager permission or changing the shared folder.
                if store
                    .desktop_preferences()
                    .map_err(|_| "storage")?
                    .download_root
                    != settings.download_root
                {
                    open_share(&settings.download_root).map_err(|_| "download_root")?;
                }
                let settings = store
                    .save_desktop_preferences(settings)
                    .map_err(|_| "storage")?;
                Ok((settings, target, share, warning))
            } else {
                Ok((settings, target, share, warning))
            }
        })
        .await
        .map_err(|_| "unavailable")??;
        // Never keep a previous, different display when a new selection fails.
        let source_issue = probe.and_then(Result::err);
        let target = probe.map(Result::unwrap_or_default);
        if target.is_some() {
            self.source = (target.flatten().is_some() || source.is_empty()).then_some(source);
        }
        if share.is_some() {
            self.share = share_issue.is_none().then(|| {
                (
                    scope,
                    if scope == FileAccessScope::ShareRoot {
                        settings.share_root.clone()
                    } else {
                        String::new()
                    },
                )
            });
        }
        desktop.configure_shared(target, None);
        if let Some(policy) = share {
            desktop.configure_files(policy);
        }
        desktop.configure_inbox(&settings.download_root);
        desktop.configure_permissions(settings.permissions);
        #[cfg(any(windows, target_os = "macos"))]
        nexdesk_media::prefer_private_capture(settings.privacy_allowed & 1 != 0);
        desktop
            .virtual_display
            .send_replace(settings.allow_virtual_display);
        desktop.privacy.send_replace(settings.privacy_allowed);
        desktop.configure_approval(settings.approval_policy);
        desktop.configure_encoding(settings.video.encoding);
        if self.discovery.is_none()
            && let Some(metadata) = host.advertisement
        {
            let (sender, target) = watch::channel(None);
            tokio::spawn(discoverable(metadata, target));
            self.discovery = Some(sender);
        }
        if replace_lan && (listener.is_some() || address.is_none()) {
            self.lan = None;
            host.clear_challenges(false);
            desktop.clear_resume(false);
            if let Some((listener, address)) = listener.zip(address) {
                let (close, closed) = watch::channel(false);
                let owner = host.clone();
                let discovery = self.discovery.clone();
                tokio::spawn(async move {
                    if serve_http(listener, owner, closed).await.is_err() {
                        if let (Some(sender), SocketAddr::V4(address)) = (discovery, address) {
                            sender.send_if_modified(|target| {
                                if *target != Some(address) {
                                    return false;
                                }
                                *target = None;
                                true
                            });
                        }
                        report(json!({"event":"lan_issue", "endpoint":address, "error":"listen"}));
                    }
                });
                self.lan = Some(Receiver {
                    value: address,
                    close,
                });
            }
        }
        let active_lan = self.lan.as_ref().filter(|lan| !lan.close.is_closed());
        if let Some(sender) = &self.discovery {
            let advertised = active_lan
                .filter(|_| !settings.lan_discovery_disabled)
                .and_then(|lan| match lan.value {
                    SocketAddr::V4(address) if nexdesk_core::local_ipv4(*address.ip()) => {
                        Some(address)
                    }
                    _ => None,
                });
            sender.send_if_modified(|target| {
                if *target == advertised {
                    return false;
                }
                *target = advertised;
                true
            });
        }

        let allow_shell = settings.allow_shell
            && settings.approval_policy != ApprovalPolicy::TrustedOnly
            && origin.is_some()
            && crate::shell::ordinary_user();
        let directory_changed = self.directory.as_ref().map(|link| &link.value.origin)
            != origin.as_ref()
            || self
                .directory
                .as_ref()
                .is_some_and(|link| link.value.allow_shell != allow_shell);
        if directory_changed {
            self.directory = None;
            host.clear_challenges(true);
            desktop.revoke_mode(true);
            host.allow_shell.store(allow_shell, Ordering::Release);
            if let Some(origin) = origin {
                let (close, closed) = watch::channel(false);
                let generation = request.request;
                let enrollment = Arc::new(directory_host::Enrollment::default());
                tokio::spawn(directory_host::run(
                    host.clone(),
                    origin.clone(),
                    closed,
                    Some((generation, enrollment.clone())),
                ));
                self.directory = Some(Receiver {
                    value: DirectoryReceiver {
                        origin,
                        allow_shell,
                        generation,
                        enrollment,
                    },
                    close,
                });
            }
        }

        Ok(json!({
            "event":"settings_result", "request":request.request, "settings":settings,
            "endpoint":active_lan.map(|lan| lan.value.to_string()),
            "directory":self.directory.as_ref().map(|link| link.value.origin.as_str()),
            "generation":self.directory.as_ref().map(|link| link.value.generation),
            "lan_issue":lan_issue, "share_issue":share_issue,
            "source_issue":source_issue.or_else(|| self.source.is_none().then_some("source")),
        }))
    }
}

async fn discoverable(metadata: Advertisement, mut target: watch::Receiver<Option<SocketAddrV4>>) {
    loop {
        let desired = *target.borrow_and_update();
        let Some(endpoint) = desired else {
            if target.changed().await.is_err() {
                return;
            }
            continue;
        };
        tokio::select! {
            biased;
            change = target.changed() => {
                if change.is_err() { return; }
                continue;
            }
            _ = advertise(endpoint, metadata) => {}
        }
        // Rebind after a port conflict or an interface change without disturbing the LAN session.
        tokio::select! {
            biased;
            change = target.changed() => {
                if change.is_err() { return; }
            }
            _ = tokio::time::sleep(Duration::from_secs(2)) => {}
        }
    }
}

fn open_share(path: &str) -> Result<Option<Arc<Root>>, &'static str> {
    if path.is_empty() {
        return Ok(None);
    }
    let root = Root::open(Path::new(path)).map_err(|_| "share_root")?;
    Ok(Some(Arc::new(root)))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn readback_is_scoped_to_the_write_and_reports_a_stopped_listener() {
        let (close, listener) = watch::channel(false);
        let endpoint = SocketAddr::from(([127, 0, 0, 1], 53980));
        let reply =
            json!({"event":"settings_result","request":17,"endpoint":endpoint,"generation":3});
        let receivers = ManagedReceivers {
            lan: Some(Receiver {
                value: endpoint,
                close,
            }),
            last_result: Some((17, reply.clone())),
            directory: None,
            share: None,
            source: None,
            discovery: None,
        };
        assert_eq!(receivers.settings_status(16), None);
        assert_eq!(receivers.settings_status(17), Some(reply));
        drop(listener);
        let state = receivers.settings_status(17).unwrap();
        assert!(state["endpoint"].is_null());
        assert_eq!(state["lan_issue"], "listen");
        assert_eq!(state["generation"], 3);
    }
}

#[cfg(test)]
mod enrollment_tests {
    use super::*;

    #[test]
    fn enrollment_is_one_shot_and_bound_to_active_directory() {
        let prompt = Arc::new(directory_host::Enrollment::default());
        let origin: ServerOrigin = "https://example.test".parse().unwrap();
        let mut state = ManagedReceivers::default();
        state.directory.replace(Receiver {
            value: DirectoryReceiver {
                origin: origin.clone(),
                generation: 7,
                allow_shell: false,
                enrollment: prompt.clone(),
            },
            close: watch::channel(false).0,
        });
        let input = || zeroize::Zeroizing::new("temporary".to_string());
        assert!(!state.enroll(7, origin.as_str(), input()));
        let mut response = prompt.prompt();
        assert!(!state.enroll(6, origin.as_str(), input()));
        assert!(!state.enroll(7, "https://other.test", input()));
        assert!(state.enroll(7, origin.as_str(), input()));
        assert!(!state.enroll(7, origin.as_str(), input()));
        assert_eq!(response.try_recv().unwrap().as_str(), "temporary");
    }
}
