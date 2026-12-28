use std::{
    sync::Arc,
    time::{Duration, Instant},
};

use nexdesk_media::{CaptureRateLimit, HostPeer, Quality};
use nexdesk_session::{collaboration::Problem, control::DisplayRateCapReason};

use tokio::sync::{Mutex, watch};

use super::SessionAlive;
use crate::{desktop_session::RefreshSource, resolution::ResolutionWorker};

const RATE_CHECK: Duration = Duration::from_secs(2);
const REQUEST_TIME: Duration = Duration::from_secs(8);

/// One probe and at most one explicit request per session. Keep the user's
/// request here, independently of the effective rate installed on the peer.
#[derive(Default)]
pub(super) struct DisplayQuality {
    pub(super) requested: Option<Quality>,
    pending: Option<(u64, Quality, Instant)>,
    running: Option<watch::Sender<bool>>,
    monitor: Arc<Mutex<()>>,
    next_check: Option<Instant>,
}

pub(super) struct Probe {
    pub(super) id: Option<u64>,
    quality: Quality,
    deadline: Instant,
    cancelled: watch::Receiver<bool>,
    monitor: Arc<Mutex<()>>,
}

fn follows_display(quality: Quality) -> bool {
    quality.fps == 0 || quality.fps > 60
}

fn cap_reason(limit: CaptureRateLimit) -> DisplayRateCapReason {
    match limit {
        CaptureRateLimit::MonitorRefresh => DisplayRateCapReason::MonitorRefresh,
        CaptureRateLimit::LowPowerMode => DisplayRateCapReason::LowPowerMode,
        CaptureRateLimit::BandwidthLimit => DisplayRateCapReason::BandwidthLimit,
        CaptureRateLimit::PlatformLimit => DisplayRateCapReason::PlatformLimit,
        CaptureRateLimit::UnknownRefresh => DisplayRateCapReason::UnknownRefresh,
    }
}

impl DisplayQuality {
    pub(super) fn request(
        &mut self,
        id: u64,
        quality: Quality,
        now: Instant,
    ) -> Result<(), Problem> {
        if !quality.valid() {
            return Err(Problem::Invalid);
        }
        if self.pending.is_some() {
            return Err(Problem::Busy);
        }
        // A background refresh must not reject or supersede a user change.
        self.invalidate();
        self.pending = Some((id, quality, now + REQUEST_TIME));
        Ok(())
    }

    pub(super) fn invalidate(&mut self) {
        if let Some(cancelled) = &self.running {
            cancelled.send_replace(true);
        }
        self.next_check = None;
    }

    /// Deadlines also apply while a display change or the job limit prevents
    /// scheduling. A cancelled job will be drained without a second reply.
    pub(super) fn expire(&mut self, now: Instant) -> Option<u64> {
        let (id, _, deadline) = self.pending?;
        if now < deadline {
            return None;
        }
        self.pending = None;
        self.invalidate();
        Some(id)
    }

    pub(super) fn start(&mut self, now: Instant) -> Option<Probe> {
        if self.running.is_some() {
            return None;
        }
        let (id, quality, deadline) = if let Some((id, quality, deadline)) = self.pending {
            (Some(id), quality, deadline)
        } else {
            let quality = self.requested?;
            if !follows_display(quality) || self.next_check.is_some_and(|when| now < when) {
                return None;
            }
            (None, quality, now + REQUEST_TIME)
        };
        let (cancel, cancelled) = watch::channel(false);
        self.running = Some(cancel);
        Some(Probe {
            id,
            quality,
            deadline,
            cancelled,
            monitor: self.monitor.clone(),
        })
    }

    /// A switch invalidated this probe while the OS was reading the old
    /// display. Keep a pending request for the new display, including its
    /// original deadline, and suppress the stale acknowledgement.
    pub(super) fn finish(&mut self, success: bool, now: Instant) -> bool {
        let Some(cancelled) = self.running.take() else {
            return false;
        };
        if *cancelled.borrow() {
            return false;
        }
        if let Some((_, quality, _)) = self.pending.take()
            && success
        {
            self.requested = Some(quality);
        }
        self.next_check = Some(now + RATE_CHECK);
        true
    }
}

