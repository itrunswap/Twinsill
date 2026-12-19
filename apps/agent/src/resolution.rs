use std::{
    sync::{Arc, Mutex},
    time::{Duration, Instant},
};

use nexdesk_platform::{DisplayMode, Monitor};
use nexdesk_session::collaboration::{Problem, Reply};

const CONFIRM: Duration = Duration::from_secs(15);
const MAX_MODES: usize = 128;

fn mode_choices(
    mut choices: Vec<DisplayMode>,
    current: DisplayMode,
    preferred: Option<DisplayMode>,
) -> Vec<DisplayMode> {
    let order = |mode: &DisplayMode| (mode.width, mode.height, mode.refresh_millihz);
    choices.retain(|mode| mode.valid());
    choices.sort_unstable_by_key(order);
    choices.dedup();
    if choices.len() <= MAX_MODES {
        return choices;
    }

    // Only select modes enumerated by this monitor. Reserve the current and
    // remembered entries, then the highest rate at each size (also used by
    // the controller's size picker), then the common 60/120 Hz alternatives.
    let mut previous_size = None;
    let mut ranked: Vec<_> = choices
        .into_iter()
        .rev()
        .map(|mode| {
            let size = (mode.width, mode.height);
            let fastest = previous_size.replace(size) != Some(size);
            let priority = if mode == current || Some(mode) == preferred {
                0
            } else if fastest {
                1
            } else if matches!((mode.refresh_millihz + 500) / 1000, 60 | 120) {
                2
            } else {
                3
            };
            (priority, mode)
        })
        .collect();
    // Keep larger sizes first on ties, then restore the original wire order.
    ranked.sort_by_key(|(priority, _)| *priority);
    let mut selected: Vec<_> = ranked
        .into_iter()
        .take(MAX_MODES)
        .map(|(_, mode)| mode)
        .collect();
    selected.sort_unstable_by_key(order);
    selected
}

struct Change {
    display: Monitor,
    initial: DisplayMode,
    applied: DisplayMode,
    preview: Option<Preview>,
}

struct Preview {
    token: u64,
    deadline: Instant,
    previous: DisplayMode,
}

#[derive(Default)]
pub(crate) struct Resolution {
    pub(crate) virtual_screen: Option<crate::desktop_session::virtual_display::Lease>,
    change: Option<Change>,
    next: u64,
}

impl Resolution {
    pub fn modes(display: Monitor, preferred: Option<DisplayMode>) -> Result<Reply, Problem> {
        let current = display.current().map_err(|_| Problem::Unavailable)?;
        let choices = display.modes().map_err(|_| Problem::Unavailable)?;
        Ok(Reply::Modes {
            display: display.key().to_owned(),
            current,
            choices: mode_choices(choices, current, preferred),
        })
    }

    pub fn apply(&mut self, display: Monitor, mode: DisplayMode) -> Result<Reply, Problem> {
        if !mode.valid() {
            return Err(Problem::Invalid);
        }
        self.tick();
        if self
            .change
            .as_ref()
            .is_some_and(|change| change.display.key() != display.key())
        {
            self.restore();
        }
        if self
            .change
            .as_ref()
            .is_some_and(|change| change.preview.is_some())
        {
            return Err(Problem::Busy);
        }
        let before = display.current().map_err(|_| Problem::Unavailable)?;
        if self
            .change
            .as_ref()
            .is_some_and(|change| change.applied != before)
        {
            self.change = None;
        }
        let initial = self.change.as_ref().map_or(before, |change| change.initial);
        let actual = match display.apply(mode) {
            Ok(readback) => readback,
            Err(_) => {
                if before != mode && display.current().ok() == Some(mode) {
                    let _ = display.apply(before);
                }
                return Err(Problem::Unavailable);
            }
        };
        if actual != mode {
            let _ = display.apply(before);
            return Err(Problem::Changed);
        }
        self.next = self.next.wrapping_add(1).max(1);
        let reply = Reply::Preview {
            token: self.next,
            display: display.key().to_owned(),
            mode: actual,
            expires_ms: CONFIRM.as_millis() as u32,
        };
        self.change = Some(Change {
            display,
            initial,
            applied: actual,
            preview: Some(Preview {
                token: self.next,
                deadline: Instant::now() + CONFIRM,
                previous: before,
            }),
        });
        Ok(reply)
    }

    pub fn confirm(&mut self, token: u64) -> Result<Reply, Problem> {
        self.tick();
        let active = self
            .change
            .as_mut()
            .filter(|change| {
                change
                    .preview
                    .as_ref()
                    .is_some_and(|preview| preview.token == token)
            })
            .ok_or(Problem::Expired)?;
        if active.display.current().ok() != Some(active.applied) {
            return Err(Problem::Changed);
        }
        active.preview = None;
        Ok(Reply::Confirmed {
            display: active.display.key().to_owned(),
            mode: active.applied,
        })
    }

    pub fn pending(&self, token: u64) -> Option<DisplayMode> {
        let active = self.change.as_ref()?;
        let preview = active.preview.as_ref()?;
        (preview.token == token && Instant::now() < preview.deadline).then_some(active.applied)
    }

    pub fn rollback(&mut self, token: u64) -> Result<Reply, Problem> {
        let active = self.change.as_mut().ok_or(Problem::Expired)?;
        let preview = active
            .preview
            .as_ref()
            .filter(|preview| preview.token == token)
            .ok_or(Problem::Expired)?;
        if active.display.current().ok() != Some(active.applied) {
            self.change = None;
            return Err(Problem::Changed);
        }
        let current = active
            .display
            .apply(preview.previous)
            .map_err(|_| Problem::Unavailable)?;
        active.applied = current;
        active.preview = None;
        Ok(Reply::Restored { current })
    }

