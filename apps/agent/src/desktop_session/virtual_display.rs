//! Display topology changes run under the same worker lock as mode previews.
use super::{Choice, RemoteDesktop, display_choices};
use crate::resolution::Resolution;
use nexdesk_media::HostPeer;
use nexdesk_platform::{
    VirtualDisplayHandle, VirtualDisplaySpec, VirtualDisplayStatus, probe_virtual_display,
};
use nexdesk_session::{collaboration::Problem, control::VirtualDisplayState};
use std::{
    sync::Arc,
    time::{Duration, Instant},
};
use tokio::{sync::watch, task::JoinSet};

#[derive(Default)]
pub(super) struct Session {
    policy: Option<watch::Receiver<bool>>,
    probe: JoinSet<VirtualDisplayStatus>,
    status: Option<VirtualDisplayStatus>,
    retry_after: Option<Instant>,
}

impl Session {
    pub(super) fn configure(&mut self, policy: watch::Receiver<bool>) {
        self.policy = Some(policy);
    }

    fn allowed(&self) -> bool {
        self.policy.as_ref().is_some_and(|p| *p.borrow())
    }
}

impl RemoteDesktop {
    /// Returns true if a running display must be revoked.
    pub(crate) fn refresh_virtual(&mut self, connected: bool) -> bool {
        let session = &mut self.virtual_screen;
        if let Some(result) = session.probe.try_join_next() {
            session.status = Some(result.unwrap_or(VirtualDisplayStatus::Unsupported));
        }
        let Some(security) = self.state.security.as_mut() else {
            return false;
        };
        let allowed = connected && self.can_switch_displays && session.allowed();
        if allowed && session.status.is_none() && session.probe.is_empty() {
            session.probe.spawn_blocking(probe_virtual_display);
        }
        let (supported, reason) = if !allowed {
            (false, VirtualDisplayState::Denied)
        } else {
            match session.status {
                None => (false, VirtualDisplayState::Checking),
                Some(VirtualDisplayStatus::Unsupported) => {
                    (false, VirtualDisplayState::Unsupported)
                }
                Some(VirtualDisplayStatus::MissingDriver) => {
                    (false, VirtualDisplayState::MissingDriver)
                }
                Some(VirtualDisplayStatus::Available { driver }) => (
                    true,
                    match driver {
                        "CGVirtualDisplay" => VirtualDisplayState::MacOs,
                        "Parsec VDD" => VirtualDisplayState::Parsec,
                        _ => VirtualDisplayState::Vdd,
                    },
                ),
            }
        };
        security.virtual_display_supported = Some(supported && !self.state.selected.is_empty());
        security.virtual_display_status = Some(reason as i32);
        // If a locally unplugged virtual output wasn't selected, enumeration
        // can still succeed. Retire its lease and stop reporting it as active.
        security
            .virtual_display_active
            .as_ref()
            .is_some_and(|active| !allowed || !self.state.displays.iter().any(|d| &d.id == active))
            && session.retry_after.is_none_or(|t| Instant::now() >= t)
    }

    pub(crate) fn can_recover_virtual(&self) -> bool {
        self.state
            .security
            .as_ref()
            .is_some_and(|s| s.virtual_display_active.is_some())
            && self
                .virtual_screen
                .retry_after
                .is_none_or(|t| Instant::now() >= t)
    }

    pub(crate) fn virtual_work(&self, spec: Option<VirtualDisplaySpec>) -> Result<Work, Problem> {
        let s = self.state.security.as_ref().ok_or(Problem::Denied)?;
        if !self.can_switch_displays || !self.virtual_screen.allowed() {
            return Err(Problem::Denied);
        }
        if let Some(spec) = spec {
            if !spec.valid() {
                return Err(Problem::Invalid);
            }
            if s.virtual_display_active.is_some() {
                return Err(Problem::Busy);
            }
            if s.virtual_display_supported != Some(true) {
                return Err(Problem::Unsupported);
            }
            Ok(Work::Create {
                spec,
                previous: self.state.selected.clone(),
                policy: self.virtual_screen.policy.clone().ok_or(Problem::Denied)?,
            })
        } else if s.virtual_display_active.is_some() {
            Ok(Work::Remove { force: false })
        } else {
            Err(Problem::Unavailable)
        }
    }

