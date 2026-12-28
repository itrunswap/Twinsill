use std::{
    collections::VecDeque,
    sync::{
        Arc, Mutex,
        atomic::{AtomicBool, Ordering},
    },
    time::{Duration, Instant},
};

use futures_util::{FutureExt, StreamExt, future::BoxFuture, stream::FuturesUnordered};
use nexdesk_media::{CaptureTarget, ControlPipe, HostPeer, PeerConnectionState};
use nexdesk_platform::{Clipboard, DisplayMode, InputLease, NativeInput};
use nexdesk_session::collaboration::{
    CLIPBOARD_PNG_WINDOW, Capabilities, PowerAction, Problem, Reply, Request, decode, encode,
    valid_text,
};
use nexdesk_session::control::DisplayRateCapReason;
use tokio::sync::watch;

use crate::{
    desktop_session::{Choice, MonitorLookup, RemoteDesktop, virtual_display},
    resolution::{Resolution, ResolutionWorker},
};

const MAX_JOBS: usize = 12;
const MAX_REPLIES: usize = 16;
const DIAGNOSTICS_TIMEOUT: Duration = Duration::from_millis(350);
const POWER_ACK_DELAY: Duration = Duration::from_millis(100);

mod clipboard;
mod quality;

#[derive(Clone)]
pub(crate) struct SessionAlive {
    stopped: Arc<AtomicBool>,
    revoked: watch::Receiver<u64>,
    shutdown: watch::Receiver<bool>,
    closed: Option<watch::Receiver<bool>>,
}

impl SessionAlive {
    pub fn new(
        revoked: watch::Receiver<u64>,
        shutdown: watch::Receiver<bool>,
        closed: Option<watch::Receiver<bool>>,
    ) -> Self {
        Self {
            stopped: Arc::new(AtomicBool::new(false)),
            revoked,
            shutdown,
            closed,
        }
    }

    fn check(&self) -> Result<(), Problem> {
        if self.stopped.load(Ordering::Acquire)
            || self.revoked.has_changed().unwrap_or(true)
            || self.shutdown.has_changed().unwrap_or(true)
            || self
                .closed
                .as_ref()
                .is_some_and(|closed| closed.has_changed().unwrap_or(true))
        {
            Err(Problem::Disconnected)
        } else {
            Ok(())
        }
    }
}

#[derive(Default)]
struct WakeRelay {
    enabled: bool,
    sent: VecDeque<Instant>,
}

impl WakeRelay {
    fn accept(&mut self, mac: &str, now: Instant) -> Result<nexdesk_core::MacAddress, Problem> {
        if !self.enabled {
            return Err(Problem::Denied);
        }
        let mac = mac.parse().map_err(|_| Problem::Invalid)?;
        self.sent
            .retain(|t| now.duration_since(*t) < Duration::from_secs(60));
        if self.sent.len() >= 5 {
            return Err(Problem::Busy);
        }
        self.sent.push_back(now);
        Ok(mac)
    }
}

pub(crate) struct Collaboration {
    wake: WakeRelay,
    pub quick: Option<Arc<crate::quick_files::QuickSession>>,
    pipe: Option<ControlPipe>,
    pending: VecDeque<(Vec<u8>, Instant)>,
    capabilities: Capabilities,
    clipboard_media: bool,
    file_root: Option<Arc<nexdesk_files::Root>>,
    resolution: Arc<ResolutionWorker>,
    clipboard: Arc<Mutex<Option<clipboard::ClipboardSession>>>,
    jobs: FuturesUnordered<BoxFuture<'static, Completed>>,
    display_busy: bool,
    quality: quality::DisplayQuality,
    clipboard_busy: bool,
    clipboard_queue: VecDeque<(u64, Request, Instant)>,
    alive: SessionAlive,
}

pub(crate) enum Event {
    Request(u64, Request),
    Complete(Completed),
    Closed,
}

pub(crate) struct Completed {
    id: Option<u64>,
    reply: Result<Reply, Problem>,
    update: Update,
}

