//! Enumerate sources and keep display selection in step with capture changes.

use super::*;

impl RemoteDesktop {
    pub(super) fn update(
        &mut self,
        peer: &HostPeer,
        display_busy: bool,
    ) -> Result<Option<Choice>, ()> {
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

    pub(super) fn refresh_displays(
        &mut self,
        mut choices: Vec<Choice>,
    ) -> Result<Option<Choice>, ()> {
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

    pub(super) fn selection(&self, action: &Action) -> Option<Choice> {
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

    pub(crate) fn report_display_rate(
        &mut self,
        requested: u16,
        effective: u16,
        reason: Option<DisplayRateCapReason>,
    ) {
        self.state.display_rate = Some(DisplayRate {
            requested: requested.into(),
            effective: effective.into(),
            cap_reason: reason.map(|reason| reason as i32),
        });
    }

    pub(crate) fn refresh_source(&self) -> RefreshSource {
        RefreshSource {
            display: self.lookup_monitor(self.state.selected.clone()),
            capture: self.target,
        }
    }
}
