use std::{
    net::{IpAddr, SocketAddr},
    sync::{Arc, atomic::Ordering},
    time::{Duration, Instant},
};

use axum::{
    Extension, Json,
    extract::{ConnectInfo, OriginalUri, State},
    http::{HeaderMap, StatusCode, header},
};
use nexdesk_core::{NativeVideoIssue, TransportPreference};
use nexdesk_directory::{IceConfiguration, RemoteIdentity};
use nexdesk_media::{
    CaptureKind, CaptureRegion, CaptureTarget, ControlPipe, DesktopMediaSettings, DesktopPipes,
    HostPeer, IceOptions, PeerConnectionState, capture_sources,
};
use nexdesk_platform::{
    AudioCapture, Input, InputError, InputLease, Monitor, NativeInput, Region, screen_region,
};
use nexdesk_session::{
    DesktopAnswer, DesktopOffer, FileTransferPeer,
    collaboration::{Capabilities, Problem},
    control::{
        Action, ActionKind, ControlMessage, DesktopState, Display, EndReason, Grant, INPUT_SILENCE,
        LEGACY_DESKTOP_DIMENSION, MAX_DESKTOP_DIMENSION, RECOVERY_GRACE, SessionSecurity,
    },
    ice_options,
    native_ice::{NativeDiagnostics, PendingNative},
    pairing::{LoginConfirmation, NativeSessionKey, ProtectedAnswer, ProtectedOffer, SignalKey},
    transport::{
        FileSessionIssue, NATIVE_DESCRIPTION, NativeCandidates, NativeFallbackReason,
        TransportCapabilities, TransportRejection,
    },
};
use tokio::sync::watch;
use zeroize::Zeroizing;

mod input;
use input::{DispatchError, SessionInput, TextInput};

use crate::{
    collaboration::{Collaboration, SessionAlive},
    desktop_host::{ApprovalError, DesktopHost, Incoming, InputRestriction, SessionSlot, report},
    file_service::FileService,
    server::{Host, LoginRoute},
};

const CONNECT_TIME: Duration = Duration::from_secs(12);

// One local attempt spans gathering, route selection and media startup. Never
// put peer identities, addresses, SDP, or dependency error messages on this path.
struct SessionTrace {
    diagnostics: NativeDiagnostics,
    request: u64,
    engine: TransportPreference,
    video: bool,
    start: Instant,
}

impl SessionTrace {
    fn mark(&self, stage: &'static str) {
        let elapsed = self.start.elapsed().as_millis();
        self.diagnostics.note(
            stage,
            format!(
                "host {:?} video={} elapsed_ms={elapsed}",
                self.engine, self.video
            ),
        );
        report(serde_json::json!({
            "event": "session_stage", "request": self.request, "stage": stage,
            "engine": self.engine, "video_enabled": self.video, "elapsed_ms": elapsed,
        }));
    }

    #[cfg(any(feature = "webrtc", windows, target_os = "macos"))]
    fn media_error(&self, error: &nexdesk_media::MediaError) {
        use nexdesk_media::MediaError;
        self.mark(match error {
            MediaError::CaptureUnavailable => "capture_unavailable",
            MediaError::CaptureWorker(_) => "capture_worker_failed",
            MediaError::CodecUnavailable => "no_common_codec",
            MediaError::IceTimeout => "ice_timeout",
            _ => "media_start_failed",
        });
    }
}

pub(crate) async fn finish(
    State(host): State<Arc<Host>>,
    ConnectInfo(source): ConnectInfo<SocketAddr>,
    OriginalUri(uri): OriginalUri,
    Extension(closed): Extension<watch::Receiver<bool>>,
    headers: HeaderMap,
    Json(request): Json<LoginConfirmation>,
) -> Result<Json<ProtectedAnswer>, StatusCode> {
    if headers.contains_key(header::ORIGIN) {
        return Err(StatusCode::FORBIDDEN);
    }
    finish_session(
        host,
        source.ip().to_canonical(),
        OfferRequest::Pair(request),
        uri.path() == "/m3/pair/finish",
        None,
        closed,
    )
    .await
    .map(Json)
}

pub(crate) struct DirectorySession {
    pub remote: RemoteIdentity,
    pub flow: String,
    pub ice: IceConfiguration,
}

pub(crate) enum OfferRequest {
    Pair(LoginConfirmation),
    Authenticated(ProtectedOffer),
}

struct NativeAnswer {
    local: PendingNative,
    remote: NativeCandidates,
    key: NativeSessionKey,
}

enum HostTransport {
    Native(Box<NativeAnswer>),
    #[cfg(feature = "webrtc")]
    WebRtc(Box<(HostPeer, DesktopPipes)>),
}

