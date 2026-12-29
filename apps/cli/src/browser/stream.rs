use std::{io, time::Duration};

use axum::extract::ws::{Message, WebSocket};
use futures_util::{SinkExt, StreamExt};
use jpeg_encoder::{ColorType, Encoder, SamplingFactor};
use nexdesk_media::PixelFrame;
use nexdesk_session::control::{Action, ActionKind, DesktopState};
use serde::Deserialize;
use serde_json::json;
use tokio::{
    sync::mpsc,
    task::JoinSet,
    time::{Instant, interval, timeout},
};

use crate::{Result, desktop::Live};

pub(super) fn heartbeat(live: &Live) -> bool {
    if live.view.has_ended() {
        return false;
    }
    live.send(live.action(ActionKind::Heartbeat));
    true
}

// Never accept a raw host action, capability, or input grant from a web page.
#[derive(Debug, Deserialize)]
#[serde(tag = "kind", rename_all = "lowercase", deny_unknown_fields)]
enum Event {
    Key {
        code: u32,
        down: bool,
    },
    Move {
        x: u16,
        y: u16,
    },
    Button {
        x: u16,
        y: u16,
        code: u8,
        down: bool,
    },
    Wheel {
        x: i16,
        y: i16,
    },
    Release,
}

impl Event {
    fn action(self, generation: u64) -> Option<Action> {
        let mut action = match self {
            Self::Key { code, down } => Action {
                code,
                down,
                ..Action::simple(ActionKind::Key)
            },
            Self::Move { x, y } => Action {
                x: x.into(),
                y: y.into(),
                ..Action::simple(ActionKind::Move)
            },
            Self::Button { x, y, code, down } => Action {
                x: x.into(),
                y: y.into(),
                code: code.into(),
                down,
                ..Action::simple(ActionKind::Button)
            },
            Self::Wheel { x, y } => Action {
                x: x.into(),
                y: y.into(),
                ..Action::simple(ActionKind::Wheel)
            },
            Self::Release => Action::simple(ActionKind::Release),
        };
        action.generation = generation;
        action.valid().then_some(action)
    }
}

#[derive(Debug, Deserialize)]
#[serde(tag = "kind", rename_all = "lowercase", deny_unknown_fields)]
enum Client {
    Painted,
    Close,
    Input { generation: String, event: Event },
}

#[derive(PartialEq, Eq)]
struct Access {
    generation: String,
    allowed: bool,
}

impl Access {
    fn new(granted: bool, state: Option<&DesktopState>) -> Self {
        Self {
            // Host generations are u64 and need not fit a JS Number.
            generation: state.map(|s| s.generation.to_string()).unwrap_or_default(),
            allowed: granted && state.is_some_and(|s| s.can_input),
        }
    }

    fn message(&self) -> Message {
        Message::Text(
            json!({"kind":"state", "generation":self.generation, "control":self.allowed})
                .to_string()
                .into(),
        )
    }

    fn input(&self, generation: &str, event: Event) -> Option<Action> {
        if !self.allowed || generation != self.generation {
            return None;
        }
        event.action(self.generation.parse().ok()?)
    }
}

// Preserve source pixels and chroma for text. No terminal-cell quantization.
fn jpeg(width: u32, height: u32, rgba: &[u8]) -> io::Result<Vec<u8>> {
    let pixels = u64::from(width) * u64::from(height);
    if !(1..=16_777_216).contains(&pixels)
        || rgba.len() != pixels as usize * 4
        || width > u32::from(u16::MAX)
        || height > u32::from(u16::MAX)
    {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            "invalid browser frame dimensions",
        ));
    }
    let mut image = Vec::new();
    let mut encoder = Encoder::new(&mut image, 90);
    encoder.set_sampling_factor(SamplingFactor::F_1_1);
    encoder
        .encode(rgba, width as u16, height as u16, ColorType::Rgba)
        .map_err(io::Error::other)?;
    Ok(image)
}

