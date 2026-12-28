//! Only a live control session can own these OS resources. The worker keeps
//! native UI calls, process startup and device driver waits off the input loop.
use nexdesk_platform::{PrivacyCapabilities, PrivacyError, PrivacyGuard};
use nexdesk_session::{
    collaboration::{PrivacyFeature, Problem, Reply},
    control::{Grant, PrivacyAvailabilityReason, SessionSecurity},
};
use std::{
    sync::{
        Arc, Mutex,
        atomic::{AtomicU32, Ordering},
        mpsc,
    },
    time::Duration,
};
use tokio::sync::{mpsc as events, watch};

type Command = (u64, PrivacyFeature, bool);
pub(crate) enum Change {
    Applied(u64, Result<(), Problem>, u32),
    State(u32),
    Escape,
    Stopped,
}
pub(crate) struct PrivacySession {
    policy: Option<watch::Receiver<u32>>,
    grant: Grant,
    allowed: Arc<AtomicU32>,
    active: u32,
    escaped: bool,
    pending: Option<u64>,
    commands: Option<mpsc::SyncSender<Command>>,
    events: events::Sender<Change>,
    pub(crate) changes: events::Receiver<Change>,
}

impl Default for PrivacySession {
    fn default() -> Self {
        // At most one pending RPC, two local state transitions and shutdown.
        let (events, changes) = events::channel(8);
        Self {
            policy: None,
            grant: Grant::View,
            allowed: Arc::default(),
            active: 0,
            escaped: false,
            pending: None,
            commands: None,
            events,
            changes,
        }
    }
}

impl PrivacySession {
    pub fn configure(&mut self, grant: Grant, policy: watch::Receiver<u32>) {
        self.grant = grant;
        self.policy = Some(policy);
    }

    fn permitted(&self) -> u32 {
        if self.grant != Grant::Control || self.escaped {
            return 0;
        }
        self.policy.as_ref().map_or(0, |p| *p.borrow())
    }

    pub fn refresh(
        &mut self,
        can_input: bool,
        capture: Option<&str>,
        security: Option<&mut SessionSecurity>,
    ) {
        let Some(security) = security else {
            self.allowed.store(0, Ordering::Release);
            return;
        };
        #[cfg(target_os = "macos")]
        let capture =
            if capture == Some("ScreenCaptureKit") && nexdesk_media::private_capture_ready() {
                Some("ScreenCaptureKit (filtered)")
            } else {
                None
            };
        let permitted = self.permitted();
        let platform = PrivacyCapabilities::probe();
        let filtered = platform.for_capture(capture).bits();
        let bits = if can_input { permitted & filtered } else { 0 };
        self.allowed.store(bits, Ordering::Release);
        security.privacy_capabilities = Some(bits);
        security.privacy_active = Some(self.active);
        let reason = |feature| {
            Some(availability(feature, platform.bits(), self.escaped, permitted, filtered) as i32)
        };
        security.privacy_screen_reason = reason(PrivacyCapabilities::SCREEN);
        security.local_mute_reason = reason(PrivacyCapabilities::MUTE);
    }

    pub fn request(
        &mut self,
        id: u64,
        feature: PrivacyFeature,
        enabled: bool,
        can_input: bool,
    ) -> Result<(), Problem> {
        if !can_input || self.permitted() & feature as u32 == 0 {
            return Err(Problem::Denied);
        }
        if self.allowed.load(Ordering::Acquire) & feature as u32 == 0 {
            return Err(Problem::Unsupported);
        }
        if self.pending.is_some() {
            return Err(Problem::Busy);
        }
        if self.commands.is_none() {
            let policy = self.policy.clone().ok_or(Problem::Denied)?;
            let (send, recv) = mpsc::sync_channel(1);
            let allowed = self.allowed.clone();
            let events = self.events.clone();
            std::thread::Builder::new()
                .name("twinsill-privacy".into())
                .spawn(move || {
                    worker(recv, &events, &allowed, policy);
                    let _ = events.blocking_send(Change::Stopped);
                })
                .map_err(|_| Problem::Unavailable)?;
            self.commands = Some(send);
        }
        self.commands
            .as_ref()
            .ok_or(Problem::Unavailable)?
            .try_send((id, feature, enabled))
            .map_err(|_| Problem::Busy)?;
        self.pending = Some(id);
        Ok(())
    }