pub(crate) async fn finish_session(
    host: Arc<Host>,
    ip: IpAddr,
    request: OfferRequest,
    extended: bool,
    directory: Option<DirectorySession>,
    mut closed: watch::Receiver<bool>,
) -> Result<ProtectedAnswer, StatusCode> {
    let desktop = host.desktop.clone().ok_or(StatusCode::NOT_FOUND)?;
    let mut revoked = desktop.revocation(directory.is_some());
    let epoch = *revoked.borrow();
    let mut shutdown = host.shutdown.clone();
    if *shutdown.borrow() || *closed.borrow() || closed.has_changed().is_err() {
        return Err(StatusCode::SERVICE_UNAVAILABLE);
    }
    let route = directory.as_ref().map_or_else(
        || LoginRoute::desktop(extended),
        |session| LoginRoute::Directory(session.flow.clone()),
    );
    let (login, request) = match request {
        OfferRequest::Pair(request) => {
            let (proof, offer) = request.split();
            let pending = host.take_challenge(ip, &route, &proof.id)?;
            (
                tokio::task::spawn_blocking(move || pending.authenticate(proof))
                    .await
                    .map_err(|_| StatusCode::SERVICE_UNAVAILABLE)?
                    .map_err(|_| StatusCode::UNAUTHORIZED)?,
                offer,
            )
        }
        OfferRequest::Authenticated(offer) => {
            (host.take_authenticated(ip, &route, &offer.id)?, offer)
        }
    };
    let dimension_limit = if login.scoped() {
        MAX_DESKTOP_DIMENSION
    } else {
        LEGACY_DESKTOP_DIMENSION
    };
    let native_key = login.native_session_key();
    let challenge = request.id.clone();
    let (clear, key, binding) = login
        .open_bound(request)
        .map_err(|_| StatusCode::UNAUTHORIZED)?;
    let clear = Zeroizing::new(clear);
    let mut offer: DesktopOffer =
        serde_json::from_str(&clear).map_err(|_| StatusCode::BAD_REQUEST)?;
    let controller = offer
        .controller_proof
        .take()
        .zip(binding.as_ref())
        .map(|(proof, binding)| proof.verify(binding, &challenge, &offer))
        .transpose()
        .map_err(|_| StatusCode::UNAUTHORIZED)?
        .flatten();
    let file_identity = controller.as_ref().map(|id| id.encoded());
    let remote = directory.as_ref().map(|session| &session.remote);
    if offer.capabilities.is_some() != extended || offer.remote.as_ref() != remote {
        return Err(StatusCode::BAD_REQUEST);
    }
    let video_enabled = offer.video_enabled;
    let file_parent = offer.file_parent().map_err(|_| StatusCode::BAD_REQUEST)?;
    let drop_only = offer.capabilities == Some(Capabilities::FILE_DROP);
    if (drop_only
        && (file_parent.is_some()
            || !nexdesk_files::TransferStore::valid_delivery(&offer.delivery)))
        || (!drop_only && !offer.delivery.is_empty())
    {
        return Err(StatusCode::BAD_REQUEST);
    }
    if (video_enabled
        && offer
            .capabilities
            .is_some_and(|caps| caps.includes(Capabilities::FILE_DROP)))
        || (!video_enabled
            && (offer.request_input
                || !offer
                    .capabilities
                    .is_some_and(Capabilities::is_file_request)))
    {
        return Err(StatusCode::BAD_REQUEST);
    }
    // The authenticated offer describes exactly one legal transport. Resolve
    // it before any prompt, display probe or reservation. An explicit choice
    // on either side must never be overridden by the other's auto policy.
    let extension = TransportCapabilities::from_sdp(&offer.sdp);
    let Some(engine) = TransportCapabilities::offered_engine(&offer.sdp, extension.as_ref()) else {
        return Err(StatusCode::BAD_REQUEST);
    };
    if host
        .forced_transport()
        .await?
        .is_some_and(|forced| forced != engine)
        || (engine == TransportPreference::NativeUdp && !TransportPreference::NATIVE_SUPPORTED)
    {
        return reject_transport(key, remote, TransportRejection::EngineMismatch);
    }
    if engine == TransportPreference::WebRtc && !cfg!(feature = "webrtc") {
        return reject_transport(key, remote, TransportRejection::WebRtcUnavailable);
    }
    let mut slot = desktop.reserve(video_enabled)?;
    let mut capture = desktop.capture_changes();
    let target = *capture.borrow();
    #[cfg(target_os = "macos")]
    if video_enabled
        && matches!(target, None | Some(CaptureTarget::Source { .. }))
        && matches!(
            tokio::task::spawn_blocking(nexdesk_platform::screen_recording_allowed).await,
            Ok(false)
        )
    {
        return reject_transport(
            key,
            remote,
            TransportRejection::Native(NativeFallbackReason::RemoteVideo(
                NativeVideoIssue::ScreenRecordingDenied,
            )),
        );
    }
    let target = match (video_enabled, target) {
        (true, Some(target)) => target,
        (true, None) => {
            if engine == TransportPreference::NativeUdp {
                return reject_transport(
                    key,
                    remote,
                    TransportRejection::Native(NativeFallbackReason::RemoteVideo(
                        NativeVideoIssue::NoDisplay,
                    )),
                );
            }
            return reject_transport(key, remote, TransportRejection::CaptureUnavailable);
        }
        (false, _) => CaptureTarget::Pattern,
    };
    let mut media_settings = DesktopMediaSettings {
        capture: target,
        extended,
        audio: false,
        video_enabled,
        encoding: desktop.encoding(),
        start_paused: false,
    };
    let native_request = if engine == TransportPreference::NativeUdp {
        if video_enabled {
            // Managed preferences are shared with WebRTC. Do not overwrite
            // them when choosing a compatible encoder for this session.
            if let Some(encoding) = &mut media_settings.encoding {
                native_encoding(encoding);
            }
            if let Some(issue) = host.media.native_video_issue(&media_settings) {
                return reject_transport(
                    key,
                    remote,
                    TransportRejection::Native(NativeFallbackReason::RemoteVideo(issue)),
                );
            }
        }
        let Some((remote_candidates, native_key)) = extension
            .as_ref()
            .and_then(TransportCapabilities::native_candidates)
            .cloned()
            .zip(native_key)
            .filter(|_| TransportPreference::NATIVE_SUPPORTED)
        else {
            return reject_transport(
                key,
                remote,
                TransportRejection::Native(NativeFallbackReason::RemoteUnsupported),
            );
        };
        Some((remote_candidates, native_key))
    } else {
        None
    };
    // Check policy before touching either directory. A disabled file operation
    // must not trigger a picker, reveal directory availability or prompt.
    if !video_enabled && !desktop.allows_files(offer.capabilities.unwrap_or_default()) {
        return reject_file(key, remote, &offer, FileSessionIssue::Disabled);
    }
    let wants_input =
        video_enabled && offer.request_input && desktop.allows_control() && is_screen(target);
    let (input, supports_modes, audio_supported) = if video_enabled {
        tokio::task::spawn_blocking(move || {
            let input = wants_input.then(|| NativeInput::open().ok()).flatten();
            (
                input,
                monitor_for_capture(target).is_some(),
                AudioCapture::supported(),
            )
        })
        .await
        .map_err(|_| StatusCode::SERVICE_UNAVAILABLE)?
    } else {
        (None, false, false)
    };
    let mut available = if video_enabled {
        Capabilities::CLIPBOARD
    } else {
        Capabilities::default()
    };
    if audio_supported {
        available = available.with(Capabilities::AUDIO);
    }
    if drop_only {
        available = Capabilities::FILE_DROP;
    } else if desktop.offers_file_manager(video_enabled) {
        available = available
            .with(Capabilities::FILE_READ)
            .with(Capabilities::FILE_WRITE);
    }
    if supports_modes {
        available = available.with(Capabilities::DISPLAY);
    }
    if input.is_some() && cfg!(any(windows, target_os = "macos")) {
        available = available.with(Capabilities::TEXT);
    }
    if video_enabled && remote.is_some() && host.allow_shell.load(Ordering::Acquire) {
        available = available.with(Capabilities::SHELL);
    }
    let requested = offer
        .capabilities
        .unwrap_or_default()
        .intersection(available);
    if !video_enabled && !requested.any_files() {
        let issue = if drop_only {
            FileSessionIssue::ReceiveUnavailable
        } else {
            FileSessionIssue::ShareUnavailable
        };
        return reject_file(key, remote, &offer, issue);
    }
    let inbox = drop_only.then(|| desktop.inbox());
    let (id, mut access) = tokio::select! {
        biased;
        _ = revoked.changed() => return Err(StatusCode::FORBIDDEN),
        _ = capture.changed(), if video_enabled => return Err(StatusCode::FORBIDDEN),
        _ = shutdown.changed() => return Err(StatusCode::SERVICE_UNAVAILABLE),
        _ = closed.wait_for(|value| *value) => return Err(StatusCode::FORBIDDEN),
        result = desktop.authorize_request(Incoming {
            quick_requested: offer.requests_quick_files(),
            ip, request_input: offer.request_input, can_input: input.is_some(),
            capabilities: requested, remote: remote.cloned(), controller, video_enabled,
        }, offer.resume.as_deref(), &offer.delivery) => match result {
            Ok(approval) => approval,
            Err(ApprovalError::Status(status)) => return Err(status),
            Err(ApprovalError::UserDeclined) if offer.supports_approval_errors() => {
                return reject_transport(key, remote, TransportRejection::Declined);
            }
            Err(ApprovalError::ApprovalTimeout) if offer.supports_approval_errors() => {
                return reject_transport(key, remote, TransportRejection::ApprovalTimeout);
            }
            Err(ApprovalError::UserDeclined | ApprovalError::ApprovalTimeout) => {
                return Err(StatusCode::FORBIDDEN);
            }
            Err(ApprovalError::Files(issue)) => return reject_file(key, remote, &offer, issue),
        },
    };
    if !video_enabled && !access.capabilities.any_files() {
        return reject_file(key, remote, &offer, FileSessionIssue::Declined);
    }
    desktop.bind_manager(&mut access, file_parent, ip)?;
    access.allow_file_changes &= offer.supports_file_changes();
    let allow_file_changes = access.allow_file_changes;
    // Do not create directories (or trigger macOS file-access prompts) until
    // the user has approved. Reconnects retain the exact root and manifest.
    let share = if let Some(path) = inbox {
        let store = access.files.as_ref().ok_or(StatusCode::FORBIDDEN)?;
        store
            .lock()
            .map_err(|_| StatusCode::SERVICE_UNAVAILABLE)?
            .bind_delivery(&offer.delivery)
            .map_err(|_| StatusCode::FORBIDDEN)?;
        if access.inbox.is_none() {
            if access.save_to.is_none() && desktop.inbox() != path {
                return reject_file(key, remote, &offer, FileSessionIssue::ReceiveUnavailable);
            }
            let path = access.save_to.take().unwrap_or(path);
            let Ok(Ok(root)) =
                tokio::task::spawn_blocking(move || nexdesk_files::Root::open_inbox(&path)).await
            else {
                return reject_file(key, remote, &offer, FileSessionIssue::ReceiveUnavailable);
            };
            access.inbox = Some(std::sync::Arc::new(root));
        }
        access.inbox.clone()
    } else if access.capabilities.any_files() {
        let Some(root) = access.approved_root(&desktop).await else {
            return reject_file(key, remote, &offer, FileSessionIssue::ShareUnavailable);
        };
        Some(root)
    } else {
        None
    };
    let trace = SessionTrace {
        diagnostics: NativeDiagnostics::default(),
        request: id,
        engine,
        video: video_enabled,
        start: Instant::now(),
    };
    trace.mark("approved");
    media_settings.audio = access.capabilities.includes(Capabilities::AUDIO);
    let shell = access.capabilities.includes(Capabilities::SHELL);
    let ice = directory
        .as_ref()
        .map_or(IceOptions::Lan, |session| ice_options(session.ice.clone()));
    let loopback = directory.as_ref().map_or_else(
        || ip.is_loopback(),
        |session| session.remote.origin.starts_with("http://"),
    );
    let prepare = async {
        if let Some((remote, key)) = native_request {
            trace.mark("ice_gathering");
            return prepare_native(
                &host.media,
                media_settings,
                ice,
                loopback,
                remote,
                key,
                trace.diagnostics.clone(),
            )
            .await
            .map_err(TransportRejection::Native);
        }
        #[cfg(feature = "webrtc")]
        {
            let (peer, sdp, pipes) = host
                .media
                .answer_routed_observed(&offer.sdp, media_settings, ice, shell, &|code| {
                    trace.mark(code)
                })
                .await
                .map_err(|error| {
                    trace.media_error(&error);
                    TransportRejection::WebRtcStartupFailed
                })?;
            Ok((HostTransport::WebRtc(Box::new((peer, pipes))), sdp))
        }
        #[cfg(not(feature = "webrtc"))]
        Err(TransportRejection::WebRtcUnavailable)
    };
    let canceled = |status| {
        trace.mark("startup_cancelled");
        Err(status)
    };
    let prepared = tokio::select! {
        biased;
        _ = revoked.changed() => return canceled(StatusCode::FORBIDDEN),
        _ = capture.changed(), if video_enabled => return canceled(StatusCode::FORBIDDEN),
        _ = shutdown.changed() => return canceled(StatusCode::SERVICE_UNAVAILABLE),
        _ = closed.wait_for(|value| *value) => return canceled(StatusCode::FORBIDDEN),
        result = tokio::time::timeout(Duration::from_secs(8), prepare) => result,
    };
    let (transport, sdp) = match prepared {
        Ok(Ok(answer)) => answer,
        Ok(Err(reason)) => {
            if let TransportRejection::Native(failure) = reason {
                trace.mark(failure.code());
            }
            desktop.record(remote.is_some(), "transport");
            return reject_transport(key, remote, reason);
        }
        Err(_) if engine == TransportPreference::NativeUdp => {
            trace.mark("local_gather_timeout");
            desktop.record(remote.is_some(), "transport");
            return reject_transport(
                key,
                remote,
                TransportRejection::Native(NativeFallbackReason::RemoteGatherFailed),
            );
        }
        Err(_) => {
            trace.mark("media_start_timeout");
            desktop.record(remote.is_some(), "transport");
            return Err(StatusCode::GATEWAY_TIMEOUT);
        }
    };
    let grant = access.input;
    // A deliberate view grant does not imply a failed input provider. For
    // trusted-only sessions, the stored grant can also rule out reapplying.
    let input_restriction = if access.trusted_view_only {
        Some(InputRestriction::TrustedViewOnly)
    } else if wants_input && input.is_none() {
        Some(InputRestriction::Unavailable)
    } else {
        None
    };
    let capabilities = access.capabilities;
    let clipboard_media = access.clipboard_media && nexdesk_platform::Clipboard::media_supported();
    let inherited_lock = access.lock_on_disconnect;
    let file_scope = share.zip(access.files.clone());
    let mut transfer_peer =
        FileTransferPeer::from_sdp(&offer.sdp).unwrap_or_else(|| FileTransferPeer::new("", ""));
    if transfer_peer.label.is_empty() {
        transfer_peer.label = ip.to_string();
    }
    let resume = desktop
        .begin(id, ip, access, epoch)
        .inspect_err(|_| trace.mark("startup_cancelled"))?;
    let quick = desktop.quick_session(id);
    if let Err(status) = desktop.watch_session(id, &mut revoked) {
        desktop
            .end(
                id,
                false,
                remote.is_some(),
                None,
                slot,
                nexdesk_platform::lock_screen,
            )
            .await;
        return Err(status);
    }
    let mut answer = DesktopAnswer {
        sdp,
        grant,
        resume: resume.to_string(),
        capabilities: extended.then_some(capabilities),
        remote: remote.cloned(),
        video_enabled,
    };
    answer.advertise_file_ops();
    let block_size = answer.negotiate_file_stream(&offer, engine);
    if offer.supports_file_changes() {
        answer.advertise_file_policy(allow_file_changes, desktop.manager_hint(id));
    }
    let answer = serde_json::to_string(&answer)
        .ok()
        .and_then(|answer| key.seal(&Zeroizing::new(answer)).ok());
    let directory = remote.is_some();
    let Some(answer) = answer else {
        trace.mark("answer_failed");
        desktop
            .end(
                id,
                false,
                directory,
                None,
                slot,
                nexdesk_platform::lock_screen,
            )
            .await;
        return Err(StatusCode::INTERNAL_SERVER_ERROR);
    };
    let input = (grant == Grant::Control).then_some(input).flatten();
    tokio::spawn(async move {
        let mut disconnected = (!directory).then(|| closed.clone());
        let selected = tokio::select! {
            biased;
            _ = revoked.changed() => None,
            _ = capture.changed(), if video_enabled => None,
            _ = shutdown.changed() => None,
            _ = receiver_closed(&mut disconnected), if !directory => None,
            selected = start_transport(transport, &host, media_settings, &offer.sdp, shell, &trace) => Some(selected),
        };
        if selected.is_none() {
            slot.revoke_startup();
            trace.mark("startup_cancelled");
        }
        let Some((peer, pipes)) = selected.flatten() else {
            desktop
                .end(
                    id,
                    false,
                    directory,
                    None,
                    slot,
                    nexdesk_platform::lock_screen,
                )
                .await;
            return;
        };
        let (files_stop, file_ended) = watch::channel(false);
        let shell_task = pipes
            .shell
            .map(|pipe| tokio::spawn(crate::shell::serve(pipe, file_ended.clone())));
        let file_root = file_scope.as_ref().map(|(root, _)| root.clone());
        let file_task = pipes
            .files
            .zip(desktop.file_abort(id))
            .map(|(pipe, abort_file)| {
                let service = FileService {
                    mode: if block_size == nexdesk_files::NATIVE_BLOCK {
                        nexdesk_files::TransferMode::NativeV3
                    } else {
                        nexdesk_files::TransferMode::Legacy
                    },
                    peer_identity: file_identity,
                    allow_file_changes,
                    scope: file_scope,
                    quick: quick.clone(),
                    capabilities,
                    revoked: revoked.clone(),
                    shutdown: shutdown.clone(),
                    session_id: id,
                    peer_label: transfer_peer.label,
                    peer_code: transfer_peer.code,
                    abort_file,
                };
                tokio::spawn(service.run(pipe, file_ended))
            });
        run(DesktopSession {
            owner: desktop,
            grant,
            trace,
            id,
            peer,
            channel: pipes.control,
            pointer: pipes.pointer,
            collaboration: pipes.collaboration,
            capabilities,
            clipboard_media,
            quick: file_task.is_some().then_some(quick).flatten(),
            file_root: file_task.is_some().then_some(file_root).flatten(),
            files_stop,
            file_task,
            shell_task,
            input,
            input_restriction,
            inherited_lock,
            target,
            video_enabled,
            can_switch_displays: !host.fixed_display && grant == Grant::Control,
            dimension_limit,
            directory,
            capture,
            revoked,
            shutdown,
            closed: (!directory).then_some(closed),
            slot,
        })
        .await;
    });
    Ok(ProtectedAnswer { answer })
}

