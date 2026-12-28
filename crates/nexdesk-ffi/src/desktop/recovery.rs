//! Media liveness, reconnect budget and per-peer fallback hints.

use super::*;

pub(super) struct VideoLiveness {
    picture: Instant,
    pub(super) evidence: Instant,
    pub(super) last_probe: Option<Instant>,
    sender: Option<(Instant, u32)>,
}

impl VideoLiveness {
    pub(super) fn new(now: Instant) -> Self {
        Self {
            picture: now,
            evidence: now,
            last_probe: None,
            sender: None,
        }
    }

    pub(super) fn probe_due(&self, now: Instant) -> bool {
        now.duration_since(self.picture) >= Duration::from_millis(750)
            && self
                .last_probe
                .is_none_or(|sent| now.duration_since(sent) >= Duration::from_millis(1500))
    }

    pub(super) fn observe_sender(&mut self, sampled: Instant, frames: u32) -> bool {
        if sampled < self.picture {
            return false;
        }
        let previous = self.sender.replace((sampled, frames));
        let idle = previous.is_some_and(|(then, count)| {
            count == frames && sampled.duration_since(then) <= INPUT_SILENCE
        });
        if idle {
            self.evidence = sampled;
        }
        idle
    }
}

// Keep capability hints only for recently established, authenticated peers.
// A hint never grants access or skips the new handshake.
static WEBRTC_PEERS: Mutex<Vec<(HostIdentity, Instant)>> = Mutex::new(Vec::new());

pub(super) fn remember_webrtc(identity: HostIdentity) {
    if let Ok(mut peers) = WEBRTC_PEERS.lock() {
        peers.retain(|(peer, _)| *peer != identity);
        if peers.len() >= 32 {
            peers.remove(0);
        }
        peers.push((identity, Instant::now()));
    }
}

pub(super) fn recently_used_webrtc(identity: HostIdentity) -> bool {
    WEBRTC_PEERS.lock().is_ok_and(|peers| {
        peers
            .iter()
            .any(|(peer, at)| *peer == identity && at.elapsed() < Duration::from_mins(10))
    })
}

pub(super) fn retryable_resume_error(error: &SessionError, finish_sent: bool) -> bool {
    // A lost Finish reply can hide a successful token consumption. Never
    // resubmit the token, even if the underlying error looks transient.
    !finish_sent
        && matches!(
            error,
            SessionError::Native(
                NativeFallbackReason::LocalGatherFailed | NativeFallbackReason::LocalGatherTimeout,
            ) | SessionError::Busy
                | SessionError::Unreachable
                | SessionError::DeviceOffline
                | SessionError::DirectoryUnavailable
                | SessionError::RelayUnavailable
                | SessionError::Media(nexdesk_media::MediaError::IceTimeout)
        )
}

#[derive(Default)]
pub(super) struct ReconnectBudget {
    attempts: usize,
    frames: Option<(Instant, Instant)>,
}

impl ReconnectBudget {
    pub(super) fn next_delay(&mut self) -> Option<Duration> {
        self.frames = None;
        let delay = *[650, 1500, 3200, 4600].get(self.attempts)?;
        self.attempts += 1;
        Some(Duration::from_millis(delay))
    }

    pub(super) fn frame(&mut self, now: Instant) {
        if self.attempts == 0 {
            return;
        }
        let (first, previous) = self.frames.get_or_insert((now, now));
        if now.duration_since(*previous) >= INPUT_SILENCE {
            *first = now;
        }
        *previous = now;
        if now.duration_since(*first) >= Duration::from_secs(5) {
            *self = Self::default();
        }
    }
}

pub(super) fn webrtc_decode_stalled(stats: &MediaStats) -> bool {
    stats.received_video_frames > 0
        && stats.video_frames == 0
        && stats.video_codec.as_deref().is_some_and(|mime| {
            mime.eq_ignore_ascii_case("video/H264") || mime.eq_ignore_ascii_case("video/H265")
        })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn software_retry_requires_received_pictures_with_no_decoded_output() {
        let mut stats = MediaStats {
            video_codec: Some("video/H264".into()),
            ..MediaStats::default()
        };
        assert!(!webrtc_decode_stalled(&stats));
        stats.received_video_frames = 3;
        assert!(webrtc_decode_stalled(&stats));
        stats.video_frames = 1;
        assert!(!webrtc_decode_stalled(&stats));
        stats.video_frames = 0;
        stats.video_codec = Some("video/VP8".into());
        assert!(!webrtc_decode_stalled(&stats));
    }

    #[test]
    fn a_static_sender_can_prove_liveness_but_a_missing_picture_cannot() {
        let start = Instant::now();
        let at = |second| start + Duration::from_secs(second);
        let mut watch = VideoLiveness::new(start);
        assert!(!watch.probe_due(start));
        for second in (2..=22).step_by(2) {
            assert_eq!(watch.observe_sender(at(second), 35), second != 2);
        }
        assert_eq!(watch.evidence, at(22));
        assert!(!watch.observe_sender(at(24), 42));
        assert!(!watch.observe_sender(at(28), 42));
        for second in 30..=40 {
            assert!(!watch.observe_sender(at(second), 50 + second as u32));
        }
        assert!(at(40).duration_since(watch.evidence) >= RECOVERY_GRACE);
        let mut renewed = VideoLiveness::new(at(45));
        assert!(!renewed.observe_sender(at(44), 51));
        assert!(renewed.sender.is_none());
    }

    #[test]
    fn resume_retries_local_gather_only_before_finish() {
        for error in [
            SessionError::Native(NativeFallbackReason::LocalGatherFailed),
            SessionError::Native(NativeFallbackReason::LocalGatherTimeout),
            SessionError::Busy,
            SessionError::Unreachable,
            SessionError::DeviceOffline,
            SessionError::DirectoryUnavailable,
            SessionError::RelayUnavailable,
            SessionError::Media(nexdesk_media::MediaError::IceTimeout),
        ] {
            assert!(retryable_resume_error(&error, false));
            assert!(!retryable_resume_error(&error, true));
        }
        for error in [
            SessionError::Rejected,
            SessionError::Declined,
            SessionError::Unconfirmed,
            SessionError::Media(nexdesk_media::MediaError::CodecUnavailable),
            SessionError::ResumeExpired,
            SessionError::Native(NativeFallbackReason::RemoteGatherFailed),
            SessionError::Native(NativeFallbackReason::IceTimeout),
        ] {
            assert!(!retryable_resume_error(&error, false));
            assert!(!retryable_resume_error(&error, true));
        }
    }

    #[test]
    fn stable_video_renews_the_retry_budget_for_independent_outages() {
        let mut budget = ReconnectBudget::default();
        let start = Instant::now();
        for cycle in 0..6 {
            assert_eq!(budget.next_delay(), Some(Duration::from_millis(650)));
            for second in 0..=5 {
                budget.frame(start + Duration::from_secs(cycle * 20 + second));
            }
        }
    }

    #[test]
    fn isolated_frames_with_long_gaps_cannot_enable_unlimited_retries() {
        let mut budget = ReconnectBudget::default();
        let start = Instant::now();
        for (n, ms) in [650, 1500, 3200, 4600].into_iter().enumerate() {
            assert_eq!(budget.next_delay(), Some(Duration::from_millis(ms)));
            let now = start + Duration::from_secs(30 * n as u64);
            for second in [0, 1, 8, 9] {
                budget.frame(now + Duration::from_secs(second));
            }
        }
        assert_eq!(budget.next_delay(), None);
    }
}