    pub fn tick(&mut self) -> bool {
        if let Some(token) = self
            .change
            .as_ref()
            .and_then(|change| change.preview.as_ref())
            .filter(|pending| pending.deadline <= Instant::now())
            .map(|pending| pending.token)
        {
            if self.rollback(token).is_ok() {
                return true;
            }
            self.restore();
            return true;
        }
        false
    }

    fn finish(&mut self) {
        if let Some(lease) = self.virtual_screen.take() {
            lease.finish();
        }
        self.restore();
    }

    pub fn restore(&mut self) {
        if let Some(active) = self.change.take()
            && active.applied != active.initial
            && active.display.current().ok() == Some(active.applied)
        {
            let _ = active.display.apply(active.initial);
        }
    }
}

impl Drop for Resolution {
    fn drop(&mut self) {
        self.finish();
    }
}

/// Access display drivers on the blocking pool and serialize mode changes.
#[derive(Default)]
pub(crate) struct ResolutionWorker(Arc<Mutex<Resolution>>);

impl ResolutionWorker {
    pub async fn run<T: Send + 'static>(
        &self,
        call: impl FnOnce(&mut Resolution) -> T + Send + 'static,
    ) -> Result<T, Problem> {
        let state = self.0.clone();
        tokio::task::spawn_blocking(move || {
            let mut resolution = state.lock().map_err(|_| Problem::Unavailable)?;
            Ok(call(&mut resolution))
        })
        .await
        .map_err(|_| Problem::Unavailable)?
    }

    pub fn expired(&self) -> bool {
        self.0.try_lock().is_ok_and(|state| {
            state
                .change
                .as_ref()
                .and_then(|change| change.preview.as_ref())
                .is_some_and(|preview| preview.deadline <= Instant::now())
        })
    }

    pub async fn restore(&self) {
        let _ = self.run(Resolution::finish).await;
    }
}

impl Drop for ResolutionWorker {
    fn drop(&mut self) {
        if self
            .0
            .try_lock()
            .is_ok_and(|state| state.change.is_none() && state.virtual_screen.is_none())
        {
            return;
        }
        let state = self.0.clone();
        let restore = move || {
            if let Ok(mut resolution) = state.lock() {
                resolution.finish();
            }
        };
        if let Ok(runtime) = tokio::runtime::Handle::try_current() {
            runtime.spawn_blocking(restore);
        } else {
            restore();
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn mode(width: u32, hz: u32) -> DisplayMode {
        DisplayMode {
            width,
            height: 1080,
            refresh_millihz: hz * 1000,
        }
    }

    #[test]
    fn mode_inventory_stays_bounded_and_keeps_real_presets() {
        for count in [127, 128, 129, 384] {
            let mut modes: Vec<_> = (1..=count).map(|index| mode(1920, index)).collect();
            let first = modes[0];
            let last = modes[modes.len() - 1];
            let saved = mode(1920, 17);
            let unavailable = mode(1280, 60);
            modes.extend([first, last, mode(1920, 501)]);
            modes.reverse();
            let choices = mode_choices(modes.clone(), first, Some(saved));
            assert_eq!(choices.len(), MAX_MODES.min(count as usize));
            assert_eq!(choices.first(), Some(&first));
            assert_eq!(choices.last(), Some(&last));
            assert!(choices.contains(&saved));
            assert!(
                choices
                    .windows(2)
                    .all(|w| w[0].refresh_millihz < w[1].refresh_millihz)
            );
            for hint in [None, Some(last), Some(unavailable)] {
                let choices = mode_choices(modes.clone(), first, hint);
                assert!(choices.contains(&last));
                assert!(!choices.contains(&unavailable));
            }
            let reply = Reply::Modes {
                display: "x".repeat(64),
                current: first,
                choices,
            };
            assert!(
                nexdesk_session::collaboration::encode(u64::MAX, &Ok::<_, Problem>(reply), vec![])
                    .is_some()
            );
        }
    }

    #[test]
    fn low_rate_hints_survive_the_web_mode_list_boundary() {
        let saved = mode(1920, 24);
        let current = mode(1920, 60);
        for last in [151, 152, 240] {
            let modes: Vec<_> = (24..=last).map(|hz| mode(1920, hz)).collect();
            let choices = mode_choices(modes.clone(), current, Some(saved));
            assert_eq!(choices.len(), MAX_MODES);
            assert!(choices.contains(&saved));
            assert!(choices.contains(&current));
            assert!(choices.contains(&mode(1920, last)));
            let invalid = mode(1920, 23);
            assert!(!mode_choices(modes, current, Some(invalid)).contains(&invalid));
        }
    }

    #[test]
    fn mode_inventory_preserves_the_fastest_rate_at_each_size() {
        let modes: Vec<_> = [1280, 1920, 2560, 3840]
            .into_iter()
            .flat_map(|width| (30..=240).map(move |hz| mode(width, hz)))
            .collect();
        let choices = mode_choices(modes, mode(1920, 59), Some(mode(1280, 45)));
        for width in [1280, 1920, 2560, 3840] {
            for hz in [60, 120, 240] {
                assert!(choices.contains(&mode(width, hz)));
            }
        }
        assert!(choices.contains(&mode(1920, 59)));
        assert!(choices.contains(&mode(1280, 45)));
    }

    #[test]
    fn drops_outside_the_runtime_when_the_state_lock_is_poisoned() {
        let worker = ResolutionWorker::default();
        let state = worker.0.clone();
        assert!(
            std::thread::spawn(move || {
                let _guard = state.lock().unwrap();
                panic!("simulate a failed mode change");
            })
            .join()
            .is_err()
        );
        drop(worker);
    }
}