fn native_encoding(encoding: &mut nexdesk_media::EncodingPreference) {
    if encoding.software && cfg!(any(target_os = "macos", feature = "webrtc")) {
        NativeDiagnostics::unscoped(
            "native_encoding_adjusted",
            "software preference applies to WebRTC",
        );
        encoding.software = false;
    }
    if encoding.codec == Some(nexdesk_media::Codec::Vp8) {
        NativeDiagnostics::unscoped(
            "native_encoding_adjusted",
            "VP8 preference applies to WebRTC",
        );
        encoding.codec = None;
    }
}

fn reject_file(
    key: SignalKey,
    remote: Option<&RemoteIdentity>,
    offer: &DesktopOffer,
    issue: FileSessionIssue,
) -> Result<ProtectedAnswer, StatusCode> {
    let code = match issue {
        FileSessionIssue::ShareUnavailable => "host_file_share_unavailable",
        FileSessionIssue::ReceiveUnavailable => "host_file_receive_unavailable",
        FileSessionIssue::Disabled => "host_file_disabled",
        FileSessionIssue::TrustedOnly => "host_file_trust_required",
        FileSessionIssue::Declined => "host_file_access_denied",
        FileSessionIssue::ApprovalTimeout => "host_file_approval_timeout",
        FileSessionIssue::Unspecified => "host_file_unavailable",
    };
    NativeDiagnostics::unscoped(code, issue.to_string());
    if !offer.supports_file_errors() {
        return Err(StatusCode::FORBIDDEN);
    }
    reject_transport(key, remote, TransportRejection::Files(issue))
}

fn reject_transport(
    key: SignalKey,
    remote: Option<&RemoteIdentity>,
    reason: TransportRejection,
) -> Result<ProtectedAnswer, StatusCode> {
    if let TransportRejection::Native(failure) = reason {
        NativeDiagnostics::unscoped(failure.code(), failure.to_string());
    }
    let mut sdp = NATIVE_DESCRIPTION.to_owned();
    TransportCapabilities::rejected(reason)
        .advertise(&mut sdp)
        .ok_or(StatusCode::INTERNAL_SERVER_ERROR)?;
    // Rejections stay inside the authenticated answer. The directory forwards
    // them without interpreting media policy, and no resume grant is issued.
    let payload = Zeroizing::new(
        serde_json::to_string(&DesktopAnswer {
            sdp,
            grant: Grant::View,
            resume: String::new(),
            capabilities: None,
            remote: remote.cloned(),
            video_enabled: !matches!(reason, TransportRejection::Files(_)),
        })
        .map_err(|_| StatusCode::INTERNAL_SERVER_ERROR)?,
    );
    let answer = key
        .seal(&payload)
        .map_err(|_| StatusCode::INTERNAL_SERVER_ERROR)?;
    Ok(ProtectedAnswer { answer })
}

