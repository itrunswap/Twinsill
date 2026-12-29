//! Probe the terminal at the far end of the PTY before starting the input stream.
//! SSH forwards escape sequences, but often omits TERM-specific environment and pixel sizes.
use std::io;

use crate::render::Backend;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) struct Cell {
    pub width: u32,
    pub height: u32,
}

impl Cell {
    pub const DEFAULT: Self = Self {
        width: 10,
        height: 20,
    };

    fn checked(width: u32, height: u32) -> Option<Self> {
        ((1..=128).contains(&width) && (1..=256).contains(&height))
            .then_some(Self { width, height })
    }

    fn from_area(width: u32, height: u32, size: (u16, u16)) -> Option<Self> {
        Self::checked(
            width.checked_div(size.0.into())?,
            height.checked_div(size.1.into())?,
        )
    }

    fn from_pty(size: (u16, u16)) -> Option<Self> {
        let window = crossterm::terminal::window_size().ok()?;
        // Some OpenSSH clients report a fixed VGA size, even when resizing the window.
        if (window.width, window.height) == (640, 480) || (window.columns, window.rows) != size {
            return None;
        }
        Self::from_area(window.width.into(), window.height.into(), size)
    }
}

#[derive(Default, Debug)]
struct Replies {
    attributes: bool,
    sixel: bool,
    kitty: bool,
    enhanced: bool,
    pixels: bool,
    cell: Option<Cell>,
}

#[cfg(any(unix, test))]
impl Replies {
    fn parse(data: &[u8], size: (u16, u16)) -> Self {
        let text = String::from_utf8_lossy(data);
        let mut info = Self {
            kitty: text.contains("\x1b_Gi=31;OK\x1b\\"),
            pixels: text.contains("\x1b[?1016;2$y"),
            ..Self::default()
        };
        for part in text.split('\x1b').skip(1) {
            let Some(csi) = part.strip_prefix('[') else {
                continue;
            };
            let Some(end) = csi.find(|c: char| ('@'..='~').contains(&c)) else {
                continue;
            };
            let params = &csi[..end];
            let private = params.starts_with('?');
            let Some(numbers) = params
                .trim_start_matches('?')
                .split(';')
                .map(|s| s.parse::<u32>().ok())
                .collect::<Option<Vec<_>>>()
            else {
                continue;
            };
            match (csi.as_bytes()[end], private, numbers.as_slice()) {
                (b'c', true, [_, features @ ..]) => {
                    info.attributes = true;
                    info.sixel = features.contains(&4);
                }
                (b'u', true, [_]) => info.enhanced = true,
                (b't', false, [6, height, width]) => {
                    info.cell = Cell::checked(*width, *height).or(info.cell);
                }
                (b't', false, [4, height, width]) if info.cell.is_none() => {
                    info.cell = Cell::from_area(*width, *height, size);
                }
                _ => {}
            }
        }
        info
    }
}

#[cfg(unix)]
fn query(kitty: bool, size: (u16, u16)) -> io::Result<Replies> {
    use std::{
        fs::OpenOptions,
        io::{Read, Write},
        os::unix::fs::OpenOptionsExt,
        time::{Duration, Instant},
    };

    // A separate file description keeps stdin blocking for crossterm afterwards.
    let Ok(mut tty) = OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NONBLOCK)
        .open("/dev/tty")
    else {
        return Ok(Replies::default());
    };
    let mut out = io::stdout().lock();
    if kitty {
        out.write_all(b"\x1b_Gi=31,s=1,v=1,a=q,t=d,f=24;AAAA\x1b\\")?;
    }
    // Pixel cell, pixel area, SGR-Pixels support, keyboard flags, then DA1 as the end marker.
    out.write_all(b"\x1b[16t\x1b[14t\x1b[?1016$p\x1b[?u\x1b[c")?;
    out.flush()?;
    drop(out);
    let deadline = Instant::now() + Duration::from_millis(600);
    let mut buffer = [0; 2048];
    let mut used = 0;
    let mut info = Replies::default();
    while Instant::now() < deadline && used < buffer.len() {
        match tty.read(&mut buffer[used..]) {
            Ok(0) => break,
            Ok(count) => {
                used += count;
                info = Replies::parse(&buffer[..used], size);
                if info.attributes {
                    break;
                }
            }
            Err(error) if error.kind() == io::ErrorKind::WouldBlock => {
                std::thread::sleep(Duration::from_millis(5));
            }
            Err(error) if error.kind() == io::ErrorKind::Interrupted => continue,
            Err(error) => return Err(error),
        }
    }
    Ok(info)
}

pub(crate) struct Display {
    pub backend: Backend,
    pub enhanced: bool,
    pub pixels: bool,
    pub fallback: Option<Backend>,
    cell: Option<Cell>,
    sixel: bool,
    kitty: bool,
}