impl Probe {
    async fn refresh_rate(
        &mut self,
        read: impl FnOnce() -> Option<u16> + Send + 'static,
    ) -> Result<Option<u16>, Problem> {
        if !follows_display(self.quality) {
            return Ok(None);
        }
        // Dropping a blocking task's handle does not stop an OS driver call.
        // Hold the per-session permit in the closure until the call really exits.
        let permit = self
            .monitor
            .clone()
            .try_lock_owned()
            .map_err(|_| Problem::Busy)?;
        tokio::select! {
            biased;
            _ = self.cancelled.changed() => Err(Problem::Changed),
            _ = tokio::time::sleep_until(self.deadline.into()) => Err(Problem::Expired),
            result = tokio::task::spawn_blocking(move || {
                let _permit = permit;
                read()
            }) => result.map_err(|_| Problem::Unavailable),
        }
    }

    pub(super) async fn run(
        mut self,
        target: RefreshSource,
        worker: Arc<ResolutionWorker>,
        peer: Arc<HostPeer>,
        alive: SessionAlive,
    ) -> Result<(Quality, Option<DisplayRateCapReason>), Problem> {
        if Instant::now() >= self.deadline {
            return Err(Problem::Expired);
        }
        // Read the monitor outside the resolution lock. A slow driver probe
        // must not delay a switch. Serialize only the final commit with it.
        let rate = self.refresh_rate(move || target.refresh_rate()).await?;
        worker
            .run(move |_| {
                alive.check()?;
                if *self.cancelled.borrow() {
                    return Err(Problem::Changed);
                }
                if Instant::now() >= self.deadline {
                    return Err(Problem::Expired);
                }
                let (quality, limit) = peer
                    .set_quality_with_limit(self.quality, rate)
                    .map_err(|_| Problem::Unavailable)?;
                Ok((quality, limit.map(cap_reason)))
            })
            .await?
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use nexdesk_media::Preset;

    #[test]
    fn capture_limits_have_distinct_wire_reasons() {
        use CaptureRateLimit::*;
        for (limit, tag) in [
            (MonitorRefresh, 1),
            (LowPowerMode, 2),
            (BandwidthLimit, 3),
            (PlatformLimit, 4),
            (UnknownRefresh, 5),
        ] {
            assert_eq!(cap_reason(limit) as i32, tag);
        }
    }

    #[test]
    fn waiting_for_display_does_not_extend_the_request_deadline() {
        let mut state = DisplayQuality::default();
        let now = Instant::now();
        let request = Quality::new(Preset::Clear, 30);
        state.request(1, request, now).unwrap();
        assert_eq!(state.expire(now + RATE_CHECK), None);
        assert_eq!(state.expire(now + REQUEST_TIME), Some(1));
        assert_eq!(state.expire(now + REQUEST_TIME), None);
        state.request(2, request, now + REQUEST_TIME).unwrap();
        let late = state.start(now + REQUEST_TIME).unwrap();
        assert_eq!(state.expire(now + Duration::from_secs(60)), Some(2));
        assert!(*late.cancelled.borrow());
        assert!(!state.finish(true, now));
        assert!(state.requested.is_none());
        state.request(3, request, now).unwrap();
    }

    #[tokio::test]
    async fn blocked_refresh_releases_the_waiter_but_keeps_the_driver_slot() {
        let mut state = DisplayQuality::default();
        let now = Instant::now();
        let high = Quality::new(Preset::Auto, 120);
        state.requested = Some(high);
        let mut background = state.start(now).unwrap();
        let (entered, started) = tokio::sync::oneshot::channel();
        let (resume, held) = std::sync::mpsc::channel();
        let task = tokio::spawn(async move {
            background
                .refresh_rate(move || {
                    let _ = entered.send(());
                    let _ = held.recv_timeout(Duration::from_secs(3));
                    Some(60)
                })
                .await
        });
        started.await.unwrap();
        let low = Quality::new(Preset::Clear, 30);
        state.request(2, low, now).unwrap();
        assert_eq!(
            tokio::time::timeout(Duration::from_secs(1), task)
                .await
                .unwrap()
                .unwrap(),
            Err(Problem::Changed)
        );
        assert!(!state.finish(false, now));
        let mut fixed = state.start(now).unwrap();
        assert_eq!(fixed.refresh_rate(|| panic!("fixed rate")).await, Ok(None));
        assert!(state.finish(true, now));
        state.request(3, high, now).unwrap();
        let mut blocked = state.start(now).unwrap();
        assert_eq!(
            blocked.refresh_rate(|| panic!("second driver call")).await,
            Err(Problem::Busy)
        );
        assert!(state.finish(false, now));
        resume.send(()).unwrap();
        drop(state.monitor.lock().await);
        assert_eq!(state.requested, Some(low));
        state.request(4, high, now).unwrap();
        let mut retry = state.start(now).unwrap();
        assert_eq!(retry.refresh_rate(|| Some(120)).await, Ok(Some(120)));
    }

    #[test]
    fn quality_rechecks_only_the_original_display_dependent_request() {
        for fps in [0, 30, 60, 120] {
            let mut state = DisplayQuality::default();
            let now = Instant::now();
            let quality = Quality {
                fixed_fps: fps != 0,
                max_mbps: Some(8),
                ..Quality::new(Preset::Clear, fps)
            };
            state.request(1, quality, now).unwrap();
            assert_eq!(state.start(now).unwrap().id, Some(1));
            assert!(state.finish(true, now));
            assert!(
                state
                    .start(now + RATE_CHECK - Duration::from_millis(1))
                    .is_none()
            );
            let next = state.start(now + RATE_CHECK);
            if fps == 0 || fps > 60 {
                let next = next.unwrap();
                assert_eq!(next.quality, quality);
                assert_eq!(next.id, None);
                assert!(state.finish(true, now + RATE_CHECK));
                state.invalidate();
                assert_eq!(state.start(now + RATE_CHECK).unwrap().quality, quality);
            } else {
                assert!(next.is_none());
            }
        }
    }

    #[test]
    fn a_switch_retries_on_the_new_display_without_renewing_the_deadline() {
        let now = Instant::now();
        let mut state = DisplayQuality::default();
        let requested = Quality::new(Preset::Auto, 120);
        state.request(7, requested, now).unwrap();
        let old = state.start(now).unwrap();
        state.invalidate();
        assert!(*old.cancelled.borrow());
        assert!(!state.finish(true, now));
        assert!(state.requested.is_none());
        let next = state.start(now + RATE_CHECK).unwrap();
        assert_eq!(next.id, Some(7));
        assert_eq!(next.quality, requested);
        assert_eq!(next.deadline, old.deadline);
        assert!(state.finish(true, now + RATE_CHECK));
    }

    #[test]
    fn a_user_change_supersedes_a_probe_and_failed_changes_keep_the_previous_request() {
        let now = Instant::now();
        let mut state = DisplayQuality::default();
        let previous = Quality::new(Preset::Auto, 0);
        let new = Quality::new(Preset::Clear, 30);
        state.request(1, previous, now).unwrap();
        state.start(now).unwrap();
        assert!(state.finish(true, now));
        let now = now + RATE_CHECK;
        let refresh = state.start(now).unwrap();
        state.request(2, new, now).unwrap();
        assert!(*refresh.cancelled.borrow());
        assert_eq!(state.request(3, new, now), Err(Problem::Busy));
        assert!(state.start(now).is_none());
        assert!(!state.finish(false, now));
        let probe = state.start(now).unwrap();
        assert_eq!(probe.id, Some(2));
        assert_eq!(probe.quality, new);
        assert!(state.finish(false, now));
        assert_eq!(state.start(now + RATE_CHECK).unwrap().quality, previous);
    }
}