    pub fn observe(&mut self, event: Change) -> Option<(u64, Result<Reply, Problem>)> {
        match event {
            Change::Escape => {
                self.escaped = true;
                self.allowed.store(0, Ordering::Release);
                self.active &= PrivacyCapabilities::MUTE;
            }
            Change::Applied(id, result, bits) => {
                self.active = bits;
                if self.pending.take() == Some(id) {
                    return Some((id, result.map(|_| Reply::PrivacyControl { active: bits })));
                }
            }
            Change::State(bits) => self.active = bits,
            Change::Stopped => {
                self.active = 0;
                self.commands = None;
                return self
                    .pending
                    .take()
                    .map(|id| (id, Err(Problem::Unavailable)));
            }
        }
        None
    }
    pub fn stop(&mut self) {
        self.escaped = true;
        self.allowed.store(0, Ordering::Release);
        self.commands = None;
    }
}
fn availability(
    feature: u32,
    platform: u32,
    escaped: bool,
    permitted: u32,
    filtered: u32,
) -> PrivacyAvailabilityReason {
    use PrivacyAvailabilityReason::*;
    if platform & feature == 0 {
        Unsupported
    } else if escaped {
        EscapedLocally
    } else if permitted & feature == 0 {
        DeniedByHost
    } else if filtered & feature == 0 {
        CaptureUnfiltered
    } else {
        Available
    }
}

impl Drop for PrivacySession {
    fn drop(&mut self) {
        self.stop();
    }
}