impl Display {
    pub fn detect(requested: Option<Backend>, size: (u16, u16)) -> io::Result<Self> {
        let hint = Backend::detect();
        #[cfg(unix)]
        let replies = query(
            !Backend::multiplexed() && matches!(requested, None | Some(Backend::Kitty)),
            size,
        )?;
        #[cfg(not(unix))]
        let replies = {
            let _ = size;
            Replies::default()
        };
        Ok(Self::select(
            requested,
            hint,
            replies,
            Backend::multiplexed(),
        ))
    }

    fn select(requested: Option<Backend>, hint: Backend, replies: Replies, mux: bool) -> Self {
        let sixel = !mux && (replies.sixel || (!replies.attributes && hint == Backend::Sixel));
        let kitty = !mux && (replies.kitty || (!replies.attributes && hint == Backend::Kitty));
        let backend = match requested {
            Some(Backend::Ansi) => Backend::Ansi,
            None | Some(Backend::Kitty) if kitty => Backend::Kitty,
            None | Some(Backend::Sixel) if sixel => Backend::Sixel,
            _ => Backend::Ansi,
        };
        Self {
            backend,
            enhanced: replies.enhanced,
            pixels: replies.pixels && replies.cell.is_some() && !mux,
            fallback: requested.filter(|&mode| mode != backend),
            cell: replies.cell,
            sixel,
            kitty,
        }
    }

    pub fn cell(&self, size: (u16, u16)) -> Cell {
        self.cell
            .or_else(|| Cell::from_pty(size))
            .unwrap_or(Cell::DEFAULT)
    }

    pub fn report(&self, size: (u16, u16)) -> String {
        let cell = self.cell(size);
        let mut report = format!(
            "Grid: {}x{}  Cell: {}x{} px ({})\nSixel: {}  Kitty: {}  Pixel mouse: {}\nRenderer: {}",
            size.0,
            size.1,
            cell.width,
            cell.height,
            if self.cell.is_some() {
                "terminal"
            } else if Cell::from_pty(size).is_some() {
                "PTY"
            } else {
                "estimated"
            },
            self.sixel,
            self.kitty,
            self.pixels,
            self.backend.name()
        );
        if self.backend == Backend::Ansi {
            report.push_str(
                "\nANSI preview only. For graphics, use a Sixel/Kitty terminal or --browser.",
            );
        }
        report
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn windows_terminal_reports_virtual_pixels_and_sixel_over_ssh() {
        let replies = Replies::parse(
            b"\x1b[6;20;10t\x1b[4;480;640t\x1b[?61;4;6;7;14;21;22;23;24;28;32;42c",
            (120, 30),
        );
        let display = Display::select(None, Backend::Ansi, replies, false);
        assert_eq!(display.backend, Backend::Sixel);
        assert_eq!(display.cell, Some(Cell::DEFAULT));
        assert!(!display.pixels);
        assert!(display.fallback.is_none());
    }

    #[test]
    fn kitty_requires_a_complete_reply_and_pixel_mouse_needs_metrics() {
        let replies = Replies::parse(
            b"\x1b_Gi=31;OK\x1b\\\x1b[4;432;720t\x1b[?1016;2$y\x1b[?0u\x1b[?62;4;22c",
            (80, 24),
        );
        let display = Display::select(None, Backend::Ansi, replies, false);
        assert_eq!(display.backend, Backend::Kitty);
        assert_eq!(
            display.cell,
            Some(Cell {
                width: 9,
                height: 18
            })
        );
        assert!(display.enhanced && display.pixels);
        let partial = Replies::parse(b"\x1b[?1016;2$y\x1b[6;0;65535t\x1b_Gi=31;OK", (80, 24));
        let fallback = Display::select(Some(Backend::Kitty), Backend::Ansi, partial, false);
        assert!(!fallback.pixels);
        assert_eq!(fallback.cell, None);
        assert_eq!(fallback.backend, Backend::Ansi);
    }

    #[test]
    fn unsupported_forced_modes_and_multiplexers_use_preview() {
        for mode in [Backend::Kitty, Backend::Sixel] {
            for bytes in [
                b"".as_slice(),
                b"\x1b[?4;14;24c",
                b"\x1b[?1;2c",
                b"\x1b[?61;4",
            ] {
                let info = Replies::parse(bytes, (80, 24));
                let display = Display::select(Some(mode), Backend::Ansi, info, false);
                assert_eq!(display.backend, Backend::Ansi);
                assert_eq!(display.fallback, Some(mode));
            }
            let info = Replies {
                sixel: true,
                kitty: true,
                ..Default::default()
            };
            assert_eq!(
                Display::select(None, mode, info, true).backend,
                Backend::Ansi
            );
        }
        let info = Replies {
            sixel: true,
            kitty: true,
            ..Default::default()
        };
        assert_eq!(
            Display::select(Some(Backend::Ansi), Backend::Sixel, info, false).backend,
            Backend::Ansi
        );
    }
}