async fn prepare_native(
    media: &nexdesk_media::HostMedia,
    settings: DesktopMediaSettings,
    ice: IceOptions,
    loopback: bool,
    remote: NativeCandidates,
    key: NativeSessionKey,
    diagnostics: NativeDiagnostics,
) -> Result<(HostTransport, String), NativeFallbackReason> {
    let (local, (codecs, chroma_444)) = tokio::join!(
        PendingNative::gather_with_diagnostics(ice, loopback, diagnostics),
        async {
            if settings.video_enabled {
                tokio::join!(
                    media.native_encode_codecs(&settings, &remote.codecs),
                    media.native_encode_444(&settings, remote.chroma_444 && remote.bt709_full),
                )
            } else {
                (vec![nexdesk_media::Codec::H264], false)
            }
        },
    );
    let mut local = local.map_err(|_| NativeFallbackReason::RemoteGatherFailed)?;
    if codecs.is_empty() {
        local.diagnostics().fail(
            "no_common_codec",
            "No local Native UDP encoder is available.",
        );
        local.close().await;
        return Err(NativeFallbackReason::NoCommonCodec);
    }
    local.set_codecs(codecs);
    local.candidates.chroma_444 = chroma_444;
    let mut sdp = NATIVE_DESCRIPTION.to_owned();
    nexdesk_media::advertise_native_media(
        &mut sdp,
        false,
        settings.video_enabled && settings.extended,
    );
    TransportCapabilities::native(local.candidates.clone())
        .advertise(&mut sdp)
        .ok_or(NativeFallbackReason::NativeStartupFailed)?;
    Ok((
        HostTransport::Native(Box::new(NativeAnswer { local, remote, key })),
        sdp,
    ))
}

#[cfg(any(target_os = "windows", target_os = "macos"))]
async fn await_native_activation<T>(
    video: bool,
    start: impl Future<Output = T>,
) -> Result<T, tokio::time::error::Elapsed> {
    // ICE has its own deadline. Start the media budget only after nomination
    // and leave time for the decoded frame acknowledgement to reach the host.
    let budget = if video {
        nexdesk_media::NATIVE_FIRST_FRAME_TIMEOUT + Duration::from_secs(2)
    } else {
        Duration::from_secs(6)
    };
    tokio::time::timeout(budget, start).await
}

async fn start_transport(
    transport: HostTransport,
    host: &Host,
    settings: DesktopMediaSettings,
    offer: &str,
    shell: bool,
    trace: &SessionTrace,
) -> Option<(HostPeer, DesktopPipes)> {
    let native = match transport {
        #[cfg(feature = "webrtc")]
        HostTransport::WebRtc(session) => {
            trace.mark("control_wait");
            return Some(*session);
        }
        HostTransport::Native(native) => *native,
    };
    #[cfg(not(any(target_os = "windows", target_os = "macos")))]
    {
        native.local.close().await;
        trace.mark("native_startup_failed");
        let _ = (native.remote, native.key);
        let _ = (host, settings, offer, shell);
        None
    }
    #[cfg(any(target_os = "windows", target_os = "macos"))]
    {
        use nexdesk_media::NATIVE_ACTIVATE;
        use nexdesk_session::native_ice::Role;
        let diagnostics = native.local.diagnostics().clone();
        let mut waiting_for_activation = false;
        trace.mark("ice_connecting");
        let connect = native.local.connect(native.remote, native.key, Role::Host);
        // The ICE implementation limits checks to 8s. Keep a separate
        // ceiling on slow relay cleanup before a usable link exists.
        let link = tokio::time::timeout(Duration::from_secs(10), connect)
            .await
            .inspect_err(|_| {
                trace.mark("ice_timeout");
                diagnostics.fail_if_empty("ice_timeout", "host ICE deadline");
            })
            .ok()?
            .inspect_err(|reason| trace.mark(reason.code()))
            .ok()?;
        trace.mark(if link.path.relayed {
            "route_relay"
        } else {
            "route_direct"
        });
        let pending_link = link.clone();
        let native = async {
            let Ok((peer, mut pipes)) = host
                .media
                .native_desktop_observed(link, settings, offer, shell, &|code| trace.mark(code))
                .await
                .inspect_err(|error| trace.media_error(error))
            else {
                diagnostics.fail_if_empty("native_startup_failed", "host media could not start");
                return None;
            };
            // Video peers confirm their first frame. File peers confirm the control stream.
            waiting_for_activation = true;
            trace.mark(if settings.video_enabled {
                "first_frame_wait"
            } else {
                "control_wait"
            });
            loop {
                let Some(commit) = pipes.control.recv().await else {
                    trace.mark("activation_closed");
                    diagnostics.fail_if_empty(
                        "host_activation_closed",
                        "control stream closed while awaiting native activation",
                    );
                    return None;
                };
                if commit == NATIVE_ACTIVATE {
                    if settings.video_enabled {
                        trace.mark("first_frame_confirmed");
                    }
                    return Some((peer, pipes));
                }
                if !peer.accept_native_codec_fallback(&commit) {
                    trace.mark("activation_invalid");
                    diagnostics.fail_if_empty(
                        "host_activation_closed",
                        "unexpected record while awaiting native activation",
                    );
                    return None;
                }
            }
        };
        let selected = await_native_activation(settings.video_enabled, native).await;
        if let Ok(Some(session)) = selected {
            return Some(session);
        }
        if selected.is_err() {
            let code = if waiting_for_activation {
                "activation_timeout"
            } else {
                "media_start_timeout"
            };
            trace.mark(code);
            diagnostics.fail_if_empty(code, "host startup deadline");
        }
        pending_link.close().await;
        None
    }
}

struct DesktopSession {
    grant: Grant,
    owner: Arc<DesktopHost>,
    trace: SessionTrace,
    id: u64,
    peer: HostPeer,
    channel: ControlPipe,
    pointer: Option<ControlPipe>,
    collaboration: Option<ControlPipe>,
    capabilities: Capabilities,
    clipboard_media: bool,
    quick: Option<Arc<crate::quick_files::QuickSession>>,
    file_root: Option<Arc<nexdesk_files::Root>>,
    files_stop: watch::Sender<bool>,
    file_task: Option<tokio::task::JoinHandle<()>>,
    shell_task: Option<tokio::task::JoinHandle<()>>,
    input: Option<NativeInput>,
    input_restriction: Option<InputRestriction>,
    inherited_lock: Option<bool>,
    target: CaptureTarget,
    video_enabled: bool,
    can_switch_displays: bool,
    dimension_limit: u32,
    directory: bool,
    capture: watch::Receiver<Option<CaptureTarget>>,
    revoked: watch::Receiver<u64>,
    shutdown: watch::Receiver<bool>,
    closed: Option<watch::Receiver<bool>>,
    slot: SessionSlot,
}

enum SessionMessage {
    Collaboration(crate::collaboration::Event),
    Control(bool, Option<Vec<u8>>),
}

struct KeepDisplayAwake;

// Cleanup may run after the next session has already acquired the display.
// Serialize the platform calls on the blocking pool and keep the assertion
// enabled until the last session releases it.
static DISPLAY_USERS: std::sync::Mutex<usize> = std::sync::Mutex::new(0);

fn update_display_users(users: &mut usize, acquire: bool, set: impl FnOnce(bool) -> bool) -> bool {
    if acquire {
        if *users == 0 && !set(true) {
            return false;
        }
        *users += 1;
    } else {
        *users -= 1;
        if *users == 0 {
            return set(false);
        }
    }
    true
}

impl KeepDisplayAwake {
    async fn for_session() -> Option<Self> {
        if !cfg!(any(target_os = "windows", target_os = "macos")) {
            return None;
        }
        tokio::task::spawn_blocking(|| {
            let enabled = nexdesk_store::Store::shared()
                .and_then(|store| store.workspace_preferences())
                .is_ok_and(|preferences| preferences.keep_screen_awake_when_controlled);
            if !enabled {
                return None;
            }
            let mut users = DISPLAY_USERS.lock().ok()?;
            if !update_display_users(&mut users, true, nexdesk_platform::set_keep_display_awake) {
                return None;
            }
            Some(Self)
        })
        .await
        .ok()
        .flatten()
    }
}

impl Drop for KeepDisplayAwake {
    fn drop(&mut self) {
        let release = || {
            if let Ok(mut users) = DISPLAY_USERS.lock() {
                update_display_users(&mut users, false, nexdesk_platform::set_keep_display_awake);
            }
        };
        if let Ok(handle) = tokio::runtime::Handle::try_current() {
            handle.spawn_blocking(release);
        } else {
            // A guard dropped outside Tokio still owns a display assertion.
            release();
        }
    }
}

