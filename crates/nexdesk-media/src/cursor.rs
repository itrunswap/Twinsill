use nexdesk_core::CursorKind;
use nexdesk_platform::SystemCursor;
use std::{
    sync::{Arc, Weak},
    time::Duration,
};
use tokio::sync::{oneshot, watch};

use crate::{CaptureKind, CaptureTarget, channel};

// All authenticated, opted-in sessions observe the same system cursor. The
// registry owns no receiver, so the OS sampler exits after the last lease drops.
type SharedCursor = watch::Receiver<CursorKind>;
static SAMPLER: tokio::sync::Mutex<Weak<SharedCursor>> = tokio::sync::Mutex::const_new(Weak::new());

fn publish_sample(updates: &watch::Sender<CursorKind>, sample: Option<CursorKind>) {
    if let Some(kind) = sample {
        updates.send_if_modified(|previous| {
            if *previous == kind {
                return false;
            }
            *previous = kind;
            true
        });
    }
}

#[derive(Default)]
pub(super) struct CaptureCursor {
    pub updates: Option<Arc<SharedCursor>>,
    pub fallback: Option<CursorKind>,
}

pub(super) async fn for_capture(
    target: Option<CaptureTarget>,
    offer: &str,
    observe: &(dyn Fn(&'static str) + Sync),
) -> CaptureCursor {
    // Only an opted-in real screen polls the sampler future. Report once per
    // session, never from the 32 ms sampling loop or another session's task.
    select(target, offer, cfg!(target_os = "macos"), async {
        observe("cursor_init");
        match watch().await {
            Ok(cursor) => {
                observe("cursor_separate");
                Some(cursor)
            }
            Err(code) => {
                observe(code);
                if cfg!(target_os = "macos") {
                    observe("cursor_embedded");
                }
                None
            }
        }
    })
    .await
}

async fn select(
    target: Option<CaptureTarget>,
    offer: &str,
    embeds_on_failure: bool,
    sampler: impl Future<Output = Option<Arc<SharedCursor>>>,
) -> CaptureCursor {
    if !matches!(
        target,
        Some(CaptureTarget::Source {
            kind: CaptureKind::Screen,
            ..
        })
    ) || !channel::advertised(offer, channel::CURSOR_ATTRIBUTE)
    {
        return CaptureCursor::default();
    }
    let updates = sampler.await;
    // ScreenCaptureKit draws the cursor in the video when sampling fails.
    // Only an opted-in viewer needs to suppress its local overlay in this case.
    let fallback = (embeds_on_failure && updates.is_none()).then_some(CursorKind::Hidden);
    CaptureCursor { updates, fallback }
}

async fn watch() -> Result<Arc<SharedCursor>, &'static str> {
    let mut shared = SAMPLER.lock().await;
    if let Some(active) = shared.upgrade() {
        return Ok(active);
    }
    let (ready, opened) = oneshot::channel();
    let (updates, cursor) = watch::channel(CursorKind::Arrow);
    std::thread::Builder::new()
        .name("nexdesk-system-cursor".into())
        .spawn(move || {
            #[cfg(target_os = "macos")]
            let opened = SystemCursor::try_open();
            #[cfg(not(target_os = "macos"))]
            let opened = SystemCursor::open().ok_or("cursor_unavailable");
            let mut system = match opened {
                Ok(cursor) => cursor,
                Err(code) => {
                    let _ = ready.send(Err(code));
                    return;
                }
            };
            publish_sample(&updates, system.sample());
            if ready.send(Ok(())).is_err() {
                return;
            }
            loop {
                std::thread::sleep(Duration::from_millis(32));
                if updates.is_closed() {
                    break;
                }
                publish_sample(&updates, system.sample());
            }
        })
        .map_err(|_| "cursor_worker_failed")?;
    tokio::time::timeout(Duration::from_millis(750), opened)
        .await
        .map_err(|_| "cursor_worker_timeout")?
        .map_err(|_| "cursor_worker_failed")??;
    let cursor = Arc::new(cursor);
    *shared = Arc::downgrade(&cursor);
    Ok(cursor)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn embedded_cursor_hides_only_the_opted_in_overlay_when_sampling_fails() {
        let screen = Some(CaptureTarget::Source {
            kind: CaptureKind::Screen,
            id: 1,
        });
        let offer = channel::CURSOR_ATTRIBUTE;
        let missing = std::future::ready(None);
        let fallback = select(screen, offer, true, missing.clone()).await;
        assert!(fallback.updates.is_none());
        assert_eq!(fallback.fallback, Some(CursorKind::Hidden));

        let other = select(screen, offer, false, missing).await;
        assert!(other.updates.is_none() && other.fallback.is_none());
        let (samples, receiver) = watch::channel(CursorKind::TemporarilyHidden);
        let live = select(
            screen,
            offer,
            true,
            std::future::ready(Some(Arc::new(receiver))),
        )
        .await;
        assert!(live.fallback.is_none());
        let current = || live.updates.as_ref().map(|c| *c.borrow());
        assert_eq!(current(), Some(CursorKind::TemporarilyHidden));
        publish_sample(&samples, None);
        assert_eq!(current(), Some(CursorKind::TemporarilyHidden));
        publish_sample(&samples, Some(CursorKind::Hand));
        assert_eq!(current(), Some(CursorKind::Hand));

        for (target, sdp) in [
            (screen, ""),
            (None, offer),
            (Some(CaptureTarget::Pattern), offer),
            (
                Some(CaptureTarget::Source {
                    kind: CaptureKind::Window,
                    id: 2,
                }),
                offer,
            ),
        ] {
            let mut sampled = false;
            let legacy = select(target, sdp, true, async {
                sampled = true;
                None
            })
            .await;
            assert!(!sampled);
            assert!(legacy.updates.is_none() && legacy.fallback.is_none());
        }
    }

    #[test]
    fn missing_samples_preserve_the_last_shape_without_sending_an_update() {
        let (updates, mut cursor) = watch::channel(CursorKind::Arrow);
        for (sample, expected, changed) in [
            (None, CursorKind::Arrow, false),
            (Some(CursorKind::Hand), CursorKind::Hand, true),
            (None, CursorKind::Hand, false),
            (Some(CursorKind::Hand), CursorKind::Hand, false),
            (Some(CursorKind::Hidden), CursorKind::Hidden, true),
            (None, CursorKind::Hidden, false),
            (Some(CursorKind::Arrow), CursorKind::Arrow, true),
        ] {
            publish_sample(&updates, sample);
            assert_eq!(cursor.has_changed().unwrap(), changed);
            assert_eq!(*cursor.borrow_and_update(), expected);
        }
    }
}
