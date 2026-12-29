use std::io::{self, Write};

use crossterm::{
    cursor::{Hide, Show},
    event::{
        DisableFocusChange, DisableMouseCapture, EnableFocusChange, EnableMouseCapture,
        KeyboardEnhancementFlags, PopKeyboardEnhancementFlags, PushKeyboardEnhancementFlags,
    },
    execute,
    terminal::{EnterAlternateScreen, LeaveAlternateScreen, disable_raw_mode, enable_raw_mode},
};

pub(crate) struct Terminal {
    mouse: bool,
    pixels: bool,
    viewer: bool,
    enhanced: bool,
}

impl Terminal {
    pub(crate) fn open() -> io::Result<Self> {
        enable_raw_mode()?;
        let terminal = Self {
            mouse: false,
            pixels: false,
            viewer: false,
            enhanced: false,
        };
        execute!(io::stdout(), EnterAlternateScreen)?;
        Ok(terminal)
    }

    pub(crate) fn enable_viewer(
        &mut self,
        mouse: bool,
        enhanced: bool,
        pixels: bool,
    ) -> io::Result<()> {
        let mut out = io::stdout();
        self.viewer = true;
        self.mouse = mouse;
        self.enhanced = enhanced;
        if enhanced {
            execute!(
                out,
                PushKeyboardEnhancementFlags(
                    KeyboardEnhancementFlags::DISAMBIGUATE_ESCAPE_CODES
                        | KeyboardEnhancementFlags::REPORT_EVENT_TYPES
                )
            )?;
        }
        execute!(out, Hide, EnableFocusChange)?;
        if mouse {
            execute!(out, EnableMouseCapture)?;
            if pixels {
                self.pixels = true;
                out.write_all(b"\x1b[?1016h")?;
                out.flush()?;
            }
        }
        Ok(())
    }

    pub(crate) fn key_releases(&self) -> bool {
        self.enhanced || cfg!(windows)
    }
}

impl Drop for Terminal {
    fn drop(&mut self) {
        let mut out = io::stdout();
        if self.pixels {
            let _ = out.write_all(b"\x1b[?1016l");
        }
        if self.mouse {
            let _ = execute!(out, DisableMouseCapture);
        }
        if self.enhanced {
            let _ = execute!(out, PopKeyboardEnhancementFlags);
        }
        if self.viewer {
            let _ = execute!(out, DisableFocusChange);
        }
        let _ = out.write_all(b"\x1b[0m");
        let _ = execute!(out, Show, LeaveAlternateScreen);
        let _ = disable_raw_mode();
    }
}