async fn run(session: DesktopSession) {
    let DesktopSession {
        grant,
        owner,
        trace,
        id,
        peer,
        mut channel,
        mut pointer,
        collaboration,
        capabilities,
        clipboard_media,
        quick,
        file_root,
        files_stop,
        file_task,
        shell_task,
        input,
        input_restriction,
        inherited_lock,
        target,
        video_enabled,
        can_switch_displays,
        dimension_limit,
        directory,
        mut capture,
        mut revoked,
        mut shutdown,
        mut closed,
        mut slot,
    } = session;
    let (display_awake, mac_address) = if video_enabled && collaboration.is_some() {
        let (awake, addresses) = tokio::join!(
            KeepDisplayAwake::for_session(),
            tokio::task::spawn_blocking(nexdesk_platform::primary_mac_addresses)
        );
        (
            awake,
            addresses
                .ok()
                .and_then(|v| v.first().map(ToString::to_string)),
        )
    } else if video_enabled {
        (KeepDisplayAwake::for_session().await, None)
    } else {
        (None, None)
    };
    let peer = Arc::new(peer);
    let clipboard = capabilities.includes(Capabilities::CLIPBOARD);
    let mut security = collaboration.is_some().then_some(SessionSecurity {
        mac_address,
        wol_relay: None,
        lock_on_disconnect: inherited_lock,
        virtual_display_supported: Some(false),
        virtual_display_active: None,
        virtual_display_status: None,
        privacy_capabilities: Some(0),
        privacy_active: Some(0),
        power_actions: video_enabled.then_some(true),
        quick_files: quick.as_ref().and_then(|q| q.advertised()),
        clipboard_sync: clipboard.then_some(true),
        clipboard_media: (clipboard && clipboard_media).then_some(true),
        clipboard_text_variant: (clipboard && clipboard_media).then_some(true),
    });
    let mut collaboration = Collaboration::new(
        collaboration,
        capabilities,
        clipboard_media,
        file_root,
        SessionAlive::new(revoked.clone(), shutdown.clone(), closed.clone()),
    );
    if let Some(s) = &mut security {
        s.wol_relay = Some(collaboration.configure_wake(video_enabled, grant));
    }
    collaboration.quick = quick.clone();
    let mut cursor = peer.cursor.as_deref().cloned();
    let mut desktop = RemoteDesktop::new(target, input, can_switch_displays, dimension_limit);
    if video_enabled && let Some(notice) = owner.input_notice(is_screen(target), input_restriction)
    {
        desktop.state.notice = notice.into();
    }
    desktop.state.security = security.map(Box::new);
    if desktop.state.security.is_some() && video_enabled {
        if grant == Grant::Control
            && can_switch_displays
            && is_screen(target)
            && capabilities.includes(Capabilities::DISPLAY)
        {
            desktop
                .virtual_screen
                .configure(owner.virtual_display.subscribe());
        }
        desktop.privacy.configure(grant, owner.privacy.subscribe());
    }
    desktop.state.cursor_kind = cursor
        .as_ref()
        .map(|c| *c.borrow())
        .or(peer.cursor_fallback)
        .map(|kind| kind as u32);
    let mut tick = tokio::time::interval(Duration::from_millis(100));
    tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
    let mut contact = ControlContact::new(Instant::now());
    let activate = |slot: &mut SessionSlot| {
        if slot.activate(&owner, id, directory) {
            trace.mark("control_ready");
        }
    };
    let mut pointer_order = nexdesk_session::pointer::PointerReceiver::default();
    let mut last_sent = None;
    let native = peer.native_link();
    let mut software_fallback = false;
    let fixture = owner.fixture_interruption();
    tokio::pin!(fixture);
    let (reason, resumable, cause) = loop {
        tokio::select! {
            biased;
            _ = shutdown.changed() => break (EndReason::Revoked, false, "agent shutdown"),
            _ = revoked.changed() => break (EndReason::Revoked, false, "permission revoked"),
            _ = capture.changed(), if video_enabled => break (EndReason::Revoked, false, "capture revoked"),
            _ = receiver_closed(&mut closed), if closed.is_some() => break (EndReason::Revoked, false, "host listener closed"),
            Some(change) = desktop.privacy.changes.recv() => {
                if let Some((id, result)) = desktop.privacy.observe(change) {
                    collaboration.reply(id, result);
                }
                desktop.refresh_privacy();
                if channel.is_open() && last_sent.as_ref() != Some(&desktop.state)
                    && channel.send(&ControlMessage::State(desktop.state.clone()).pack()) {
                    last_sent = Some(desktop.state.clone());
                }
            }
            _ = &mut fixture => break (EndReason::Closed, true, "test interruption"),
            _ = tick.tick() => {
                let now = Instant::now();
                let link = peer.connection_state();
                if let Some(native) = native && !software_fallback && peer.status().mf_software_fallback {
                    software_fallback = true;
                    native.diagnostics.fail_if_empty("mf_software_fallback", "host reported Media Foundation encoder fallback");
                }
                if channel.is_closed() {
                    break (EndReason::Closed, true, "host control stream closed");
                }
                if matches!(link, PeerConnectionState::Failed | PeerConnectionState::Closed) {
                    break (EndReason::Closed, true, "host media connection failed");
                }
                if !slot.connected() && link == PeerConnectionState::Connected && channel.is_open() {
                    activate(&mut slot);
                }
                if contact.expired(now) { break (EndReason::Closed, contact.last.is_some(), "controller heartbeat expired"); }
                if contact.interrupted(now, link) { desktop.suspend_input(); }
                if let Some(s)=desktop.state.security.as_mut() {
                    s.quick_files=quick.as_ref().and_then(|q|q.advertised());
                }
                collaboration.tick(&peer, &mut desktop);
                if video_enabled {
                    // Enabling input permits a new request, never an automatic
                    // upgrade. Disabling it revokes the current session.
                    if desktop.state.notice == "input_disabled" && owner.allows_control() {
                        desktop.state.notice = owner.input_notice(is_screen(desktop.target), input_restriction)
                            .unwrap_or_default().into();
                    }
                    match desktop.update(&peer, collaboration.display_busy()) {
                        Ok(Some(choice)) => collaboration.select(choice, "display_changed", &peer, &mut desktop),
                        Ok(None) => {}
                        Err(()) if collaboration.recover_virtual(&peer,&mut desktop) => continue,
                        Err(()) => break (EndReason::CaptureUnavailable, false, "desktop capture unavailable"),
                    }
                }
                if last_sent.as_ref() != Some(&desktop.state)
                    && channel.send(&ControlMessage::State(desktop.state.clone()).pack())
                {
                    last_sent = Some(desktop.state.clone());
                }
            }
            changed = async { cursor.as_mut()?.changed().await.ok() }, if cursor.is_some() => {
                if changed.is_none() { cursor = None; }
                desktop.state.cursor_kind = cursor.as_mut().map(|c| *c.borrow_and_update() as u32);
                if channel.is_open() && last_sent.as_ref() != Some(&desktop.state)
                    && channel.send(&ControlMessage::State(desktop.state.clone()).pack()) {
                    last_sent = Some(desktop.state.clone());
                }
            }
            message = async {
                let input = async {
                    tokio::select! {
                        biased;
                        packet = channel.recv() => SessionMessage::Control(false, packet),
                        packet = async { pointer.as_mut()?.recv().await }, if pointer.is_some() => SessionMessage::Control(true, packet),
                    }
                };
                tokio::select! {
                    event = collaboration.next() => SessionMessage::Collaboration(event),
                    packet = input => packet,
                }
            } => {
                if revoked.has_changed().unwrap_or(true)
                    || shutdown.has_changed().unwrap_or(true)
                    || closed.as_ref().is_some_and(|closed| closed.has_changed().unwrap_or(true)) {
                    break (EndReason::Revoked, false, "permission revoked during session message");
                }
                let (motion, packet) = match message {
                    SessionMessage::Collaboration(event) => {
                        if contact.interrupted(Instant::now(), peer.connection_state()) {
                            desktop.suspend_input();
                        }
                        if !slot.connected() && matches!(event, crate::collaboration::Event::Request(..)) {
                            activate(&mut slot);
                        }
                        collaboration.handle(event, &peer, &mut desktop);
                        continue;
                    }
                    SessionMessage::Control(motion, Some(packet)) => (motion, packet),
                    SessionMessage::Control(true, None) => { pointer = None; continue; }
                    SessionMessage::Control(false, None) => break (EndReason::Closed, true, "host control stream reached EOF"),
                };
                if !motion && peer.accept_native_codec_fallback(&packet) { continue; }
                let Some(ControlMessage::Action(action)) = ControlMessage::unpack(&packet) else {
                    if motion { continue; }
                    break (EndReason::Protocol, false, "invalid control message");
                };
                if !slot.connected() && !motion {
                    activate(&mut slot);
                }
                let action = if motion {
                    let Some(action) = pointer_order.motion(action) else { continue };
                    action
                } else { action };
                if action.kind() == ActionKind::Close { break (EndReason::Closed, false, "controller requested close"); }
                let now = Instant::now();
                let link = peer.connection_state();
                if contact.expired(now) { break (EndReason::Closed, contact.last.is_some(), "controller heartbeat expired"); }
                if contact.interrupted(now, link) { desktop.suspend_input(); }
                if desktop.input_suspended {
                    // The new generation rejects input already buffered by SCTP. A
                    // heartbeat is enough to resume even for older viewer versions.
                    if action.kind() != ActionKind::Heartbeat || link != PeerConnectionState::Connected {
                        continue;
                    }
                    desktop.input_suspended = false;
                }
                if motion {
                    if contact.last.is_none() || link != PeerConnectionState::Connected { continue; }
                } else {
                    contact.last = Some(now);
                }
                let waiting = if motion { None } else { pointer_order.after_ordered(&action) };
                if action.kind() == ActionKind::Select {
                    if let Some(choice) = desktop.selection(&action) {
                        collaboration.select(choice, "", &peer, &mut desktop);
                    }
                } else {
                    desktop.action(&peer, action);
                }
                if let Some(movement) = waiting { desktop.action(&peer, movement); }
            }
        }
    };
    desktop.privacy.stop();
    owner.control_ready(id, false);
    if reason == EndReason::Revoked && !slot.connected() {
        slot.revoke_startup();
    }
    trace.mark(match reason {
        EndReason::CaptureUnavailable => "capture_unavailable",
        EndReason::Protocol => "control_protocol",
        EndReason::Revoked => "revoked",
        EndReason::Closed if !slot.connected() => "control_start_failed",
        EndReason::Closed => "ended",
    });
    if let Some(native) = native {
        native.diagnostics.note(
            "host_end",
            format!("{reason:?}; {cause}; resumable={resumable}; mf_software_fallback={software_fallback}"),
        );
    }
    desktop.release();
    collaboration.cancel();
    let _ = files_stop.send(true);
    collaboration.restore().await;
    if let Some(mut file_task) = file_task {
        // Let FileService retire visible transfers before the session ends.
        if tokio::time::timeout(Duration::from_millis(200), &mut file_task)
            .await
            .is_err()
        {
            file_task.abort();
        }
    }
    if !resumable && channel.send(&ControlMessage::End(reason as i32).pack()) {
        tokio::time::sleep(Duration::from_millis(80)).await;
    }
    if let Some(native) = native {
        native.close().await;
    }
    if let Some(shell_task) = shell_task {
        let _ = tokio::time::timeout(Duration::from_secs(2), shell_task).await;
    }
    peer.stop_capture();
    // Reconnecting sessions can acquire the display while this release is queued.
    drop(display_awake);
    // A failed attempt to reconnect leaves the original expiry in charge.
    let lock = if video_enabled && slot.connected() {
        desktop.take_disconnect_lock().or(inherited_lock)
    } else {
        None
    };
    owner
        .end(
            id,
            resumable,
            directory,
            lock,
            slot,
            nexdesk_platform::lock_screen,
        )
        .await;
}

