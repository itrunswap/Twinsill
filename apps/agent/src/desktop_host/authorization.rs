//! Admission, interactive consent and resumption for one incoming request.

use super::*;

impl DesktopHost {
    // Existing desktop and resume tests exercise the status-only contract.
    #[cfg(test)]
    pub(crate) async fn authorize(
        &self,
        incoming: Incoming,
        token: Option<&str>,
    ) -> Result<(u64, Access), StatusCode> {
        self.authorize_request(incoming, token, &[])
            .await
            .map_err(|error| match error {
                ApprovalError::Status(status) => status,
                ApprovalError::Files(_)
                | ApprovalError::UserDeclined
                | ApprovalError::ApprovalTimeout => StatusCode::FORBIDDEN,
            })
    }

    pub(crate) async fn authorize_request(
        &self,
        incoming: Incoming,
        token: Option<&str>,
        delivery: &[(String, Option<u64>)],
    ) -> Result<(u64, Access), ApprovalError> {
        events::ready().await;
        self.authorize_with_store(incoming, token, Store::open, delivery)
            .await
    }

    pub(super) async fn authorize_with_store(
        &self,
        incoming: Incoming,
        token: Option<&str>,
        open_store: impl Fn() -> Result<Store, StoreError> + Clone + Send + 'static,
        delivery: &[(String, Option<u64>)],
    ) -> Result<(u64, Access), ApprovalError> {
        // Register before reading storage so revocation also wins against a
        // delayed trust lookup, unanswered prompt or pending handshake.
        let epoch = if let Some(controller) = &incoming.controller {
            let scope = incoming
                .remote
                .as_ref()
                .map_or("lan", |peer| peer.origin.as_str());
            let mut local = self
                .local
                .lock()
                .map_err(|_| StatusCode::SERVICE_UNAVAILABLE)?;
            local
                .controllers
                .retain(|_, sender| sender.receiver_count() > 0);
            Some(
                local
                    .controllers
                    .entry((scope.to_owned(), controller.encoded()))
                    .or_insert_with(|| watch::channel(()).0)
                    .subscribe(),
            )
        } else {
            None
        };
        let delivery_revision =
            (incoming.capabilities == Capabilities::FILE_DROP).then(|| self.inbox.subscribe());
        let changes = self.file_changes.subscribe();
        let quick_revision = incoming.quick_requested.then(|| QuickRevision {
            inbox: self.inbox.subscribe(),
            policy: self.file_policy.subscribe(),
        });
        let (id, mut access) = self
            .authorize_inner(
                incoming,
                token,
                open_store,
                delivery,
                epoch.clone(),
                quick_revision.clone(),
            )
            .await?;
        if !quick_revision.as_ref().is_some_and(QuickRevision::current) {
            access.quick_files = QuickFiles::Off;
        }
        access.quick_revision = quick_revision;
        access.allow_file_changes = access.capabilities.includes(Capabilities::FILE_WRITE)
            && *changes.borrow()
            && !changes.has_changed().unwrap_or(true)
            && (token.is_none() || access.allow_file_changes);
        if token.is_none() {
            access.delivery_revision = delivery_revision;
            access.controller_epoch = epoch;
        }
        if !access.valid_file_access() || revoked_controller(&access.controller_epoch) {
            return Err(StatusCode::FORBIDDEN.into());
        }
        Ok((id, access))
    }

