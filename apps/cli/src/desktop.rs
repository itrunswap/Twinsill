use std::{
    io::{self, Write},
    sync::{
        Arc,
        atomic::{AtomicU8, Ordering},
    },
    time::Duration,
};

use crossterm::{
    event::{Event, EventStream, KeyCode, KeyEvent, KeyEventKind, MouseEvent},
    terminal,
};
use futures_util::StreamExt;
use nexdesk_media::{ControlPipe, DesktopView, PixelFrame, Preset, Quality, ReceivedSound};
use nexdesk_session::{
    ConnectedDesktop,
    collaboration::{Capabilities, Problem, Reply, Request, decode, encode},
    control::{Action, ActionKind, ControlMessage, DesktopState, Grant},
};

use crate::{
    Result, input,
    probe::Display,
    render::{Backend, Layout, Renderer, Viewport},
    terminal::Terminal,
};

pub(crate) const HELP: &str = "help | zoom 1..8 | pan left/right/up/down | monitor [number] | quality auto/clear/smooth [fps] | mute | volume 0..100 | stats | control | quit";

pub(crate) struct Live {
    pub(crate) view: DesktopView,
    pub(crate) control: ControlPipe,
    pub(crate) collaboration: Option<ControlPipe>,
    pub(crate) shell: Option<ControlPipe>,
    pub(crate) state: Option<DesktopState>,
    pub(crate) viewport: Viewport,
    pub(crate) can_control: bool,
    pub(crate) remote_mode: bool,
    volume: Arc<AtomicU8>,
    sound: Option<ReceivedSound>,
    keys: input::Keyboard,
    mouse: input::Mouse,
}

impl Live {
    pub(crate) fn new(connection: ConnectedDesktop) -> Result<Self> {
        let can_control = connection.grant == Grant::Control;
        let audio = connection
            .capabilities
            .unwrap_or_default()
            .includes(Capabilities::AUDIO);
        let mut view = connection.connection.view;
        let pipes = view
            .take_pipes()
            .ok_or_else(|| io::Error::other("missing desktop channels"))?;
        let volume = Arc::new(AtomicU8::new(0));
        let sound = audio.then(|| view.listen_sound(volume.clone())).flatten();
        Ok(Self {
            view,
            control: pipes.control,
            collaboration: pipes.collaboration,
            shell: pipes.shell,
            state: None,
            viewport: Viewport::default(),
            can_control,
            remote_mode: false,
            volume,
            sound,
            keys: input::Keyboard::default(),
            mouse: input::Mouse::default(),
        })
    }

    pub(crate) fn action(&self, kind: ActionKind) -> Action {
        Action {
            generation: self.state.as_ref().map_or(0, |s| s.generation),
            ..Action::simple(kind)
        }
    }

    pub(crate) fn send(&self, action: Action) -> bool {
        action.valid() && self.control.send(&ControlMessage::Action(action).pack())
    }

    pub(crate) fn release(&mut self) {
        self.keys = input::Keyboard::default();
        self.mouse = input::Mouse::default();
        self.send(self.action(ActionKind::Release));
    }

    pub(crate) fn local(&mut self) {
        self.release();
        self.remote_mode = false;
    }

    pub(crate) fn update(&mut self, packet: Option<Vec<u8>>) -> bool {
        match packet.as_deref().and_then(ControlMessage::unpack) {
            Some(ControlMessage::State(state)) => {
                if self
                    .state
                    .as_ref()
                    .is_some_and(|old| old.generation != state.generation)
                {
                    self.release();
                }
                if !state.can_input {
                    self.local();
                }
                self.state = Some(state);
                true
            }
            _ => false,
        }
    }

    pub(crate) fn pointer(&self, action: Action) {
        if self.remote_mode && self.state.as_ref().is_some_and(|s| s.can_input) {
            self.send(action);
        }
    }

    pub(crate) fn transmit(&self, code: u32, down: bool) -> bool {
        self.send(Action {
            code,
            down,
            ..self.action(ActionKind::Key)
        })
    }

    pub(crate) fn stroke(&mut self, key: KeyEvent, key_releases: bool) {
        if !self.remote_mode || !self.state.as_ref().is_some_and(|s| s.can_input) {
            return;
        }
        for (code, down) in self.keys.stroke(key, key_releases) {
            self.transmit(code, down);
        }
    }