    pub(crate) fn finish_virtual(&mut self, change: Option<Change>) {
        self.enumeration = JoinSet::new();
        self.next_refresh = Instant::now();
        let active = change.as_ref().map_or_else(
            || {
                self.state
                    .security
                    .as_ref()
                    .is_some_and(|s| s.virtual_display_active.is_some())
            },
            |c| c.active.is_some(),
        );
        if !active {
            // Re-probe after a failed create or removal. Free outputs may have changed.
            self.virtual_screen.status = None;
        }
        let Some(change) = change else {
            self.end_mode_change(None, false);
            return;
        };
        self.virtual_screen.retry_after = change
            .failed
            .then(|| Instant::now() + Duration::from_secs(2));
        if let Some(s) = self.state.security.as_mut() {
            s.virtual_display_active = change.active;
        }
        self.end_mode_change(change.choice.map(|c| (c, "")), true);
        if !change.choices.is_empty() {
            let _ = self.refresh_displays(change.choices);
        }
    }
}

pub(crate) enum Work {
    Create {
        spec: VirtualDisplaySpec,
        previous: String,
        policy: watch::Receiver<bool>,
    },
    Remove {
        force: bool,
    },
}

pub(crate) struct Change {
    choice: Option<Choice>,
    choices: Vec<Choice>,
    active: Option<String>,
    pub(crate) failed: bool,
}

// A cancelled future may never return its result. Keep ownership in the worker
// so teardown is ordered after any in-flight native create/switch operation.
pub(crate) struct Lease<H = VirtualDisplayHandle> {
    handle: H,
    active: String,
    restore: Option<Box<dyn FnMut() -> Option<Choice> + Send>>,
}

impl<H> Lease<H> {
    fn activate(
        handle: H,
        active: String,
        switch: impl FnOnce() -> Result<(), Problem>,
        restore: impl FnMut() -> Option<Choice> + Send + 'static,
    ) -> Result<Self, Problem> {
        // A failed switch leaves the original capture running. Only arm the
        // rollback after success, before checking for a concurrent revocation.
        switch()?;
        Ok(Self {
            handle,
            active,
            restore: Some(Box::new(restore)),
        })
    }

    /// The session has stopped capturing. Only manual removal and a cancelled
    /// creation need to hand the live viewer back to a physical source.
    pub(crate) fn finish(mut self) {
        self.restore = None;
    }

    fn remove(
        &mut self,
        force: bool,
        close: impl FnOnce(&mut H) -> bool,
    ) -> Result<(Option<Choice>, bool), Problem> {
        let selected = self.restore.as_mut().and_then(|restore| restore());
        // Do not tear down an active capture on a failed manual switch.
        // Revocation must always attempt to detach, even if no screen remains.
        if selected.is_none() && !force {
            return Err(Problem::Unavailable);
        }
        let closed = close(&mut self.handle);
        if closed {
            self.restore = None;
        }
        Ok((selected, closed))
    }
}

impl<H> Drop for Lease<H> {
    fn drop(&mut self) {
        if let Some(restore) = &mut self.restore {
            restore();
        }
    }
}

fn original(choices: Vec<Choice>, previous: &str, active: &str) -> Option<Choice> {
    choices
        .into_iter()
        .filter(|c| c.display.id != active)
        .min_by_key(|c| c.display.id != previous)
}