enum Update {
    None,
    Quality(Option<DisplayRateCapReason>),
    Clipboard,
    Virtual(Option<virtual_display::Change>),
    Display(Option<(Choice, &'static str)>),
    Text(Option<InputLease<NativeInput>>),
}

enum DisplayWork {
    Apply(MonitorLookup, DisplayMode, CaptureTarget),
    Confirm(u64, bool),
    Rollback(u64, CaptureTarget),
    Expire(CaptureTarget),
    Select(CaptureTarget),
}

impl Collaboration {
    pub fn new(
        pipe: Option<ControlPipe>,
        capabilities: Capabilities,
        clipboard_media: bool,
        file_root: Option<Arc<nexdesk_files::Root>>,
        alive: SessionAlive,
    ) -> Self {
        Self {
            pipe,
            pending: VecDeque::new(),
            wake: WakeRelay::default(),
            capabilities,
            clipboard_media,
            quick: None,
            file_root,
            resolution: Arc::default(),
            clipboard: Arc::new(Mutex::new(None)),
            jobs: FuturesUnordered::new(),
            display_busy: false,
            quality: quality::DisplayQuality::default(),
            clipboard_busy: false,
            clipboard_queue: VecDeque::new(),
            alive,
        }
    }

    pub fn configure_wake(&mut self, video: bool, grant: nexdesk_session::control::Grant) -> bool {
        self.wake.enabled = video && grant == nexdesk_session::control::Grant::Control;
        self.wake.enabled
    }

    pub async fn next(&mut self) -> Event {
        tokio::select! {
            Some(job) = self.jobs.next(), if !self.jobs.is_empty() => Event::Complete(job),
            packet = async { self.pipe.as_mut()?.recv().await },
                if self.pipe.is_some() && self.pending.len() < MAX_REPLIES => {
                match packet.as_deref().and_then(decode::<Request>) {
                    Some((id, request, data)) if data.is_empty() => Event::Request(id, request),
                    _ => Event::Closed,
                }
            }
            else => std::future::pending().await,
        }
    }

    pub fn tick(&mut self, peer: &Arc<HostPeer>, desktop: &mut RemoteDesktop) {
        self.flush();
        if let Ok(mut session) = self.clipboard.try_lock()
            && let Some(clipboard) = session.as_mut()
        {
            clipboard.expire();
        }
        if desktop.refresh_virtual(self.pipe.is_some())
            && !self.display_busy
            && self.alive.check().is_ok()
        {
            self.virtual_display(
                None,
                virtual_display::Work::Remove { force: true },
                peer,
                desktop,
            );
        }
        if !self.display_busy && self.resolution.expired() && self.alive.check().is_ok() {
            self.display(
                None,
                DisplayWork::Expire(desktop.target()),
                None,
                peer,
                desktop,
            );
        }
        self.refresh_quality(peer, desktop);
    }

    fn refresh_quality(&mut self, peer: &Arc<HostPeer>, desktop: &RemoteDesktop) {
        let now = Instant::now();
        if let Some(id) = self.quality.expire(now) {
            self.reply(id, Err(Problem::Expired));
        }
        if self.display_busy || self.jobs.len() >= MAX_JOBS {
            return;
        }
        let Some(probe) = self.quality.start(now) else {
            return;
        };
        let id = probe.id;
        let work = probe.run(
            desktop.refresh_source(),
            self.resolution.clone(),
            peer.clone(),
            self.alive.clone(),
        );
        self.jobs.push(
            async move {
                let (reply, reason) = match work.await {
                    Ok((quality, reason)) => (Ok(Reply::Quality { quality }), reason),
                    Err(problem) => (Err(problem), None),
                };
                Completed {
                    id,
                    reply,
                    update: Update::Quality(reason),
                }
            }
            .boxed(),
        );
    }

    pub fn recover_virtual(&mut self, peer: &Arc<HostPeer>, desktop: &mut RemoteDesktop) -> bool {
        if self.display_busy || !desktop.can_recover_virtual() || self.alive.check().is_err() {
            return false;
        }
        self.virtual_display(
            None,
            virtual_display::Work::Remove { force: true },
            peer,
            desktop,
        );
        true
    }

    pub fn display_busy(&self) -> bool {
        self.display_busy
    }

    pub fn select(
        &mut self,
        choice: Choice,
        notice: &'static str,
        peer: &Arc<HostPeer>,
        desktop: &mut RemoteDesktop,
    ) {
        if !self.display_busy && self.alive.check().is_ok() {
            self.display(
                None,
                DisplayWork::Select(choice.target()),
                Some((choice, notice)),
                peer,
                desktop,
            );
        }
    }

    pub fn handle(&mut self, event: Event, peer: &Arc<HostPeer>, desktop: &mut RemoteDesktop) {
        if self.alive.check().is_err() {
            return;
        }
        match event {
            Event::Request(id, request) => {
                if let Err(problem) = self.dispatch(id, request, peer, desktop) {
                    self.reply(id, Err(problem));
                }
            }
            Event::Complete(Completed { id, reply, update }) => {
                match update {
                    Update::None => {}
                    Update::Quality(reason) => {
                        let current = self.quality.finish(reply.is_ok(), Instant::now());
                        self.refresh_quality(peer, desktop);
                        if !current {
                            return;
                        }
                        if let (Some(requested), Ok(Reply::Quality { quality })) =
                            (self.quality.requested, &reply)
                        {
                            desktop.report_display_rate(requested.fps, quality.fps, reason);
                        }
                    }
                    Update::Clipboard => {
                        self.clipboard_busy = false;
                        if let Some((id, request, deadline)) = self.clipboard_queue.pop_front() {
                            self.start_clipboard(id, request, Arc::downgrade(peer), deadline);
                        }
                    }
                    Update::Virtual(change) => {
                        self.display_busy = false;
                        desktop.finish_virtual(change);
                        self.refresh_quality(peer, desktop);
                    }
                    Update::Display(selected) => {
                        self.display_busy = false;
                        desktop.end_mode_change(selected, reply.is_ok());
                        self.refresh_quality(peer, desktop);
                    }
                    Update::Text(input) => desktop.return_text_input(input, || {
                        !matches!(reply, Err(Problem::Disconnected))
                            && self.alive.check().is_ok()
                            && peer.connection_state() == PeerConnectionState::Connected
                    }),
                }
                if let Some(id) = id {
                    self.reply(id, reply);
                }
            }
            Event::Closed => {
                desktop.privacy.stop();
                self.pipe = None;
                self.pending.clear();
                self.clipboard_queue.clear();
                self.clipboard = Arc::default();
            }
        }
    }

    pub fn cancel(&mut self) {
        self.alive.stopped.store(true, Ordering::Release);
        self.jobs.clear();
        self.clipboard_queue.clear();
        self.clipboard = Arc::default();
    }

    pub async fn restore(&mut self) {
        self.resolution.restore().await;
    }

    fn dispatch(
        &mut self,
        id: u64,
        request: Request,
        peer: &Arc<HostPeer>,
        desktop: &mut RemoteDesktop,
    ) -> Result<(), Problem> {
        if self.jobs.len() >= MAX_JOBS && !matches!(request, Request::PowerAction { .. }) {
            return Err(Problem::Busy);
        }
        match request {
            Request::WakeLan { mac } => {
                self.alive.check()?;
                let mac = self.wake.accept(&mac, Instant::now())?;
                let alive = self.alive.clone();
                self.job(
                    id,
                    Update::None,
                    blocking(move || {
                        alive.check()?;
                        nexdesk_platform::send_wol(mac, None).map_err(|_| Problem::Unavailable)?;
                        Ok(Reply::Ok)
                    }),
                );
            }
            Request::AskQuickFiles => {
                self.quick.as_ref().ok_or(Problem::Denied)?.ask()?;
                self.reply(id, Ok(Reply::Ok));
            }
            Request::Quality { quality } => {
                self.quality.request(id, quality, Instant::now())?;
                self.refresh_quality(peer, desktop);
            }
            Request::Diagnostics { include_devices } => {
                let peer = peer.clone();
                #[cfg(any(target_os = "windows", target_os = "macos"))]
                let target = (!self.display_busy).then(|| desktop.refresh_source());
                self.job(id, Update::None, async move {
                    let mut media = tokio::time::timeout(DIAGNOSTICS_TIMEOUT, peer.stats())
                        .await
                        .map_err(|_| Problem::Unavailable)?
                        .map_err(|_| Problem::Unavailable)?;
                    // System probing runs once. Display scale is read off the
                    // session loop because it can change during a connection.
                    let hardware = tokio::task::spawn_blocking(move || {
                        #[cfg(any(target_os = "windows", target_os = "macos"))]
                        let scale = target.and_then(|display| display.scale_percent());
                        #[cfg(not(any(target_os = "windows", target_os = "macos")))]
                        let scale = None;
                        let devices = include_devices.then(nexdesk_platform::probe_devices);
                        (nexdesk_platform::system_info().clone(), scale, devices)
                    });
                    // Slow driver probes must not prevent diagnostics from
                    // proving liveness on a static desktop.
                    let deadline = if include_devices {
                        Duration::from_millis(1500)
                    } else {
                        DIAGNOSTICS_TIMEOUT
                    };
                    if let Ok(Ok((system, scale, devices))) =
                        tokio::time::timeout(deadline, hardware).await
                    {
                        media.system = Some(system);
                        media.display_scale_percent = scale;
                        media.devices = devices;
                    }
                    Ok(Reply::Diagnostics {
                        media: Box::new(media),
                        audio: peer.sound(),
                    })
                });
            }
            Request::SetPrivacyControl { feature, enabled } => {
                desktop
                    .privacy
                    .request(id, feature, enabled, desktop.can_input())?;
            }
            Request::SetLockOnDisconnect {
                enabled,
                only_if_unset,
            } => {
                let enabled = desktop.set_lock_on_disconnect(enabled, only_if_unset)?;
                self.reply(id, Ok(Reply::LockOnDisconnect { enabled }));
            }
            Request::PowerAction { action } => {
                let pipe = self.pipe.as_ref().ok_or(Problem::Disconnected)?;
                schedule_power_action(
                    desktop.can_input(),
                    self.alive.clone(),
                    action,
                    // Commit only after the ACK enters the reliable channel.
                    // Under backpressure reply Busy through the normal queue.
                    || {
                        self.pending.is_empty()
                            && encode(id, &Ok::<_, Problem>(Reply::Ok), Vec::new())
                                .is_some_and(|reply| pipe.send(&reply))
                    },
                    execute_power_action,
                )?;
            }
            Request::ClipboardRead
            | Request::ClipboardWrite { .. }
            | Request::ClipboardProbe
            | Request::ClipboardFetch { .. }
            | Request::ClipboardPush { .. }
            | Request::ClipboardMediaProbe
            | Request::ClipboardTextProbe { .. }
            | Request::ClipboardFiles { .. }
            | Request::ClipboardPngFetch { .. }
            | Request::ClipboardPngPush { .. } => {
                self.clipboard(id, request, Arc::downgrade(peer))?
            }
            Request::Text { generation, text } => {
                self.require(Capabilities::TEXT)?;
                if !valid_text(&text) {
                    return Err(Problem::Invalid);
                }
                let input = desktop.take_text_input(generation)?;
                let alive = self.alive.clone();
                let peer = Arc::downgrade(peer);
                self.jobs.push(
                    async move {
                        let work = tokio::task::spawn_blocking(move || {
                            input.write(&text, || {
                                alive.check()?;
                                peer.upgrade()
                                    .is_some_and(|peer| {
                                        peer.connection_state() == PeerConnectionState::Connected
                                    })
                                    .then_some(())
                                    .ok_or(Problem::Disconnected)
                            })
                        })
                        .await;
                        let (update, reply) = match work {
                            Ok((input, reply)) => (Update::Text(input), reply.map(|()| Reply::Ok)),
                            Err(_) => (Update::Text(None), Err(Problem::Unavailable)),
                        };
                        Completed {
                            id: Some(id),
                            reply,
                            update,
                        }
                    }
                    .boxed(),
                );
            }
            Request::CreateVirtualDisplay {
                width,
                height,
                fps,
                scale_percent,
            } => {
                self.require_display()?;
                let work = desktop.virtual_work(Some(nexdesk_platform::VirtualDisplaySpec {
                    width,
                    height,
                    fps,
                    scale_percent,
                }))?;
                self.virtual_display(Some(id), work, peer, desktop);
            }
            Request::RemoveVirtualDisplay => {
                self.require_display()?;
                let work = desktop.virtual_work(None)?;
                self.virtual_display(Some(id), work, peer, desktop);
            }
            Request::Modes { display, preferred } => {
                self.require(Capabilities::DISPLAY)?;
                if self.display_busy {
                    return Err(Problem::Busy);
                }
                let display = desktop
                    .lookup_monitor(display)
                    .ok_or(Problem::Unavailable)?;
                self.job(
                    id,
                    Update::None,
                    blocking(move || {
                        Resolution::modes(display.locate().ok_or(Problem::Unavailable)?, preferred)
                    }),
                );
            }
            Request::Apply { display, mode } => {
                self.require_display()?;
                let display = desktop
                    .lookup_monitor(display)
                    .ok_or(Problem::Unavailable)?;
                self.display(
                    Some(id),
                    DisplayWork::Apply(display, mode, desktop.target()),
                    None,
                    peer,
                    desktop,
                );
            }
            Request::Confirm { token } => {
                self.require_display()?;
                self.display(
                    Some(id),
                    DisplayWork::Confirm(token, desktop.has_picture()),
                    None,
                    peer,
                    desktop,
                );
            }
            Request::Rollback { token } => {
                self.require_display()?;
                self.display(
                    Some(id),
                    DisplayWork::Rollback(token, desktop.target()),
                    None,
                    peer,
                    desktop,
                );
            }
        }
        Ok(())
    }

    fn job(
        &mut self,
        id: u64,
        update: Update,
        task: impl Future<Output = Result<Reply, Problem>> + Send + 'static,
    ) {
        self.jobs.push(
            async move {
                Completed {
                    id: Some(id),
                    reply: task.await,
                    update,
                }
            }
            .boxed(),
        );
    }

    fn virtual_display(
        &mut self,
        id: Option<u64>,
        work: virtual_display::Work,
        peer: &Arc<HostPeer>,
        desktop: &mut RemoteDesktop,
    ) {
        self.display_busy = true;
        self.quality.invalidate();
        desktop.begin_mode_change();
        let peer = peer.clone();
        let worker = self.resolution.clone();
        let alive = self.alive.clone();
        self.jobs.push(
            async move {
                let result = worker
                    .run(move |resolution| work.run(resolution, &peer, || alive.check()))
                    .await
                    .and_then(|result| result);
                let (reply, change) = match result {
                    Ok(change) if change.failed => (Err(Problem::Unavailable), Some(change)),
                    Ok(change) => (Ok(Reply::Ok), Some(change)),
                    Err(error) => (Err(error), None),
                };
                Completed {
                    id,
                    reply,
                    update: Update::Virtual(change),
                }
            }
            .boxed(),
        );
    }

    fn display(
        &mut self,
        id: Option<u64>,
        work: DisplayWork,
        selected: Option<(Choice, &'static str)>,
        peer: &Arc<HostPeer>,
        desktop: &mut RemoteDesktop,
    ) {
        self.display_busy = true;
        if !matches!(work, DisplayWork::Confirm(..)) {
            self.quality.invalidate();
            desktop.begin_mode_change();
        }
        let peer = peer.clone();
        let worker = self.resolution.clone();
        let alive = self.alive.clone();
        self.jobs.push(
            async move {
                let reply = worker
                    .run(move |resolution| work.run(resolution, &peer, &alive))
                    .await
                    .and_then(|reply| reply);
                Completed {
                    id,
                    reply,
                    update: Update::Display(selected),
                }
            }
            .boxed(),
        );
    }

    fn flush(&mut self) {
        let Some(pipe) = &self.pipe else { return };
        while let Some((packet, deadline)) = self.pending.front() {
            if Instant::now() < *deadline && !pipe.is_closed() && !pipe.send(packet) {
                break;
            }
            self.pending.pop_front();
        }
    }

    pub(crate) fn reply(&mut self, id: u64, reply: Result<Reply, Problem>) {
        let Some(pipe) = &self.pipe else { return };
        let Some(packet) = encode(id, &reply, Vec::new()).or_else(|| {
            encode(
                id,
                &Result::<Reply, Problem>::Err(Problem::Invalid),
                Vec::new(),
            )
        }) else {
            return;
        };
        if pipe.is_closed() || self.pending.is_empty() && pipe.send(&packet) {
            return;
        }
        self.pending
            .push_back((packet, Instant::now() + Duration::from_secs(5)));
    }

    fn require_display(&self) -> Result<(), Problem> {
        self.require(Capabilities::DISPLAY)?;
        if self.display_busy {
            Err(Problem::Busy)
        } else {
            Ok(())
        }
    }

    fn require(&self, capability: Capabilities) -> Result<(), Problem> {
        if self.capabilities.includes(capability) {
            Ok(())
        } else {
            Err(Problem::Denied)
        }
    }

    fn clipboard(
        &mut self,
        id: u64,
        request: Request,
        peer: std::sync::Weak<HostPeer>,
    ) -> Result<(), Problem> {
        self.require(Capabilities::CLIPBOARD)?;
        if request.clipboard_media() && !self.clipboard_media {
            return Err(Problem::Denied);
        }
        if matches!(request, Request::ClipboardFiles { .. })
            && !self.quick.as_ref().is_some_and(|q| q.can_export())
        {
            self.require(Capabilities::FILE_READ)?;
            if self.file_root.is_none() {
                return Err(Problem::Denied);
            }
        }
        if request.clipboard_media() && !Clipboard::media_supported() {
            return Err(Problem::Unsupported);
        }
        let deadline = Instant::now() + Duration::from_secs(5);
        if self.clipboard_busy {
            // Accept one bounded window in channel order. Never race two OS
            // calls or let queueing extend a pending write's deadline.
            if !request.clipboard_png() || self.clipboard_queue.len() >= CLIPBOARD_PNG_WINDOW - 1 {
                return Err(Problem::Busy);
            }
            self.clipboard_queue.push_back((id, request, deadline));
        } else {
            self.start_clipboard(id, request, peer, deadline);
        }
        Ok(())
    }

    fn start_clipboard(
        &mut self,
        id: u64,
        request: Request,
        peer: std::sync::Weak<HostPeer>,
        deadline: Instant,
    ) {
        self.clipboard_busy = true;
        let session = self.clipboard.clone();
        let file_root = self.file_root.clone();
        let quick = self.quick.clone();
        let alive = self.alive.clone();
        self.job(
            id,
            Update::Clipboard,
            blocking(move || {
                let mut active = session.lock().map_err(|_| Problem::Unavailable)?;
                alive.check()?;
                if active.is_none() {
                    if request.clipboard_png() || matches!(request, Request::ClipboardFiles { .. })
                    {
                        // No revision was ever issued on this attachment.
                        return Err(Problem::Changed);
                    }
                    let mut session = clipboard::ClipboardSession::open(file_root)?;
                    session.quick = quick;
                    *active = Some(session);
                }
                let clipboard = active.as_mut().ok_or(Problem::Unavailable)?;
                clipboard.execute(request, || {
                    alive.check()?;
                    // When the channel closes the worker loses the session's
                    // only other reference, including during a blocked OS call.
                    if Arc::strong_count(&session) == 1
                        || !peer.upgrade().is_some_and(|peer| {
                            peer.connection_state() == nexdesk_media::PeerConnectionState::Connected
                        })
                    {
                        return Err(Problem::Disconnected);
                    }
                    if Instant::now() >= deadline {
                        return Err(Problem::Expired);
                    }
                    Ok(())
                })
            }),
        );
    }
}

// A physical capture can report its native size or the even-padded size
// published in DesktopState. A smaller frame is never evidence of the mode.
fn matches_preview(mode: DisplayMode, source: nexdesk_media::FrameSize) -> bool {
    let matches = |physical: u32, captured: u32| {
        captured == physical || physical % 2 == 1 && captured == physical.saturating_add(1)
    };
    matches(mode.width, source.width) && matches(mode.height, source.height)
}

impl DisplayWork {
    fn run(
        self,
        resolution: &mut Resolution,
        peer: &HostPeer,
        alive: &SessionAlive,
    ) -> Result<Reply, Problem> {
        alive.check()?;
        let (reply, switch) = match self {
            Self::Apply(display, mode, target) => {
                let monitor = display.locate().ok_or(Problem::Unavailable)?;
                alive.check()?;
                (resolution.apply(monitor, mode)?, Some(target))
            }
            Self::Confirm(token, visible) => {
                let mode = resolution.pending(token).ok_or(Problem::Expired)?;
                if !visible
                    || !peer
                        .status()
                        .source_size()
                        .is_some_and(|source| matches_preview(mode, source))
                {
                    return Err(Problem::Busy);
                }
                (resolution.confirm(token)?, None)
            }
            Self::Rollback(token, target) => (resolution.rollback(token)?, Some(target)),
            Self::Expire(target) => (Reply::Ok, resolution.tick().then_some(target)),
            Self::Select(target) => {
                resolution.restore();
                (Reply::Ok, Some(target))
            }
        };
        if let Some(target) = switch {
            alive.check()?;
            peer.switch_source(target)
                .map_err(|_| Problem::Unavailable)?;
        }
        Ok(reply)
    }
}

impl Drop for Collaboration {
    fn drop(&mut self) {
        self.cancel();
    }
}

async fn blocking(
    operation: impl FnOnce() -> Result<Reply, Problem> + Send + 'static,
) -> Result<Reply, Problem> {
    tokio::task::spawn_blocking(operation)
        .await
        .map_err(|_| Problem::Unavailable)?
}

fn schedule_power_action(
    can_input: bool,
    alive: SessionAlive,
    action: PowerAction,
    send_ack: impl FnOnce() -> bool,
    execute: impl FnOnce(PowerAction) -> bool + Send + 'static,
) -> Result<(), Problem> {
    if !can_input {
        return Err(Problem::Denied);
    }
    alive.check()?;
    if !send_ack() {
        return Err(Problem::Busy);
    }

    tokio::spawn(async move {
        tokio::time::sleep(POWER_ACK_DELAY).await;
        let _ = tokio::task::spawn_blocking(move || {
            if alive.check().is_ok() && !execute(action) {
                eprintln!("Remote power action {action:?} was rejected by the operating system");
            }
        })
        .await;
    });
    Ok(())
}

fn execute_power_action(action: PowerAction) -> bool {
    match action {
        PowerAction::Lock => nexdesk_platform::lock_screen(),
        PowerAction::Restart => nexdesk_platform::restart_computer(),
        PowerAction::Shutdown => nexdesk_platform::shutdown_computer(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn preview_only_allows_native_or_even_padded_frames() {
        for (width, height) in [(1366, 768), (1365, 768), (1366, 767), (1365, 767)] {
            let mode = DisplayMode {
                width,
                height,
                refresh_millihz: 60_000,
            };
            for actual_width in width - 2..=width + 2 {
                for actual_height in height - 2..=height + 2 {
                    let source = nexdesk_media::FrameSize {
                        width: actual_width,
                        height: actual_height,
                    };
                    assert_eq!(
                        matches_preview(mode, source),
                        [width, 1366].contains(&actual_width)
                            && [height, 768].contains(&actual_height),
                        "{mode:?} {source:?}"
                    );
                }
            }
        }
    }

    #[test]
    fn clipboard_requires_grant_and_serializes_os_access() {
        let (_revoke, revoked) = watch::channel(0);
        let (_shutdown, shutdown) = watch::channel(false);
        let alive = SessionAlive::new(revoked, shutdown, None);
        let mut handler = Collaboration::new(None, Capabilities::default(), false, None, alive);
        for request in [
            Request::ClipboardProbe,
            Request::ClipboardMediaProbe,
            Request::ClipboardPngFetch {
                version: 1,
                offset: 0,
            },
            Request::ClipboardPngPush {
                version: 1,
                transfer: 1,
                offset: 0,
                data: "YQ==".into(),
                finish: true,
            },
            Request::ClipboardFetch {
                version: 1,
                offset: 0,
            },
            Request::ClipboardPush {
                version: 1,
                transfer: 1,
                offset: 0,
                text: "a".into(),
                finish: true,
            },
        ] {
            assert_eq!(
                handler.clipboard(1, request, std::sync::Weak::new()),
                Err(Problem::Denied)
            );
        }
        handler.capabilities = Capabilities::CLIPBOARD;
        for request in [
            Request::ClipboardMediaProbe,
            Request::ClipboardTextProbe { version: 1 },
            Request::ClipboardPngFetch {
                version: 1,
                offset: 0,
            },
            Request::ClipboardPngPush {
                version: 1,
                transfer: 1,
                offset: 0,
                data: "YQ==".into(),
                finish: true,
            },
        ] {
            assert_eq!(
                handler.clipboard(1, request, std::sync::Weak::new()),
                Err(Problem::Denied)
            );
        }
        handler.clipboard_media = true;
        assert_eq!(
            handler.clipboard(
                1,
                Request::ClipboardFiles { version: 1 },
                std::sync::Weak::new()
            ),
            Err(Problem::Denied)
        );
        handler.clipboard_busy = true;
        assert_eq!(
            handler.clipboard(2, Request::ClipboardProbe, std::sync::Weak::new()),
            Err(Problem::Busy)
        );
        assert!(handler.jobs.is_empty());
        let png = || Request::ClipboardPngFetch {
            version: 1,
            offset: 0,
        };
        if Clipboard::media_supported() {
            for id in 1..CLIPBOARD_PNG_WINDOW as u64 {
                assert_eq!(handler.clipboard(id, png(), std::sync::Weak::new()), Ok(()));
            }
            assert_eq!(
                handler.clipboard(9, png(), std::sync::Weak::new()),
                Err(Problem::Busy)
            );
            assert_eq!(handler.clipboard_queue.pop_front().unwrap().0, 1);
            handler.cancel();
            assert!(handler.clipboard_queue.is_empty());
        } else {
            assert_eq!(
                handler.clipboard(9, png(), std::sync::Weak::new()),
                Err(Problem::Unsupported)
            );
        }
    }

    #[tokio::test]
    async fn power_requires_control_and_ack_capacity() {
        let (_revoke, revoked) = watch::channel(0);
        let (_shutdown, shutdown) = watch::channel(false);
        let alive = SessionAlive::new(revoked, shutdown, None);
        for action in [
            PowerAction::Lock,
            PowerAction::Restart,
            PowerAction::Shutdown,
        ] {
            assert_eq!(
                schedule_power_action(
                    false,
                    alive.clone(),
                    action,
                    || panic!("view-only ACK"),
                    |_| panic!("view-only power")
                ),
                Err(Problem::Denied)
            );
            assert_eq!(
                schedule_power_action(
                    true,
                    alive.clone(),
                    action,
                    || false,
                    |_| panic!("power without ACK")
                ),
                Err(Problem::Busy)
            );
        }
    }

    #[tokio::test(start_paused = true)]
    async fn power_waits_after_ack_and_skips_revoked_sessions() {
        let (revoke, revoked) = watch::channel(0);
        let (_shutdown, shutdown) = watch::channel(false);
        let alive = SessionAlive::new(revoked, shutdown, None);
        let (executed, mut result) = tokio::sync::oneshot::channel();
        let mut ack_at = None;
        schedule_power_action(
            true,
            alive.clone(),
            PowerAction::Lock,
            || {
                ack_at = Some(tokio::time::Instant::now());
                true
            },
            move |action| executed.send(action).is_ok(),
        )
        .unwrap();
        let ack_at = ack_at.unwrap();
        tokio::time::sleep(POWER_ACK_DELAY / 2).await;
        assert!(matches!(
            result.try_recv(),
            Err(tokio::sync::oneshot::error::TryRecvError::Empty)
        ));
        assert_eq!(result.await.unwrap(), PowerAction::Lock);
        assert!(ack_at.elapsed() >= POWER_ACK_DELAY);

        let (executed, result) = tokio::sync::oneshot::channel();
        schedule_power_action(
            true,
            alive,
            PowerAction::Shutdown,
            || true,
            move |action| executed.send(action).is_ok(),
        )
        .unwrap();
        revoke.send(1).unwrap();
        assert!(result.await.is_err());
    }

    #[tokio::test(start_paused = true)]
    async fn dropping_the_session_cancels_deferred_power() {
        let (_revoke, revoked) = watch::channel(0);
        let (_shutdown, shutdown) = watch::channel(false);
        let alive = SessionAlive::new(revoked, shutdown, None);
        let session = Collaboration::new(None, Capabilities::default(), false, None, alive.clone());
        let (executed, result) = tokio::sync::oneshot::channel();
        schedule_power_action(
            true,
            alive,
            PowerAction::Restart,
            || true,
            move |action| executed.send(action).is_ok(),
        )
        .unwrap();
        drop(session);
        assert!(result.await.is_err());
    }

    #[tokio::test]
    async fn wake_requires_control_and_limits_each_rolling_minute() {
        use nexdesk_session::control::Grant;
        let (_revoke, revoked) = watch::channel(0);
        let (_stop, shutdown) = watch::channel(false);
        let mut handler = Collaboration::new(
            None,
            Capabilities::default(),
            false,
            None,
            SessionAlive::new(revoked, shutdown, None),
        );
        let now = Instant::now();
        let mac = "02:11:22:33:44:55";
        for (video, grant) in [(true, Grant::View), (false, Grant::Control)] {
            assert!(!handler.configure_wake(video, grant));
            assert_eq!(handler.wake.accept(mac, now), Err(Problem::Denied));
        }
        assert!(handler.configure_wake(true, Grant::Control));
        assert_eq!(
            handler.wake.accept("ff:ff:ff:ff:ff:ff", now),
            Err(Problem::Invalid)
        );
        for _ in 0..5 {
            assert!(handler.wake.accept(mac, now).is_ok());
        }
        assert_eq!(
            handler.wake.accept(mac, now + Duration::from_secs(59)),
            Err(Problem::Busy)
        );
        assert!(
            handler
                .wake
                .accept(mac, now + Duration::from_secs(60))
                .is_ok()
        );
    }

    #[tokio::test]
    async fn a_slow_job_does_not_delay_another_reply() {
        let (revoke, revoked) = watch::channel(0);
        let (_shutdown, shutdown) = watch::channel(false);
        let alive = SessionAlive::new(revoked, shutdown, None);
        let mut collaboration =
            Collaboration::new(None, Capabilities::default(), false, None, alive.clone());
        collaboration.job(1, Update::None, std::future::pending());
        collaboration.job(2, Update::None, async { Ok(Reply::Ok) });
        let ready = tokio::time::timeout(Duration::from_secs(1), collaboration.next()).await;
        assert!(matches!(
            ready,
            Ok(Event::Complete(Completed { id: Some(2), .. }))
        ));
        revoke.send(1).unwrap();
        assert!(matches!(alive.check(), Err(Problem::Disconnected)));
        collaboration.cancel();
        assert!(collaboration.jobs.is_empty());
    }
}