    pub(crate) async fn command(&mut self, command: &str) -> CommandResult {
        self.local();
        let words: Vec<_> = command.split_whitespace().collect();
        let status = match words.as_slice() {
            ["help"] | [] => HELP.into(),
            ["quit"] => return CommandResult::Quit,
            ["control"] => {
                self.remote_mode =
                    self.can_control && self.state.as_ref().is_some_and(|state| state.can_input);
                if self.remote_mode {
                    "Remote keyboard and mouse enabled.".into()
                } else {
                    "The host has not granted keyboard and mouse control.".into()
                }
            }
            ["zoom", value] => match value.parse::<f64>() {
                Ok(zoom) if (1.0..=8.0).contains(&zoom) => {
                    self.viewport.zoom(zoom);
                    format!("Zoom {zoom}x")
                }
                _ => "Use zoom 1 through 8.".into(),
            },
            ["pan", direction] => {
                let (x, y) = match *direction {
                    "left" => (-0.18, 0.0),
                    "right" => (0.18, 0.0),
                    "up" => (0.0, -0.18),
                    "down" => (0.0, 0.18),
                    _ => return CommandResult::Status("Use pan left, right, up or down.".into()),
                };
                self.viewport.pan(x, y);
                "Viewport moved.".into()
            }
            ["monitor"] => self
                .state
                .as_ref()
                .map_or("Waiting for displays.".into(), |state| {
                    state
                        .displays
                        .iter()
                        .enumerate()
                        .map(|(index, display)| {
                            format!(
                                "{} {}{}",
                                index + 1,
                                clean(&display.label),
                                if state.selected == display.id {
                                    " (active)"
                                } else {
                                    ""
                                }
                            )
                        })
                        .collect::<Vec<_>>()
                        .join("   ")
                }),
            ["monitor", number] => {
                let index = number.parse::<usize>().ok().and_then(|n| n.checked_sub(1));
                let display = index.and_then(|index| self.state.as_ref()?.displays.get(index));
                if let Some(display) = display {
                    self.send(Action {
                        display: display.id.clone(),
                        ..self.action(ActionKind::Select)
                    });
                    format!("Selecting {}", clean(&display.label))
                } else {
                    "Display number unavailable. Use monitor to list displays.".into()
                }
            }
            ["quality", preset] | ["quality", preset, _] => {
                let fps = words
                    .get(2)
                    .map_or(Some(30), |value| value.parse::<u16>().ok());
                let preset = match *preset {
                    "auto" => Some(Preset::Auto),
                    "clear" => Some(Preset::Clear),
                    "smooth" => Some(Preset::Smooth),
                    _ => None,
                };
                if let Some((preset, fps)) =
                    preset.zip(fps).filter(|(_, fps)| (10..=60).contains(fps))
                {
                    self.quality(Quality::new(preset, fps)).await
                } else {
                    "Use quality auto, clear or smooth and a frame rate from 10 to 60.".into()
                }
            }
            ["mute"] => {
                self.volume.store(0, Ordering::Release);
                "Muted.".into()
            }
            ["volume", value] => match value.parse::<u8>() {
                Ok(value) if value <= 100 && self.sound.is_some() => {
                    self.volume.store(value, Ordering::Release);
                    format!("Volume {value}%")
                }
                _ => "Audio must be requested and granted. Use volume 0 through 100.".into(),
            },
            ["stats"] => match self.view.stats().await {
                Ok(stats) => {
                    let network = stats.ice.as_ref().map_or("ICE pending".into(), |ice| {
                        format!(
                            "{} {:.1} ms",
                            if ice.relayed { "TURN" } else { "Direct" },
                            ice.rtt_ms
                        )
                    });
                    format!(
                        "{network}  {}  {} decoded  {} dropped",
                        stats.video_codec.as_deref().unwrap_or("Video pending"),
                        stats.video_frames,
                        stats.dropped_frames
                    )
                }
                Err(_) => "Media statistics unavailable.".into(),
            },
            _ => "Unknown command. Type help.".into(),
        };
        CommandResult::Status(status)
    }

    async fn quality(&mut self, quality: Quality) -> String {
        let Some(pipe) = self.collaboration.as_mut() else {
            return "Session settings unavailable.".into();
        };
        let request = encode(1, &Request::Quality { quality }, Vec::new());
        if !request.is_some_and(|packet| pipe.send(&packet)) {
            return "Session settings unavailable.".into();
        }
        let reply = tokio::time::timeout(Duration::from_secs(3), pipe.recv())
            .await
            .ok()
            .flatten();
        match reply
            .as_deref()
            .and_then(decode::<std::result::Result<Reply, Problem>>)
        {
            Some((1, Ok(Reply::Quality { quality }), _)) => {
                format!("Quality {:?} · {} FPS", quality.preset, quality.fps)
            }
            _ => "Host did not confirm the quality change.".into(),
        }
    }