impl Work {
    pub(crate) fn run(
        self,
        resolution: &mut Resolution,
        peer: &Arc<HostPeer>,
        check: impl Fn() -> Result<(), Problem>,
    ) -> Result<Change, Problem> {
        check()?;
        match self {
            Self::Create {
                spec,
                previous,
                policy,
            } => {
                if resolution.virtual_screen.is_some() {
                    return Err(Problem::Busy);
                }
                let authorized = || {
                    check()?;
                    if *policy.borrow() {
                        Ok(())
                    } else {
                        Err(Problem::Denied)
                    }
                };
                authorized()?;
                resolution.restore();
                let handle =
                    VirtualDisplayHandle::create(spec).map_err(|_| Problem::Unavailable)?;
                let deadline = Instant::now() + Duration::from_secs(3);
                let (choice, choices) = loop {
                    authorized()?;
                    if let Ok(choices) = display_choices()
                        && let Some(choice) = choices.iter().find(|c| {
                            handle.matches_source(c.source_id, c.platform_id, &c.display.id)
                                && c.display.id != previous
                        })
                    {
                        break (choice.clone(), choices);
                    }
                    if Instant::now() >= deadline {
                        return Err(Problem::Unavailable);
                    }
                    std::thread::sleep(Duration::from_millis(75));
                };
                authorized()?;
                let active = choice.display.id.clone();
                let weak = Arc::downgrade(peer);
                let id = active.clone();
                let lease = Lease::activate(
                    handle,
                    active.clone(),
                    || {
                        peer.switch_source(choice.target())
                            .map_err(|_| Problem::Unavailable)
                    },
                    move || {
                        let choice = original(display_choices().ok()?, &previous, &id)?;
                        weak.upgrade()?.switch_source(choice.target()).ok()?;
                        Some(choice)
                    },
                )?;
                authorized()?;
                resolution.virtual_screen = Some(lease);
                Ok(Change {
                    choice: Some(choice),
                    choices,
                    active: Some(active),
                    failed: false,
                })
            }
            Self::Remove { force } => {
                resolution.restore();
                let lease = resolution
                    .virtual_screen
                    .as_mut()
                    .ok_or(Problem::Unavailable)?;
                let (choice, closed) = lease.remove(force, VirtualDisplayHandle::try_close)?;
                let active = (!closed).then(|| lease.active.clone());
                if closed {
                    resolution.virtual_screen = None;
                }
                let mut failed = !closed || choice.is_none();
                let mut choices = display_choices().unwrap_or_default();
                if let Some(previous) = &choice
                    && let Some(current) =
                        choices.iter().find(|c| c.display.id == previous.display.id)
                    && current.source_id != previous.source_id
                {
                    // Removing a GDI device can renumber capture indices.
                    if peer.switch_source(current.target()).is_ok() {
                        return Ok(Change {
                            choice: Some(current.clone()),
                            choices,
                            active,
                            failed,
                        });
                    }
                    failed = true;
                    choices.clear();
                }
                Ok(Change {
                    failed,
                    choice,
                    choices,
                    active,
                })
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use nexdesk_session::control::Display;
    use std::sync::Mutex;
    fn choice(id: &str) -> Choice {
        Choice {
            source_id: 1,
            platform_id: 1,
            display: Display {
                id: id.into(),
                label: id.into(),
            },
        }
    }
    #[test]
    fn session_requires_control_and_local_consent_and_tracks_one_screen() {
        let old = choice("old");
        let new = choice("new");
        let mut desktop = RemoteDesktop::new(old.target(), None, false, 8192);
        desktop.state.security = Some(Default::default());
        desktop.state.selected = "old".into();
        let spec = VirtualDisplaySpec {
            width: 1920,
            height: 1080,
            fps: 60,
            scale_percent: 100,
        };
        let (policy, permit) = watch::channel(true);
        desktop.virtual_screen.policy = Some(permit);
        desktop.virtual_screen.status = Some(VirtualDisplayStatus::Available { driver: "mock" });
        assert!(matches!(
            desktop.virtual_work(Some(spec)),
            Err(Problem::Denied)
        ));
        desktop.can_switch_displays = true;
        assert!(!desktop.refresh_virtual(true));
        assert!(matches!(
            desktop.virtual_work(Some(spec)),
            Ok(Work::Create { .. })
        ));
        desktop.finish_virtual(Some(Change {
            choice: Some(new.clone()),
            choices: vec![old.clone(), new],
            active: Some("new".into()),
            failed: false,
        }));
        assert_eq!(desktop.state.selected, "new");
        assert_eq!(desktop.state.displays.len(), 2);
        assert!(matches!(
            desktop.virtual_work(Some(spec)),
            Err(Problem::Busy)
        ));
        assert!(matches!(
            desktop.virtual_work(None),
            Ok(Work::Remove { force: false })
        ));
        assert!(desktop.can_recover_virtual());
        assert!(!desktop.refresh_virtual(true));
        // The operator unplugged the idle virtual screen locally.
        desktop.state.displays.retain(|display| display.id == "old");
        assert!(desktop.refresh_virtual(true));
        assert!(desktop.refresh_virtual(false));
        policy.send_replace(false);
        assert!(desktop.refresh_virtual(true));
        desktop.finish_virtual(Some(Change {
            choice: Some(old.clone()),
            choices: vec![old],
            active: None,
            failed: false,
        }));
        assert_eq!(desktop.state.selected, "old");
        assert_eq!(desktop.state.displays.len(), 1);
        assert!(!desktop.can_recover_virtual());
        assert_eq!(
            desktop
                .state
                .security
                .as_ref()
                .unwrap()
                .virtual_display_active,
            None
        );
        assert!(matches!(
            desktop.virtual_work(Some(spec)),
            Err(Problem::Denied)
        ));
    }

    #[test]
    fn manual_remove_keeps_failed_restore_and_failed_detach_retryable() {
        let mut attempts = 0;
        let mut lease = Lease {
            handle: 0,
            active: "virtual".into(),
            restore: Some(Box::new(move || {
                attempts += 1;
                (attempts > 1).then(|| choice("physical"))
            })),
        };
        assert!(matches!(
            lease.remove(false, |_| panic!("must not detach")),
            Err(Problem::Unavailable)
        ));
        assert!(matches!(
            lease.remove(false, |n| {
                *n += 1;
                false
            }),
            Ok((Some(_), false))
        ));
        assert!(lease.restore.is_some());
        assert!(matches!(
            lease.remove(false, |n| {
                *n += 1;
                true
            }),
            Ok((Some(_), true))
        ));
        assert_eq!(lease.handle, 2);
        assert!(lease.restore.is_none());
    }

    #[test]
    fn forced_cleanup_attempts_detach_even_without_a_physical_screen() {
        let mut lease = Lease {
            handle: false,
            active: "virtual".into(),
            restore: Some(Box::new(|| None)),
        };
        assert!(matches!(
            lease.remove(true, |closed| {
                *closed = true;
                true
            }),
            Ok((None, true))
        ));
        assert!(lease.handle);
        assert!(lease.restore.is_none());
    }

    #[test]
    fn finishing_a_session_drops_the_lease_without_restarting_capture() {
        struct Driver(Arc<Mutex<Vec<&'static str>>>);
        impl Drop for Driver {
            fn drop(&mut self) {
                self.0.lock().unwrap().push("detach");
            }
        }
        for original_attached in [true, false] {
            let events = Arc::new(Mutex::new(Vec::new()));
            let log = events.clone();
            let lease = Lease {
                handle: Driver(events.clone()),
                active: "virtual".into(),
                restore: Some(Box::new(move || {
                    log.lock().unwrap().push("enumerate");
                    if original_attached {
                        log.lock().unwrap().push("restart");
                        Some(choice("original"))
                    } else {
                        None
                    }
                })),
            };
            lease.finish();
            assert_eq!(*events.lock().unwrap(), ["detach"]);
        }
    }

    #[test]
    fn failed_switch_detaches_without_retry_and_revocation_restores_first() {
        struct Driver(Arc<Mutex<Vec<&'static str>>>);
        impl Drop for Driver {
            fn drop(&mut self) {
                self.0.lock().unwrap().push("detach");
            }
        }
        for switched in [false, true] {
            let events = Arc::new(Mutex::new(Vec::new()));
            let log = events.clone();
            let result = Lease::activate(
                Driver(events.clone()),
                "virtual".into(),
                || {
                    events.lock().unwrap().push("switch");
                    switched.then_some(()).ok_or(Problem::Unavailable)
                },
                move || {
                    log.lock().unwrap().push("restore");
                    Some(choice("original"))
                },
            );
            assert_eq!(result.is_ok(), switched);
            // A revoked caller exits before transferring the lease to Resolution.
            drop(result);
            if switched {
                assert_eq!(*events.lock().unwrap(), ["switch", "restore", "detach"]);
            } else {
                assert_eq!(*events.lock().unwrap(), ["switch", "detach"]);
            }
        }
    }

    #[test]
    fn explicit_close_and_cancel_restore_before_driver_drop_exactly_once() {
        struct MockDriver(Arc<Mutex<Vec<&'static str>>>);
        impl Drop for MockDriver {
            fn drop(&mut self) {
                self.0.lock().unwrap().push("removed");
            }
        }
        for explicit in [true, false] {
            let events = Arc::new(Mutex::new(Vec::new()));
            let log = events.clone();
            let mut lease = Lease {
                handle: MockDriver(events.clone()),
                active: "virtual".into(),
                restore: Some(Box::new(move || {
                    let old = original(
                        vec![choice("other"), choice("virtual"), choice("old")],
                        "old",
                        "virtual",
                    )?;
                    assert_eq!(old.display.id, "old");
                    log.lock().unwrap().push("restored");
                    Some(old)
                })),
            };
            if explicit {
                assert!(matches!(lease.remove(false, |_| true), Ok((Some(_), true))));
            }
            drop(lease);
            assert_eq!(*events.lock().unwrap(), ["restored", "removed"]);
        }
        assert!(original(vec![choice("virtual")], "old", "virtual").is_none());
    }
}