pub(super) async fn run(
    live: &mut Live,
    socket: WebSocket,
    mut latest: Option<PixelFrame>,
) -> Result<()> {
    let (mut sink, mut source) = socket.split();
    let (send, mut queue) = mpsc::channel::<Message>(6);
    let writer = async move {
        while let Some(message) = queue.recv().await {
            timeout(Duration::from_secs(10), sink.send(message)).await??;
        }
        Ok(())
    };
    tokio::pin!(writer);
    let mut access = Access::new(live.can_control, live.state.as_ref());
    send.try_send(access.message())?;
    let mut heartbeat_tick = interval(Duration::from_millis(750));
    let mut redraw = interval(Duration::from_millis(50));
    redraw.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
    let mut jobs = JoinSet::new();
    let mut outstanding = None::<Instant>;
    let mut last_seen = Instant::now();
    let mut ping = interval(Duration::from_secs(1));
    let mut silent = false;

    loop {
        tokio::select! {
            result = &mut writer => return result,
            _ = heartbeat_tick.tick() => {
                if !heartbeat(live) { break; }
            }
            _ = ping.tick() => {
                if !silent && last_seen.elapsed() >= nexdesk_session::control::INPUT_SILENCE {
                    // Keep the host heartbeat alive, but do not hold keys through a broken SSH link.
                    if access.allowed { live.release(); }
                    silent = true;
                }
                if last_seen.elapsed() > Duration::from_secs(12)
                    || outstanding.is_some_and(|t| t.elapsed() > Duration::from_secs(20)) {
                    return Err(io::Error::new(io::ErrorKind::TimedOut, "browser stopped responding").into());
                }
                send.try_send(Message::Ping(Default::default()))?;
            }
            packet = live.control.recv() => {
                if !live.update(packet) { break; }
                let next = Access::new(live.can_control, live.state.as_ref());
                if next != access {
                    if access.allowed { live.release(); }
                    access = next;
                    send.try_send(access.message())?;
                }
            }
            message = source.next() => {
                let Some(message) = message else { break; };
                last_seen = Instant::now();
                silent = false;
                match message? {
                    Message::Close(_) => break,
                    Message::Pong(_) | Message::Ping(_) => continue,
                    Message::Binary(_) => break,
                    Message::Text(text) => match serde_json::from_str::<Client>(&text)? {
                        Client::Close => break,
                        Client::Painted => outstanding = None,
                        Client::Input { generation, event } => {
                            if let Some(action) = access.input(&generation, event)
                                && !live.send(action) {
                                return Err(io::Error::other("control channel unavailable").into());
                            }
                        }
                    }
                }
            }
            frame = live.view.next_frame() => {
                latest = frame?;
                if latest.is_none() { break; }
            }
            // One encoder, one image awaiting paint, one replaceable latest
            // frame. A congested SSH link must not starve input or heartbeats.
            _ = redraw.tick(), if latest.is_some() && jobs.is_empty() && outstanding.is_none() => {
                let frame = latest.take().expect("pending frame");
                jobs.spawn_blocking(move || jpeg(frame.width, frame.height, &frame.rgba));
            }
            Some(result) = jobs.join_next() => {
                send.try_send(Message::Binary(result??.into()))?;
                outstanding = Some(Instant::now());
            }
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn input_requires_control_grant_current_generation_and_host_permission() {
        let mut desktop = DesktopState {
            can_input: true,
            generation: u64::MAX,
            ..Default::default()
        };
        let key = || Event::Key {
            code: 0x70004,
            down: true,
        };
        let current = u64::MAX.to_string();
        let access = Access::new(true, Some(&desktop));
        let action = access.input(&current, key()).unwrap();
        assert_eq!(action.generation, u64::MAX);
        assert_eq!(action.kind(), ActionKind::Key);
        assert!(action.down);
        assert!(access.input("1", key()).is_none());
        assert!(
            Access::new(false, Some(&desktop))
                .input(&current, key())
                .is_none()
        );
        assert!(Access::new(true, None).input("", key()).is_none());
        desktop.can_input = false;
        assert!(
            Access::new(true, Some(&desktop))
                .input(&current, key())
                .is_none()
        );
    }

    #[test]
    fn malformed_or_privileged_events_cannot_reach_the_control_pipe() {
        for data in [
            r#"{"kind":"heartbeat"}"#,
            r#"{"kind":"move","x":65536,"y":0}"#,
            r#"{"kind":"select","display":"1"}"#,
            r#"{"kind":"key","code":458756,"down":true,"grant":true}"#,
        ] {
            assert!(serde_json::from_str::<Event>(data).is_err());
        }
        for event in [
            Event::Key {
                code: 1,
                down: true,
            },
            Event::Wheel { x: 0, y: -1201 },
            Event::Button {
                x: 0,
                y: 0,
                code: 6,
                down: true,
            },
        ] {
            assert!(event.action(1).is_none());
        }
        let point = Event::Move { x: 65535, y: 0 }.action(1).unwrap();
        assert_eq!((point.x, point.y), (65535, 0));
    }

    #[test]
    fn hd_frame_preserves_pixel_dimensions() {
        let frame = jpeg(1920, 1080, &vec![128; 1920 * 1080 * 4]).unwrap();
        assert_eq!(frame[..2], [0xff, 0xd8]);
        let start = frame.windows(2).position(|w| w == [0xff, 0xc0]).unwrap();
        assert_eq!(&frame[start + 5..start + 9], &[4, 56, 7, 128]); // SOF0, big-endian height and width
        assert!(jpeg(1920, 1080, &[0; 4]).is_err());
        assert!(jpeg(u32::MAX, u32::MAX, &[]).is_err());
    }
}