struct ControlContact {
    start: Instant,
    last: Option<Instant>,
}

impl ControlContact {
    fn new(start: Instant) -> Self {
        Self { start, last: None }
    }

    fn expired(&self, now: Instant) -> bool {
        match self.last {
            Some(last) => now.duration_since(last) >= RECOVERY_GRACE,
            None => now.duration_since(self.start) >= CONNECT_TIME,
        }
    }

    fn interrupted(&self, now: Instant, link: PeerConnectionState) -> bool {
        matches!(
            link,
            PeerConnectionState::Disconnected
                | PeerConnectionState::Failed
                | PeerConnectionState::Closed
        ) || self
            .last
            .is_some_and(|last| now.duration_since(last) >= INPUT_SILENCE)
    }
}

async fn receiver_closed(closed: &mut Option<watch::Receiver<bool>>) {
    if let Some(closed) = closed {
        let _ = closed.wait_for(|value| *value).await;
    }
}

pub(crate) mod virtual_display;

#[derive(Clone, PartialEq)]
pub(crate) struct Choice {
    display: Display,
    source_id: u64,
    platform_id: i64,
}

impl Choice {
    pub(crate) fn target(&self) -> CaptureTarget {
        CaptureTarget::Source {
            kind: CaptureKind::Screen,
            id: self.source_id,
        }
    }
}

pub(crate) struct RemoteDesktop {
    virtual_screen: virtual_display::Session,
    pub(crate) privacy: crate::privacy::PrivacySession,
    privacy_backend: Option<&'static str>,
    target: CaptureTarget,
    can_switch_displays: bool,
    dimension_limit: u32,
    choices: Vec<Choice>,
    enumeration: tokio::task::JoinSet<Result<Vec<Choice>, nexdesk_media::MediaError>>,
    selected_since: Instant,
    next_refresh: Instant,
    state: DesktopState,
    input: SessionInput<NativeInput>,
    input_suspended: bool,
    changing_display: bool,
    region: Option<Region>,
}

impl RemoteDesktop {
    fn new(
        target: CaptureTarget,
        input: Option<NativeInput>,
        can_switch_displays: bool,
        dimension_limit: u32,
    ) -> Self {
        let now = Instant::now();
        Self {
            target,
            can_switch_displays,
            dimension_limit,
            choices: Vec::new(),
            enumeration: tokio::task::JoinSet::new(),
            virtual_screen: Default::default(),
            privacy: Default::default(),
            privacy_backend: None,
            selected_since: now,
            next_refresh: now,
            state: DesktopState {
                generation: 1,
                os: std::env::consts::OS.into(),
                host_os: Some(nexdesk_platform::system_name().into()),
                host_name: nexdesk_platform::host_name().map(str::to_owned),
                app_version: option_env!("NEXDESK_VERSION")
                    .unwrap_or(env!("CARGO_PKG_VERSION"))
                    .into(),
                ..DesktopState::default()
            },
            input: SessionInput::new(input),
            input_suspended: false,
            changing_display: false,
            region: None,
        }
    }

    fn update(&mut self, peer: &HostPeer, display_busy: bool) -> Result<Option<Choice>, ()> {
        if self.changing_display {
            return Ok(None);
        }
        if !display_busy && is_screen(self.target) {
            if let Some(Ok(Ok(choices))) = self.enumeration.try_join_next()
                && let Some(target) = self.refresh_displays(choices)?
            {
                return Ok(Some(target));
            }
            if self.enumeration.is_empty() && Instant::now() >= self.next_refresh {
                self.next_refresh = Instant::now() + Duration::from_secs(2);
                self.enumeration.spawn_blocking(display_choices);
            }
        }
        let status = peer.status();
        self.state.capture_zero_copy = status.zero_copy;
        self.state.h264_profile_idc = status.h264_profile_idc;
        self.state.hardware_encoding = if status.mf_software_fallback
            || status.mf_native_software
            || status.videotoolbox_software
        {
            Some(false)
        } else {
            (status.hardware_encoded > 0).then_some(true)
        };
        peer.refresh_quality(status);
        if status.unavailable {
            return Err(());
        }
        if status.submitted == 0 {
            if status.paused {
                self.selected_since = Instant::now();
            } else if self.selected_since.elapsed() > CONNECT_TIME {
                return Err(());
            }
        }
        if let Some(capture) = status.region {
            self.apply_region(capture);
        }
        self.privacy_backend = status.capture_backend.filter(|_| is_screen(self.target));
        self.refresh_privacy();
        Ok(None)
    }

    fn refresh_displays(&mut self, mut choices: Vec<Choice>) -> Result<Option<Choice>, ()> {
        let CaptureTarget::Source { id, .. } = self.target else {
            return Err(());
        };
        let selected = choices
            .iter()
            .find(|choice| {
                if self.state.selected.is_empty() {
                    choice.source_id == id
                } else {
                    choice.display.id == self.state.selected
                }
            })
            .ok_or(())?;
        self.state.selected.clone_from(&selected.display.id);
        let next = (selected.source_id != id).then(|| selected.clone());
        if !self.can_switch_displays {
            choices.retain(|choice| choice.display.id == self.state.selected);
        }
        self.state.displays = choices
            .iter()
            .map(|choice| choice.display.clone())
            .collect();
        self.choices = choices;
        Ok(next)
    }

    pub(crate) fn end_mode_change(&mut self, selected: Option<(Choice, &str)>, success: bool) {
        self.changing_display = false;
        if let Some((choice, notice)) = selected {
            // A monitor refresh must not turn a blocked view into a session
            // that appears eligible to request control.
            let input_restricted = self.state.notice.starts_with("input_");
            if success {
                self.target = choice.target();
                self.state.selected = choice.display.id;
                if !input_restricted {
                    self.state.notice = notice.into();
                }
            } else {
                if !input_restricted {
                    self.state.notice = "capture_unavailable".into();
                }
                self.next_refresh = Instant::now();
            }
        }
    }

    fn selection(&self, action: &Action) -> Option<Choice> {
        if !self.can_switch_displays
            || action.generation != self.state.generation
            || action.display == self.state.selected
        {
            return None;
        }
        self.choices
            .iter()
            .find(|choice| choice.display.id == action.display)
            .cloned()
    }

    pub(crate) fn lookup_monitor(&self, display: String) -> Option<MonitorLookup> {
        let choice = self
            .choices
            .iter()
            .find(|choice| choice.display.id == self.state.selected)?;
        Some(MonitorLookup {
            source: choice.source_id,
            platform: choice.platform_id,
            selected: self.state.selected == display,
            display,
        })
    }

    pub(crate) fn refresh_source(&self) -> RefreshSource {
        RefreshSource {
            display: self.lookup_monitor(self.state.selected.clone()),
            capture: self.target,
        }
    }

    pub(crate) fn take_text_input(&mut self, generation: u64) -> Result<TextInput, Problem> {
        if !self.state.can_input || self.input_suspended || generation != self.state.generation {
            return Err(Problem::Unavailable);
        }
        self.input.begin_text()
    }