fn worker(
    rx: mpsc::Receiver<Command>,
    events: &events::Sender<Change>,
    allowed: &AtomicU32,
    policy: watch::Receiver<u32>,
) {
    // A reconnect cannot sample the previous session's temporary mute as baseline.
    static OWNER: Mutex<()> = Mutex::new(());
    let Ok(_owner) = OWNER.try_lock() else {
        return;
    };
    let mut guard = PrivacyGuard::default();
    let on_escape = events.clone();
    guard.set_escape_callback(move || {
        let _ = on_escape.blocking_send(Change::Escape);
    });
    let permitted = || allowed.load(Ordering::Acquire) & *policy.borrow();
    let mut previous = 0;
    loop {
        let command = match rx.recv_timeout(Duration::from_millis(40)) {
            Ok(value) => Some(value),
            Err(mpsc::RecvTimeoutError::Timeout) => None,
            Err(mpsc::RecvTimeoutError::Disconnected) => break,
        };
        let mut current = guard.active();
        if previous & PrivacyCapabilities::SCREEN != 0 && current & PrivacyCapabilities::SCREEN == 0
        {
            break;
        }
        if current & !permitted() != 0 {
            if permitted() & PrivacyCapabilities::SCREEN == 0 {
                let _ = guard.set_privacy_screen(false);
            }
            if permitted() & PrivacyCapabilities::MUTE == 0 {
                let _ = guard.set_local_mute(false);
            }
            current = guard.active();
        }
        if let Some((id, feature, enabled)) = command {
            let bit = feature as u32;
            let result = if permitted() & bit == 0 {
                Err(Problem::Denied)
            } else {
                match feature {
                    PrivacyFeature::PrivacyScreen => guard.set_privacy_screen(enabled),
                    PrivacyFeature::BlockLocalInput => guard.set_block_input(enabled),
                    PrivacyFeature::LocalMute => guard.set_local_mute(enabled),
                }
                .map_err(|error| match error {
                    PrivacyError::Busy => Problem::Busy,
                    PrivacyError::Unavailable => Problem::Unavailable,
                    PrivacyError::Unsupported => Problem::Unsupported,
                })
            };
            current = guard.active();
            if current & !permitted() != 0 {
                break;
            }
            let result = result.and(if (current & bit != 0) == enabled {
                Ok(())
            } else {
                Err(Problem::Unavailable)
            });
            if events
                .blocking_send(Change::Applied(id, result, current))
                .is_err()
            {
                break;
            }
        } else if current != previous && events.blocking_send(Change::State(current)).is_err() {
            break;
        }
        if current == 0 {
            // Release exclusive device ownership after the final control is off.
            break;
        }
        previous = current;
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn screen_filtering_never_blocks_mute_and_escape_precedes_policy() {
        use PrivacyAvailabilityReason::*;
        let screen = PrivacyCapabilities::SCREEN;
        let mute = PrivacyCapabilities::MUTE;
        let both = screen | mute;
        for feature in [screen, mute] {
            assert_eq!(availability(feature, 0, false, both, 0), Unsupported);
            assert_eq!(availability(feature, both, true, 0, 0), EscapedLocally);
            assert_eq!(availability(feature, both, false, 0, both), DeniedByHost);
            assert_eq!(availability(feature, both, false, both, both), Available);
        }
        assert_eq!(
            availability(screen, both, false, both, mute),
            CaptureUnfiltered
        );
        assert_eq!(availability(mute, both, false, both, mute), Available);
    }

    #[test]
    fn refresh_reports_reasons_without_expanding_grants() {
        use PrivacyAvailabilityReason::*;
        let screen = PrivacyCapabilities::SCREEN;
        let mute = PrivacyCapabilities::MUTE;
        let (tx, rx) = watch::channel(mute);
        let mut session = PrivacySession::default();
        session.configure(Grant::Control, rx);
        let mut security = SessionSecurity::default();
        let platform = PrivacyCapabilities::probe().bits();
        let expected = |feature, reason: PrivacyAvailabilityReason| {
            Some(if platform & feature == 0 {
                Unsupported
            } else {
                reason
            } as i32)
        };
        session.refresh(false, None, Some(&mut security));
        assert_eq!(security.privacy_capabilities, Some(0));
        assert_eq!(
            security.privacy_screen_reason,
            expected(screen, DeniedByHost)
        );
        tx.send_replace(mute | screen);
        session.refresh(true, None, Some(&mut security));
        assert_eq!(security.privacy_capabilities, Some(platform & mute));
        assert_eq!(
            security.privacy_screen_reason,
            expected(screen, CaptureUnfiltered)
        );
        assert_eq!(security.local_mute_reason, expected(mute, Available));
        session.refresh(true, None, None);
        assert_eq!(session.allowed.load(Ordering::Acquire), 0);
    }
    #[test]
    fn rpc_requires_grant_local_policy_and_live_input() {
        let (tx, rx) = watch::channel(7);
        let mut s = PrivacySession::default();
        s.configure(Grant::View, rx.clone());
        let mut security = SessionSecurity::default();
        s.refresh(true, None, Some(&mut security));
        assert_eq!(security.privacy_capabilities, Some(0));
        for feature in [
            PrivacyFeature::PrivacyScreen,
            PrivacyFeature::BlockLocalInput,
            PrivacyFeature::LocalMute,
        ] {
            assert!(matches!(
                s.request(1, feature, true, true),
                Err(Problem::Denied)
            ));
        }
        s.configure(Grant::Control, rx);
        s.refresh(true, None, Some(&mut security));
        assert!(matches!(
            s.request(1, PrivacyFeature::BlockLocalInput, true, true),
            Err(Problem::Unsupported)
        ));
        assert!(matches!(
            s.request(2, PrivacyFeature::LocalMute, true, false),
            Err(Problem::Denied)
        ));
        tx.send_replace(0);
        assert!(matches!(
            s.request(3, PrivacyFeature::LocalMute, true, true),
            Err(Problem::Denied)
        ));
        assert!(s.commands.is_none());
    }
    #[test]
    fn escape_revokes_remote_reactivation_until_disconnect() {
        let (_tx, rx) = watch::channel(7);
        let mut session = PrivacySession::default();
        session.configure(Grant::Control, rx);
        session.observe(Change::State(1));
        session.observe(Change::Escape);
        let mut security = SessionSecurity::default();
        session.refresh(true, None, Some(&mut security));
        if PrivacyCapabilities::probe().bits() & PrivacyCapabilities::MUTE != 0 {
            assert_eq!(
                security.local_mute_reason,
                Some(PrivacyAvailabilityReason::EscapedLocally as i32)
            );
        }
        assert_eq!(
            (security.privacy_capabilities, security.privacy_active),
            (Some(0), Some(0))
        );
        assert!(matches!(
            session.request(1, PrivacyFeature::PrivacyScreen, true, true),
            Err(Problem::Denied)
        ));
    }
}