    pub(crate) fn close(&mut self) {
        self.local();
        self.send(self.action(ActionKind::Close));
    }
}

pub(crate) enum CommandResult {
    Quit,
    Status(String),
}

pub(crate) async fn run(connected: ConnectedDesktop, requested: Option<Backend>) -> Result<()> {
    let mut live = Live::new(connected)?;
    let mut terminal = Terminal::open()?;
    let display = Display::detect(requested, terminal::size()?)?;
    terminal.enable_viewer(live.can_control, display.enhanced, display.pixels)?;
    let mut events = EventStream::new();
    let mut size = terminal::size()?;
    let mut cell = display.cell(size);
    let mut renderer = Some(Renderer::new(display.backend));
    let mut ui = Ui {
        layout: None,
        command: String::new(),
        status: if let Some(mode) = display.fallback {
            format!(
                "{} not detected. ANSI preview. Use a graphics terminal or --browser.",
                mode.name()
            )
        } else if live.can_control {
            "Type control to send keyboard and mouse input. Type help for commands.".into()
        } else {
            "Type help for commands.".into()
        },
    };
    let mut heartbeats = tokio::time::interval(Duration::from_millis(750));
    let mut jobs = tokio::task::JoinSet::<io::Result<Paint>>::new();
    let mut latest = None;
    let mut redraw = false;
    let mut clear = true;
    let mut bars = true;
    let mut next = tokio::time::Instant::now();
    let result: Result<()> = async {
        loop {
            tokio::select! {
                packet = live.control.recv() => {
                    let old = live.state.as_ref().map(|state|state.generation);
                    let remote = live.remote_mode;
                    if !live.update(packet) { break }
                    if old.is_some() && old != live.state.as_ref().map(|state|state.generation) {
                        latest = None;
                        clear = true;
                        ui.layout = None;
                    }
                    if remote && !live.remote_mode {
                        ui.status = "Control permission revoked. Local commands.".into();
                    }
                    bars = true;
                }
                _ = heartbeats.tick() => {
                    if live.view.has_ended() { break }
                    live.send(live.action(ActionKind::Heartbeat));
                    bars = true;
                }
                frame = live.view.next_frame() => {
                    let Some(frame) = frame? else { break };
                    latest = Some(frame);
                    redraw = true;
                }
                // The writer owns at most one in-flight frame. Keep only the newest
                // pending frame, and repaint the last one even if the host is idle.
                _ = tokio::time::sleep_until(next), if jobs.is_empty() && (bars || clear || (redraw && latest.is_some())) => {
                    let mut painter = renderer.take().expect("idle renderer");
                    painter.cell = cell;
                    let mut lines = Vec::new();
                    ui.line(&mut lines, &live, &display, size)?;
                    let frame = if redraw && size.0>=12 && size.1>=5 { latest.take() } else { None };
                    let viewport = live.viewport;
                    let generation = live.state.as_ref().map(|state|state.generation);
                    let reset = clear;
                    jobs.spawn_blocking(move || {
                        let start = tokio::time::Instant::now();
                        let mut data = Vec::new();
                        if reset {painter.clear(&mut data)?;}
                        let layout = match &frame {
                            Some(frame) => painter.draw(frame, viewport, size.0, size.1, &mut data)?,
                            None => None,
                        };
                        let mut out = io::stdout().lock();
                        out.write_all(&data)?;
                        out.write_all(&lines)?;
                        out.flush()?;
                        Ok(Paint{renderer:painter,frame,layout,generation,start})
                    });
                    redraw = false;
                    clear = false;
                    bars = false;
                }
                Some(done) = jobs.join_next() => {
                    let paint = done??;
                    renderer = Some(paint.renderer);
                    if let Some(frame) = paint.frame
                        && (paint.generation.is_none() || paint.generation==live.state.as_ref().map(|state|state.generation)) {
                        if !clear {
                            ui.layout = paint.layout;
                            // Target 15-30 FPS, yielding to slower SSH links without queuing frames.
                            let delay = (paint.start.elapsed()*2).clamp(Duration::from_millis(33),Duration::from_millis(67));
                            next = paint.start + delay;
                        }
                        latest.get_or_insert(frame);
                    }
                }
                event = events.next() => match event.transpose()? {
                    None => break,
                    Some(Event::FocusLost) => {
                        live.local();
                        ui.status = "Focus lost. Type control to resume.".into();
                        bars = true;
                    }
                    Some(Event::Resize(cols, rows)) => {
                        live.release();
                        size = (cols, rows);
                        cell = display.cell(size);
                        clear = true;
                        ui.layout = None;
                        redraw = true;
                    }
                    Some(Event::Mouse(event)) => ui.mouse(&mut live, event,display.pixels),
                    Some(Event::Key(key)) if key.kind != KeyEventKind::Release && input::shortcut(key, 'q') => break,
                    Some(Event::Key(key)) if key.kind != KeyEventKind::Release && input::shortcut(key, 'g') => {
                        live.local();
                        ui.command.clear();
                        ui.status = "Local command mode. Type control to resume.".into();
                        bars = true;
                    }
                    Some(Event::Key(key)) if live.remote_mode => live.stroke(key, terminal.key_releases()),
                    Some(Event::Key(key)) if key.kind != KeyEventKind::Release => {
                        if key.code == KeyCode::Enter {
                            let viewport = live.viewport;
                            match live.command(&ui.command).await {
                                CommandResult::Quit => break,
                                CommandResult::Status(status) => ui.status = status,
                            }
                            ui.command.clear();
                            if live.viewport != viewport {
                                ui.layout = None;
                                clear = true;
                                redraw = true;
                            }
                        } else if key.code == KeyCode::Backspace {
                            ui.command.pop();
                        } else if let KeyCode::Char(c) = key.code
                            && (c.is_ascii_graphic() || c == ' ') && ui.command.len() < 128
                        {
                            ui.command.push(c);
                        }
                        bars = true;
                    }
                    _ => {}
                }
            }
        }
        Ok(())
    }.await;
    live.close();
    // Do not let a late DCS or Kitty image leak into the user's shell.
    while jobs.join_next().await.is_some() {}
    let _ = Renderer::new(display.backend).clear(&mut io::stdout());
    drop(terminal);
    result
}