    pub(crate) fn return_text_input(
        &mut self,
        input: Option<InputLease<NativeInput>>,
        active: impl Fn() -> bool,
    ) {
        let region = self
            .region
            .filter(|_| self.state.can_input && !self.input_suspended);
        if let Err(error) = self
            .input
            .finish_text(input, self.state.generation, region, active)
        {
            self.input_failed(error);
        }
    }

    pub(crate) fn begin_mode_change(&mut self) {
        self.changing_display = true;
        self.refresh_privacy();
        self.release();
        self.state.generation += 1;
        self.state.can_input = false;
        self.state.width = 0;
        self.state.height = 0;
        self.region = None;
        self.selected_since = Instant::now();
    }

    pub(crate) fn target(&self) -> CaptureTarget {
        self.target
    }

    pub(crate) fn has_picture(&self) -> bool {
        self.state.width > 0
    }

    fn refresh_privacy(&mut self) {
        self.privacy.refresh(
            self.state.can_input && !self.input_suspended && !self.changing_display,
            self.privacy_backend,
            self.state.security.as_deref_mut(),
        );
    }

    pub(crate) fn can_input(&self) -> bool {
        self.state.can_input
    }

    pub(crate) fn set_lock_on_disconnect(
        &mut self,
        enabled: bool,
        only_if_unset: bool,
    ) -> Result<bool, Problem> {
        if !self.can_input() {
            return Err(Problem::Denied);
        }
        let security = self.state.security.as_mut().ok_or(Problem::Unavailable)?;
        if !only_if_unset || security.lock_on_disconnect.is_none() {
            security.lock_on_disconnect = Some(enabled);
        }
        Ok(security.lock_on_disconnect == Some(true))
    }

    fn take_disconnect_lock(&mut self) -> Option<bool> {
        self.state
            .security
            .as_mut()
            .and_then(|security| security.lock_on_disconnect.take())
    }

    fn apply_region(&mut self, capture: CaptureRegion) {
        let bounds = Region {
            left: capture.left,
            top: capture.top,
            width: capture.width,
            height: capture.height,
        };
        let choice = self
            .choices
            .iter()
            .find(|choice| choice.display.id == self.state.selected);
        let region =
            choice.and_then(|choice| screen_region(choice.source_id, choice.platform_id, bounds));
        self.update_input_region(capture, region);
    }

    fn update_input_region(&mut self, capture: CaptureRegion, region: Option<Region>) {
        // Both hardware and software frames now cover the same source rectangle.
        if self.region != region && self.region.is_some() {
            self.release();
            self.state.generation += 1;
        }
        self.region = region;
        self.state.width = capture.width.saturating_add(1).min(self.dimension_limit) & !1;
        self.state.height = capture.height.saturating_add(1).min(self.dimension_limit) & !1;
        self.state.can_input = !self.input_suspended
            && region.is_some()
            && self.input.available()
            && self.selected_since.elapsed() >= Duration::from_millis(300);
    }

    fn suspend_input(&mut self) {
        if !self.input_suspended {
            self.release();
            self.state.generation += 1;
            self.state.can_input = false;
            self.input_suspended = true;
            self.refresh_privacy();
        }
    }

    fn release(&mut self) {
        self.input.release();
    }

    fn input_failed(&mut self, error: DispatchError) {
        match error {
            DispatchError::Overflow => self.suspend_input(),
            DispatchError::Unavailable => {
                self.state.can_input = false;
                self.state.notice = "input_unavailable".into();
            }
        }
    }

    fn action(&mut self, peer: &HostPeer, action: Action) {
        if action.kind() == ActionKind::Release {
            self.release();
            return;
        }
        if action.kind() == ActionKind::Heartbeat {
            if let Some(visible) = action.video_visible {
                peer.set_video_visible(visible);
            }
            return;
        }
        if action.generation != self.state.generation {
            return;
        }
        if self.input_suspended || !self.state.can_input {
            return;
        }
        let Some(region) = self.region else {
            return;
        };
        if matches!(
            action.kind(),
            ActionKind::Move | ActionKind::Button | ActionKind::Wheel | ActionKind::Key
        ) {
            peer.note_interaction();
        }
        if let Err(error) = self.input.send(region, action) {
            self.input_failed(error);
        }
    }
}

pub(crate) struct MonitorLookup {
    source: u64,
    platform: i64,
    selected: bool,
    display: String,
}

impl MonitorLookup {
    pub(crate) fn locate(self) -> Option<Monitor> {
        let monitor = Monitor::locate(self.source, self.platform)?;
        (self.selected || monitor.key() == self.display).then_some(monitor)
    }
}

pub(crate) struct RefreshSource {
    display: Option<MonitorLookup>,
    capture: CaptureTarget,
}

impl RefreshSource {
    fn monitor(self) -> Option<Monitor> {
        // Initial quality negotiation can precede the first display inventory.
        match self.display {
            Some(display) => display.locate(),
            None => monitor_for_capture(self.capture),
        }
    }

    pub(crate) fn refresh_rate(self) -> Option<u16> {
        let monitor = self.monitor()?;
        let millihertz = monitor.current().ok()?.refresh_millihz;
        #[cfg(target_os = "macos")]
        if millihertz == 0 {
            return monitor.adaptive_refresh_rate();
        }
        u16::try_from((millihertz + 500) / 1000)
            .ok()
            .filter(|fps| *fps >= 10)
    }

    #[cfg(any(target_os = "windows", target_os = "macos"))]
    pub(crate) fn scale_percent(self) -> Option<u16> {
        if !matches!(
            self.capture,
            CaptureTarget::Source {
                kind: CaptureKind::Screen,
                ..
            }
        ) {
            return None;
        }
        self.monitor()?.scale_percent()
    }
}

fn apply_action<T: nexdesk_platform::Injector>(
    input: &mut InputLease<T>,
    region: Region,
    action: Action,
) -> Result<(), InputError> {
    match action.kind() {
        ActionKind::Move | ActionKind::Button => {
            let (x, y) = region.point(action.x as u16, action.y as u16);
            input.send(Input::Move { x, y })?;
            if action.kind() == ActionKind::Button {
                input.send(Input::Button {
                    button: action.code as u8,
                    down: action.down,
                })?;
            }
        }
        ActionKind::Key => input.send(Input::Key {
            usage: action.code,
            down: action.down,
        })?,
        ActionKind::Wheel => {
            if let Some(xy) = action.pointer.and_then(|p| p.wheel_position) {
                let (x, y) = region.point((xy >> 16) as u16, xy as u16);
                input.send(Input::Move { x, y })?;
            }
            input.send(Input::Wheel {
                horizontal: action.x,
                vertical: action.y,
            })?;
        }
        _ => {}
    }
    Ok(())
}

fn is_screen(target: CaptureTarget) -> bool {
    matches!(
        target,
        CaptureTarget::Source {
            kind: CaptureKind::Screen,
            ..
        }
    )
}

fn monitor_for_capture(target: CaptureTarget) -> Option<Monitor> {
    let CaptureTarget::Source {
        kind: CaptureKind::Screen,
        id,
    } = target
    else {
        return None;
    };
    #[cfg(target_os = "windows")]
    {
        Monitor::locate(id, -1)
    }
    #[cfg(not(target_os = "windows"))]
    {
        let source = capture_sources(CaptureKind::Screen)
            .ok()?
            .into_iter()
            .find(|source| source.id == id)?;
        Monitor::locate(source.id, source.display_id)
    }
}

fn display_choices() -> Result<Vec<Choice>, nexdesk_media::MediaError> {
    Ok(capture_sources(CaptureKind::Screen)?
        .into_iter()
        .take(32)
        .enumerate()
        .map(|(index, source)| {
            let platform_id = source.display_id;
            let id = if let Some(monitor) = Monitor::locate(source.id, platform_id) {
                monitor.key().to_owned()
            } else if platform_id > 0 {
                format!("display-{platform_id}")
            } else {
                format!("screen-{}", source.id)
            };
            let label = if source.title.is_empty() {
                format!("Display {}", index + 1)
            } else {
                source.title.chars().take(25).collect()
            };
            Choice {
                display: Display { id, label },
                source_id: source.id,
                platform_id,
            }
        })
        .collect())
}

#[cfg(test)]
mod recovery_tests {
    use super::*;
    use tokio::sync::oneshot;

    #[test]
    fn late_display_release_does_not_disable_a_reconnected_session() {
        let mut users = 0;
        assert!(!update_display_users(&mut users, true, |_| false));
        assert_eq!(users, 0);
        let mut changes = Vec::new();
        for acquire in [true, true, false, false] {
            assert!(update_display_users(&mut users, acquire, |enabled| {
                changes.push(enabled);
                true
            }));
        }
        assert_eq!(changes, [true, false]);
        assert_eq!(users, 0);
    }