    async fn authorize_inner(
        &self,
        incoming: Incoming,
        token: Option<&str>,
        open_store: impl Fn() -> Result<Store, StoreError> + Clone + Send + 'static,
        delivery: &[(String, Option<u64>)],
        controller_epoch: Option<watch::Receiver<()>>,
        quick_revision: Option<QuickRevision>,
    ) -> Result<(u64, Access), ApprovalError> {
        let Incoming {
            quick_requested,
            ip,
            request_input,
            can_input,
            capabilities,
            remote,
            controller,
            video_enabled,
        } = incoming;
        let shell_only = !video_enabled && capabilities.includes(Capabilities::SHELL);
        if shell_only
            && (capabilities != Capabilities::SHELL
                || request_input
                || can_input
                || remote.is_none()
                || token.is_some()
                || !delivery.is_empty())
        {
            return Err(StatusCode::FORBIDDEN.into());
        }
        let revision = self.file_policy.subscribe();
        let file_policy = revision.borrow().clone();
        let managed = file_policy.is_some();
        let requested = if video_enabled && managed {
            capabilities.without(file_access::manager_bits())
        } else {
            capabilities
        };
        let deny = |issue| {
            if video_enabled || shell_only {
                match issue {
                    FileSessionIssue::ApprovalTimeout => ApprovalError::ApprovalTimeout,
                    FileSessionIssue::Declined => ApprovalError::UserDeclined,
                    _ => ApprovalError::Status(StatusCode::FORBIDDEN),
                }
            } else {
                ApprovalError::Files(issue)
            }
        };
        let (allow_control, allowed) = *self.permissions.borrow();
        let can_input = video_enabled && can_input && allow_control;
        let grant = if request_input && can_input {
            Grant::Control
        } else {
            Grant::View
        };
        let capabilities = requested.intersection(allowed.with(Capabilities::SHELL));
        let capabilities = if can_input {
            capabilities
        } else {
            capabilities.without(Capabilities::TEXT)
        };
        let policy = *self.approval_policy.borrow();
        let quick_limit = if !quick_requested
            || !managed
            || grant != Grant::Control
            || requested.any_files()
            || requested.includes(Capabilities::SHELL)
            || !allowed.includes(Capabilities::FILE_DROP)
        {
            QuickFiles::Off
        } else if !matches!(file_policy, Some(FilePolicy::Unavailable))
            && (policy != ApprovalPolicy::PasswordAccess
                || (allowed.includes(Capabilities::FILE_READ)
                    && file_policy.as_ref().and_then(FilePolicy::binding).is_some()))
            && capabilities.includes(Capabilities::CLIPBOARD)
            && nexdesk_platform::Clipboard::media_supported()
        {
            QuickFiles::Both
        } else {
            QuickFiles::Receive
        };
        let id = self.next_request.fetch_add(1, Ordering::Relaxed);
        if let Some(token) = token {
            if token.len() != 43 {
                return Err(StatusCode::GONE.into());
            }
            let digest = token_digest(token);
            let mut local = self
                .local
                .lock()
                .map_err(|_| StatusCode::SERVICE_UNAVAILABLE)?;
            let now = Instant::now();
            local
                .resume
                .retain(|_, resume| resume.expires > now && resume.access.valid_file_access());
            let Some(resume) = local.resume.get(&digest) else {
                return Err(StatusCode::GONE.into());
            };
            if (remote.is_none() && resume.ip != ip)
                || resume.access.remote != remote
                || resume.access.controller.is_some() && resume.access.controller != controller
                || resume.access.video_enabled != video_enabled
                || resume.access.capabilities.includes(Capabilities::FILE_DROP)
                    != capabilities.includes(Capabilities::FILE_DROP)
                || !resume.access.permitted_by(*self.approval_policy.borrow())
            {
                return Err(StatusCode::GONE.into());
            }
            let mut access = resume.access.clone();
            let previous = access.capabilities;
            if !request_input || !can_input {
                access.input = Grant::View;
            }
            access.capabilities = access
                .capabilities
                .intersection(capabilities)
                .without(Capabilities::SHELL);
            if access.input != Grant::Control {
                access.capabilities = access.capabilities.without(Capabilities::TEXT);
            }
            // The new connection cannot inherit the previous clipboard or
            // per-connection decision, even during a concurrent revocation.
            access.quick_files = if access.approval == ApprovalPolicy::PasswordAccess
                && access.input == Grant::Control
            {
                access.quick_files.limited(quick_limit)
            } else {
                QuickFiles::Off
            };
            access.clipboard_media &= access.capabilities.includes(Capabilities::CLIPBOARD);
            if !access.capabilities.any_files() {
                access.files = None;
            } else if previous.without(access.capabilities).any_files() {
                access.files = Some(Arc::new(Mutex::new(TransferStore::default())));
            }
            let previous_id = resume.id;
            local.resume.remove(&digest);
            if let Some(lease) = &mut access.file_grant {
                let (stop, guard) = watch::channel(());
                lease.handoff = Some(guard);
                local
                    .file_handoffs
                    .retain(|_, stop| stop.receiver_count() > 0);
                local.file_handoffs.insert(previous_id, stop);
            }
            return Ok((id, access));
        }
        if !video_enabled && !shell_only && !capabilities.any_files() {
            return Err(ApprovalError::Files(FileSessionIssue::Disabled));
        }
        // The authenticated offer was checked before this point. Delivery
        // remains manifest-only even on a password-authorized connection.
        let delivery_only = capabilities.includes(Capabilities::FILE_DROP);
        let file_manager = managed && !video_enabled && !delivery_only && !shell_only;
        if file_manager && matches!(file_policy, Some(FilePolicy::Unavailable)) {
            return Err(deny(FileSessionIssue::ShareUnavailable));
        }
        let mut file_grant = file_manager.then(|| FileGrant::new(revision.clone()));
        let file_binding = file_policy
            .as_ref()
            .filter(|_| file_manager)
            .and_then(FilePolicy::binding);
        // Only the new policy can authorize a manager with a bound root or
        // receipt into the configured inbox. Never inherit a shell or prompt
        // for a missing/invalid root as though it were FullSystem.
        if managed
            && policy == ApprovalPolicy::PasswordAccess
            && !capabilities.includes(Capabilities::SHELL)
            && (video_enabled || file_binding.is_some() || (delivery_only && !delivery.is_empty()))
        {
            let mut approved = access(
                grant,
                capabilities,
                remote,
                controller,
                policy,
                video_enabled,
            );
            if video_enabled && grant == Grant::Control {
                approved.manager_scope =
                    Some((allowed.intersection(file_access::manager_bits()), revision));
            }
            approved.quick_files = quick_limit;
            approved.file_grant = file_grant;
            return Ok((id, approved));
        }
        if policy == ApprovalPolicy::Password
            && !file_manager
            && !delivery_only
            && !capabilities.includes(Capabilities::SHELL)
        {
            return Ok((
                id,
                access(
                    grant,
                    capabilities,
                    remote,
                    controller,
                    policy,
                    video_enabled,
                ),
            ));
        }
        if !video_enabled
            && !file_manager
            && !delivery_only
            && matches!(
                policy,
                ApprovalPolicy::Manual | ApprovalPolicy::TrustedDevices
            )
            && requested.any_files()
            && capabilities.includes(requested)
        {
            let local = self
                .local
                .lock()
                .map_err(|_| StatusCode::SERVICE_UNAVAILABLE)?;
            if let Some(desktop) = local.active.values().find(|active| {
                active.companion_for(ip, remote.as_ref(), controller.as_ref())
                    && active.access.capabilities.includes(requested)
            }) {
                return Ok((
                    id,
                    access(
                        Grant::View,
                        requested,
                        remote,
                        controller,
                        desktop.access.approval,
                        false,
                    ),
                ));
            }
        }
        let trust_devices = policy == ApprovalPolicy::TrustedDevices;
        let can_remember_files = self.persistent
            && trust_devices
            && file_binding.is_some()
            && capabilities.includes(Capabilities::FILE_READ);
        let can_enroll = (trust_devices && video_enabled && !delivery_only) || can_remember_files;
        let trusted_only = policy == ApprovalPolicy::TrustedOnly;
        let trust_epoch = self.revocation(remote.is_some());
        let scope = remote
            .as_ref()
            .map_or("lan", |identity| identity.origin.as_str());
        if self.persistent
            && (trust_devices || trusted_only)
            && let Some((kind, path, pinned)) = file_binding.clone()
            && let Some(identity) = controller.clone()
        {
            let mode = scope.to_owned();
            let open_store = open_store.clone();
            let stored = tokio::task::spawn_blocking(move || {
                open_store()?.file_controller_grant(
                    &mode,
                    &identity,
                    kind,
                    &path,
                    pinned.as_deref(),
                )
            })
            .await;
            if let Ok(Ok(Some((permitted, expiry)))) = stored
                && let granted = permitted.intersection(capabilities)
                && granted.includes(Capabilities::FILE_READ)
                && let Some(lease) = file_grant.clone().and_then(|g| g.with_expiry(expiry))
                && lease.valid()
            {
                let mut approved = access(Grant::View, granted, remote, controller, policy, false);
                approved.file_grant = Some(lease);
                return Ok((id, approved));
            }
        }
        if self.persistent
            && !file_manager
            && !delivery_only
            && !capabilities.includes(Capabilities::SHELL)
            && (trust_devices || trusted_only)
            && let Some(identity) = controller.clone()
        {
            let mode = scope.to_owned();
            let open_store = open_store.clone();
            let stored = tokio::task::spawn_blocking(move || {
                open_store().and_then(|store| store.session_grant(&mode, &identity))
            })
            .await;
            if let Ok(Ok(Some((control, permitted, clipboard_media, quick_files)))) = stored
                && (grant == Grant::View || control)
                && permitted.includes(capabilities)
            {
                let mut accepted = access(
                    grant,
                    capabilities,
                    remote,
                    controller,
                    policy,
                    video_enabled,
                );
                accepted.quick_files = quick_files.limited(quick_limit);
                accepted.clipboard_media &= clipboard_media;
                // In trusted-only mode a fresh request would be refused without
                // a prompt. Preserve this restriction across view resumes.
                accepted.trusted_view_only = video_enabled && trusted_only && !control;
                return Ok((id, accepted));
            }
        }
        if trusted_only {
            return Err(deny(FileSessionIssue::TrustedOnly));
        }
        let ask_file_access = file_manager && matches!(file_policy, Some(FilePolicy::Ask));
        let (send, receive) = oneshot::channel();
        {
            let mut local = self
                .local
                .lock()
                .map_err(|_| StatusCode::SERVICE_UNAVAILABLE)?;
            if revoked_controller(&controller_epoch) {
                return Err(StatusCode::FORBIDDEN.into());
            }
            let current = *self.approval_policy.borrow();
            if current == ApprovalPolicy::TrustedOnly {
                return Err(deny(FileSessionIssue::TrustedOnly));
            }
            // A concurrent settings change can retire the old prompt before
            // this request is registered. Do not enqueue it under a new rule.
            if (file_manager || delivery_only) && current != policy {
                return Err(StatusCode::FORBIDDEN.into());
            }
            if file_grant.as_ref().is_some_and(|lease| !lease.valid()) {
                return Err(deny(FileSessionIssue::ShareUnavailable));
            }
            local.pending.insert(
                id,
                PendingApproval {
                    directory: remote.is_some(),
                    controller_epoch: controller_epoch.clone(),
                    file_manager,
                    delivery_only,
                    confirm_file_access: ask_file_access,
                    send,
                },
            );
        }
        let _prompt = Prompt { owner: self, id };
        let displays = video_enabled
            && matches!(
                self.capture(),
                Some(CaptureTarget::Source {
                    kind: CaptureKind::Screen,
                    ..
                })
            );
        let mut event = json!({"event":"request", "request":id, "peer":ip.to_string(),
            "request_input":request_input, "can_input":can_input, "displays":displays, "capabilities":capabilities,
            "mode": if remote.is_some() {"id"} else {"lan"}, "video_enabled": video_enabled});
        if video_enabled
            && request_input
            && !can_input
            && let Some(notice) = self.input_notice(displays, Some(InputRestriction::Unavailable))
        {
            event["input_notice"] = json!(notice);
        }
        if quick_limit != QuickFiles::Off {
            event["quick_limit"] = json!(quick_limit);
        }
        if !delivery.is_empty() {
            event["delivery"] = json!(delivery);
            event["inbox"] = json!(self.inbox());
        } else if file_manager && let Some(files) = file_policy {
            event["share"] = json!(files.label());
            event["ask_file_access"] = json!(ask_file_access);
            event["can_remember_files"] = json!(can_remember_files && controller.is_some());
        } else if !video_enabled
            && !shell_only
            && let Some(root) = self.share()
        {
            // This label is local only. An empty display path represents all mounts.
            event["share"] = json!(root.display_path(&Default::default()));
        }
        if can_enroll && let Some(identity) = &controller {
            event["controller"] = json!(identity.encoded());
        }
        report(event);
        let approval = match tokio::time::timeout(CONSENT_TIME, receive).await {
            Ok(Ok(approval)) => approval,
            // A prompt withdrawn by the host is neither a timeout nor an explicit denial.
            Ok(Err(_)) => return Err(StatusCode::FORBIDDEN.into()),
            Err(_) => return Err(deny(FileSessionIssue::ApprovalTimeout)),
        };
        let input = match approval.decision {
            Decision::Deny => return Err(deny(FileSessionIssue::Declined)),
            Decision::Control => grant,
            Decision::View => Grant::View,
        };
        let mut accepted = approval.capabilities.intersection(capabilities);
        if input != Grant::Control {
            accepted = accepted.without(Capabilities::TEXT);
        }
        if !video_enabled && !accepted.any_files() && accepted != Capabilities::SHELL {
            return Err(deny(FileSessionIssue::Declined));
        }
        let quick_files = if input == Grant::Control {
            let grant = approval.quick_files.limited(quick_limit);
            if accepted.includes(Capabilities::CLIPBOARD) {
                grant
            } else {
                grant.limited(QuickFiles::Receive)
            }
        } else {
            QuickFiles::Off
        };
        if can_enroll
            && approval.remember_controller
            && let Some(identity) = controller.clone()
        {
            let mode = scope.to_owned();
            let changes = self.trust_changes.clone();
            let lease = file_grant.clone();
            let saved = tokio::task::spawn_blocking(move || {
                let _guard = changes
                    .lock()
                    .map_err(|_| nexdesk_store::StoreError::Invalid)?;
                if trust_epoch.has_changed().unwrap_or(true)
                    || revoked_controller(&controller_epoch)
                    || lease.as_ref().is_some_and(|grant| !grant.valid())
                {
                    return Err(StoreError::Invalid);
                }
                let store = open_store()?;
                if let Some((kind, path, pinned)) = file_binding {
                    return store
                        .trust_file_controller(
                            &mode,
                            &identity,
                            kind,
                            &path,
                            pinned.as_deref(),
                            accepted,
                        )
                        .map(Some);
                }
                store
                    .trust_session_checked(
                        &mode,
                        &identity,
                        input == Grant::Control,
                        accepted
                            .without(Capabilities::SHELL)
                            .without(file_access::manager_bits()),
                        nexdesk_platform::Clipboard::media_supported(),
                        |settings| {
                            if quick_revision
                                .as_ref()
                                .is_some_and(|revision| revision.matches(settings))
                            {
                                quick_files
                            } else {
                                QuickFiles::Off
                            }
                        },
                    )
                    .map(|_| None)
            })
            .await;
            match saved {
                Ok(Ok(Some(end))) => {
                    file_grant = Some(
                        file_grant
                            .and_then(|lease| lease.with_expiry(end))
                            .ok_or(StatusCode::FORBIDDEN)?,
                    );
                }
                Ok(Ok(None)) => {}
                _ => report(json!({"event":"issue", "code":"trust_store"})),
            }
        }
        let mut granted = access(
            input,
            accepted,
            remote,
            controller,
            ApprovalPolicy::Manual,
            video_enabled,
        );
        granted.quick_files = quick_files;
        granted.file_grant = file_grant;
        if !delivery.is_empty() && accepted == Capabilities::FILE_DROP {
            granted.save_to = approval.save_to.filter(|path| !path.is_empty());
        }
        Ok((id, granted))
    }
}