struct Paint {
    renderer: Renderer,
    frame: Option<PixelFrame>,
    layout: Option<Layout>,
    generation: Option<u64>,
    start: tokio::time::Instant,
}

struct Ui {
    layout: Option<Layout>,
    command: String,
    status: String,
}

impl Ui {
    fn line(
        &self,
        out: &mut impl Write,
        live: &Live,
        display: &Display,
        size: (u16, u16),
    ) -> io::Result<()> {
        if size.0 < 12 || size.1 < 5 {
            return Ok(());
        }
        let width = usize::from(size.0 - 1);
        let mode = if live.remote_mode {
            "Remote control"
        } else {
            "Local commands"
        };
        let resolution = live
            .state
            .as_ref()
            .map(|state| format!("{}x{}", state.width, state.height))
            .unwrap_or_default();
        let backend = display.fallback.map_or_else(
            || display.backend.name().to_string(),
            |mode| format!("ANSI ({} not detected)", mode.name()),
        );
        let header =
            format!("Twinsill  {backend}  {resolution}  {mode}  Ctrl+G commands  Ctrl+Q quit");
        let footer = if live.remote_mode {
            String::new()
        } else {
            let tail = self.command.len().saturating_sub(width.saturating_sub(2));
            format!("> {}", &self.command[tail..])
        };
        write!(
            out,
            "\x1b[1;1H\x1b[2K{}\x1b[{};1H\x1b[2K{}\x1b[{};1H\x1b[2K{}",
            header.chars().take(width).collect::<String>(),
            size.1 - 1,
            self.status.chars().take(width).collect::<String>(),
            size.1,
            footer.chars().take(width).collect::<String>(),
        )?;
        out.flush()
    }

    fn mouse(&self, live: &mut Live, event: MouseEvent, pixels: bool) {
        if !live.remote_mode
            || !live.can_control
            || !live.state.as_ref().is_some_and(|s| s.can_input)
        {
            return;
        }
        if let Some(layout) = self.layout {
            for mut action in live.mouse.actions(layout, event, pixels) {
                action.generation = live.state.as_ref().map_or(0, |s| s.generation);
                live.pointer(action);
            }
        }
    }
}

pub(crate) fn clean(text: &str) -> String {
    text.chars()
        .map(|c| {
            if c.is_ascii() && !c.is_ascii_control() {
                c
            } else {
                '?'
            }
        })
        .collect()
}