    #[cfg(any(target_os = "windows", target_os = "macos"))]
    #[tokio::test(start_paused = true)]
    async fn native_startup_has_time_for_slow_capture_but_is_bounded_after_ice() {
        use tokio::time::{Instant, sleep};
        sleep(Duration::from_secs(7)).await; // slow relay nomination
        let result = await_native_activation(true, async {
            tokio::time::timeout(
                nexdesk_media::NATIVE_FIRST_FRAME_TIMEOUT,
                sleep(Duration::from_millis(6500)),
            )
            .await?;
            sleep(Duration::from_millis(900)).await;
            Ok::<_, tokio::time::error::Elapsed>(())
        })
        .await;
        assert!(matches!(result, Ok(Ok(()))));
        let start = Instant::now();
        assert!(
            await_native_activation(true, std::future::pending::<()>())
                .await
                .is_err()
        );
        assert_eq!(start.elapsed(), Duration::from_secs(10));
    }

    #[test]
    fn native_session_keeps_webrtc_preferences_and_compatible_codecs() {
        use nexdesk_media::{Codec, EncodingPreference};
        let saved = EncodingPreference {
            codec: Some(Codec::Vp8),
            software: true,
        };
        let mut session = saved;
        native_encoding(&mut session);
        assert_eq!(session.codec, None);
        assert_eq!(
            session.software,
            !cfg!(any(target_os = "macos", feature = "webrtc"))
        );
        assert_eq!(saved.codec, Some(Codec::Vp8));
        assert!(saved.software);
        for codec in [None, Some(Codec::H264), Some(Codec::Hevc)] {
            let mut preferred = EncodingPreference {
                codec,
                software: false,
            };
            native_encoding(&mut preferred);
            assert_eq!(preferred.codec, codec);
        }
    }

    fn lock_request() -> Incoming {
        Incoming {
            quick_requested: false,
            ip: IpAddr::from([127, 0, 0, 1]),
            request_input: true,
            can_input: true,
            capabilities: Capabilities::default(),
            remote: None,
            controller: None,
            video_enabled: true,
        }
    }

    #[tokio::test(start_paused = true)]
    async fn disconnect_lock_waits_for_resume_expiry_after_an_unsuccessful_attempt()
    -> Result<(), StatusCode> {
        let host = DesktopHost::new(CaptureTarget::Pattern, false, None);
        host.configure_approval(nexdesk_store::ApprovalPolicy::Password);
        let slot = host.reserve(true)?;
        let (id, access) = host.authorize(lock_request(), None).await?;
        assert_eq!(access.input, Grant::Control);
        let token = host.begin(id, lock_request().ip, access, 0)?;
        let (lock, mut locked) = oneshot::channel();
        host.end(id, true, false, Some(true), slot, || lock.send(()).is_ok())
            .await;

        tokio::time::advance(Duration::from_secs(19)).await;
        assert_eq!(locked.try_recv(), Err(oneshot::error::TryRecvError::Empty));

        let slot = host.reserve(true)?;
        let (next, access) = host.authorize(lock_request(), Some(&token)).await?;
        assert_eq!(access.lock_on_disconnect, Some(true));
        host.begin(next, lock_request().ip, access, 0)?;
        tokio::time::advance(Duration::from_secs(2)).await;
        assert_eq!(locked.try_recv(), Err(oneshot::error::TryRecvError::Empty));
        host.end(next, false, false, None, slot, || {
            panic!("failed reconnect")
        })
        .await;

        assert_eq!(locked.await, Ok(()));
        Ok(())
    }

    #[tokio::test(start_paused = true)]
    async fn successful_resume_inherits_lock_and_cancels_the_old_expiry() -> Result<(), StatusCode>
    {
        let host = DesktopHost::new(CaptureTarget::Pattern, false, None);
        host.configure_approval(nexdesk_store::ApprovalPolicy::Password);
        for enabled in [true, false] {
            let slot = host.reserve(true)?;
            let (id, access) = host.authorize(lock_request(), None).await?;
            let token = host.begin(id, lock_request().ip, access, 0)?;
            let (old_lock, previous) = oneshot::channel();
            host.end(id, true, false, Some(enabled), slot, || {
                old_lock.send(()).is_ok()
            })
            .await;

            let slot = host.reserve(true)?;
            let (next, access) = host.authorize(lock_request(), Some(&token)).await?;
            let inherited = access.lock_on_disconnect;
            assert_eq!(inherited, Some(enabled));
            let next_token = host.begin(next, lock_request().ip, access, 0)?;
            host.control_ready(next, true);

            let (lock, mut locked) = oneshot::channel();
            host.end(next, false, false, inherited, slot, || {
                lock.send(()).is_ok()
            })
            .await;
            assert_eq!(
                locked.try_recv(),
                if enabled {
                    Ok(())
                } else {
                    Err(oneshot::error::TryRecvError::Closed)
                }
            );
            assert!(previous.await.is_err());
            assert_eq!(
                host.authorize(lock_request(), Some(&next_token))
                    .await
                    .err(),
                Some(StatusCode::GONE)
            );
        }
        Ok(())
    }

    #[test]
    fn disconnect_lock_requires_input_and_preserves_an_explicit_opt_out() {
        let mut desktop = RemoteDesktop::new(CaptureTarget::Pattern, None, false, 4096);
        desktop.state.security = Some(Box::default());
        assert!(matches!(
            desktop.set_lock_on_disconnect(true, false),
            Err(Problem::Denied)
        ));
        assert_eq!(desktop.take_disconnect_lock(), None);

        desktop.state.can_input = true;
        assert!(desktop.set_lock_on_disconnect(true, true).unwrap());
        assert!(!desktop.set_lock_on_disconnect(false, false).unwrap());
        assert!(!desktop.set_lock_on_disconnect(true, true).unwrap());
        assert_eq!(desktop.take_disconnect_lock(), Some(false));

        assert!(desktop.set_lock_on_disconnect(true, false).unwrap());
        desktop.suspend_input();
        assert_eq!(desktop.take_disconnect_lock(), Some(true));
        assert_eq!(desktop.take_disconnect_lock(), None);
    }

    #[cfg(target_os = "windows")]
    #[tokio::test]
    async fn initial_quality_reads_screen_refresh_before_display_inventory() {
        let Some((source, mode)) = capture_sources(CaptureKind::Screen)
            .ok()
            .into_iter()
            .flatten()
            .find_map(|source| {
                let mode = Monitor::locate(source.id, source.display_id)?
                    .current()
                    .ok()?;
                Some((source, mode))
            })
        else {
            // Headless Windows runners have no display mode to query.
            return;
        };
        let desktop = RemoteDesktop::new(
            CaptureTarget::Source {
                kind: CaptureKind::Screen,
                id: source.id,
            },
            None,
            false,
            4096,
        );
        assert!(desktop.state.selected.is_empty() && desktop.choices.is_empty());
        assert_eq!(
            desktop.refresh_source().refresh_rate(),
            u16::try_from((mode.refresh_millihz + 500) / 1000).ok()
        );
    }

    #[cfg(target_os = "windows")]
    #[test]
    fn full_resolution_video_keeps_authorized_input_and_view_only_separate() {
        let capture = CaptureRegion {
            left: -1920,
            top: 0,
            width: 1920,
            height: 1080,
        };
        let region = Region {
            left: -1920,
            top: 0,
            width: 1920,
            height: 1080,
        };
        for (input, allowed) in [(Some(NativeInput::open().unwrap()), true), (None, false)] {
            let mut session = RemoteDesktop::new(CaptureTarget::Pattern, input, false, 4096);
            session.selected_since = Instant::now() - Duration::from_secs(1);
            session.update_input_region(capture, Some(region));
            assert_eq!(session.state.can_input, allowed);
            assert_eq!((session.state.width, session.state.height), (1920, 1080));
            let generation = session.state.generation;
            assert!(session.take_text_input(generation + 1).is_err());
            let worker = session.take_text_input(generation);
            assert_eq!(worker.is_ok(), allowed);
            session.update_input_region(capture, Some(region));
            assert_eq!(session.state.can_input, allowed);
            session.update_input_region(capture, None);
            if let Ok(worker) = worker {
                let (lease, _) = worker.write("", || Ok(()));
                session.return_text_input(lease, || true);
                assert_eq!(session.state.generation, generation + 1);
            }
            assert!(!session.state.can_input);
        }
    }

    #[test]
    fn releases_input_before_the_authenticated_session_expires() {
        let start = Instant::now();
        let mut contact = ControlContact::new(start);
        assert!(contact.expired(start + CONNECT_TIME));
        contact.last = Some(start);
        assert!(!contact.interrupted(
            start + Duration::from_secs(2),
            PeerConnectionState::Connected
        ));
        for state in [
            PeerConnectionState::Disconnected,
            PeerConnectionState::Failed,
            PeerConnectionState::Closed,
        ] {
            assert!(contact.interrupted(start, state));
        }
        assert!(contact.interrupted(start + INPUT_SILENCE, PeerConnectionState::Connected));
        assert!(!contact.expired(start + Duration::from_secs(6)));
        assert!(contact.expired(start + RECOVERY_GRACE));

        let mut desktop = RemoteDesktop::new(CaptureTarget::Pattern, None, false, 4096);
        desktop.state.can_input = true;
        let generation = desktop.state.generation;
        desktop.suspend_input();
        desktop.suspend_input();
        assert!(!desktop.state.can_input);
        assert_eq!(desktop.state.generation, generation + 1);
    }
}
