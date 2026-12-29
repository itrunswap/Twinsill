use std::{env, fmt::Write as _, io, str::FromStr};

use base64::{Engine, engine::general_purpose::STANDARD};
use nexdesk_media::PixelFrame;

use crate::probe::Cell;

mod sixel;

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub(crate) enum Backend {
    Ansi,
    Kitty,
    Sixel,
}

impl Backend {
    pub(crate) fn multiplexed() -> bool {
        let term = env::var("TERM").unwrap_or_default();
        term.starts_with("tmux") || term.starts_with("screen") || env::var_os("TMUX").is_some()
    }

    pub(crate) fn detect() -> Self {
        let term = env::var("TERM").unwrap_or_default();
        if Self::multiplexed() {
            Self::Ansi
        } else if term == "xterm-kitty" || env::var_os("KITTY_WINDOW_ID").is_some() {
            Self::Kitty
        } else if term.contains("sixel")
            || term.starts_with("mlterm")
            || (cfg!(windows) && env::var_os("WT_SESSION").is_some())
        {
            Self::Sixel
        } else {
            Self::Ansi
        }
    }

    pub(crate) fn name(self) -> &'static str {
        match self {
            Self::Ansi => "ANSI",
            Self::Kitty => "Kitty",
            Self::Sixel => "Sixel",
        }
    }
}

impl FromStr for Backend {
    type Err = io::Error;

    fn from_str(value: &str) -> Result<Self, Self::Err> {
        match value {
            "ansi" => Ok(Self::Ansi),
            "kitty" => Ok(Self::Kitty),
            "sixel" => Ok(Self::Sixel),
            _ => Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "unknown terminal renderer",
            )),
        }
    }
}

#[derive(Clone, Copy, PartialEq)]
pub(crate) struct Viewport {
    zoom: f64,
    center_x: f64,
    center_y: f64,
}

impl Default for Viewport {
    fn default() -> Self {
        Self {
            zoom: 1.0,
            center_x: 0.5,
            center_y: 0.5,
        }
    }
}

impl Viewport {
    pub(crate) fn zoom(&mut self, value: f64) {
        self.zoom = value.clamp(1.0, 8.0);
        self.clamp();
    }

    pub(crate) fn pan(&mut self, x: f64, y: f64) {
        self.center_x += x / self.zoom;
        self.center_y += y / self.zoom;
        self.clamp();
    }

    fn clamp(&mut self) {
        let half = 0.5 / self.zoom;
        self.center_x = self.center_x.clamp(half, 1.0 - half);
        self.center_y = self.center_y.clamp(half, 1.0 - half);
    }

    // The line-oriented bridge has no terminal margins or pixel reports.
    fn layout(self, width: u32, height: u32, cols: u16, rows: u16) -> Layout {
        let mut layout = self.fit((width, height), (cols, rows), Cell::DEFAULT, Backend::Ansi);
        layout.column = 0;
        layout.row = 1;
        layout
    }

    fn fit(self, source: (u32, u32), area: (u16, u16), cell: Cell, backend: Backend) -> Layout {
        let (cols, rows) = area;
        let (width, height) = (f64::from(source.0), f64::from(source.1));
        let (cw, ch) = (f64::from(cell.width), f64::from(cell.height));
        // Bound allocations even for corrupt PTY geometry. Apply one scale to both axes.
        let (max_w, max_h) = if backend == Backend::Ansi {
            (
                f64::from(cols.min(1024)) * cw,
                f64::from(rows.min(512)) * ch,
            )
        } else {
            (
                (f64::from(cols) * cw).min(4096.0),
                (f64::from(rows) * ch).min(4096.0),
            )
        };
        let scale = (max_w / width).min(max_h / height);
        let fit = |length: f64, unit: f64| {
            let pixels = length * scale;
            if backend == Backend::Sixel {
                pixels.round().max(1.0) as u32
            } else {
                (pixels / unit).round().max(1.0) as u32 * unit as u32
            }
        };
        let pixel_width = fit(width, cw);
        let pixel_height = fit(height, ch);
        let used_cols = pixel_width.div_ceil(cell.width) as u16;
        let used_rows = pixel_height.div_ceil(cell.height) as u16;
        let extent = 1.0 / self.zoom;
        Layout {
            cols: used_cols,
            rows: used_rows,
            column: cols.saturating_sub(used_cols) / 2,
            row: 1 + rows.saturating_sub(used_rows) / 2,
            pixel_width,
            pixel_height,
            cell,
            extent,
            left: self.center_x - extent / 2.0,
            top: self.center_y - extent / 2.0,
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub(crate) struct Layout {
    pub(crate) cols: u16,
    pub(crate) rows: u16,
    column: u16,
    row: u16,
    pixel_width: u32,
    pixel_height: u32,
    cell: Cell,
    extent: f64,
    left: f64,
    top: f64,
}

struct Raster<'a> {
    width: u32,
    height: u32,
    rgba: &'a [u8],
}

impl<'a> Raster<'a> {
    fn new(width: u32, height: u32, rgba: &'a [u8]) -> Option<Self> {
        let bytes = (width as usize)
            .checked_mul(height as usize)?
            .checked_mul(4)?;
        (bytes > 0 && rgba.len() == bytes).then_some(Self {
            width,
            height,
            rgba,
        })
    }
}

impl Layout {
    pub(crate) fn point(self, column: u16, row: u16) -> Option<(i32, i32)> {
        self.pointer(column, row, false, false)
    }

    pub(crate) fn pointer(
        self,
        column: u16,
        row: u16,
        pixels: bool,
        captured: bool,
    ) -> Option<(i32, i32)> {
        // SGR-Pixels reports a single pixel, normal SGR a cell. Intersect
        // that interval with the painted area, including partial Sixel cells.
        let axis = |value: u16, origin: u16, cell: u32, length: u32| {
            let unit = if pixels { 1 } else { cell };
            let start = i64::from(value) * i64::from(unit) - i64::from(origin) * i64::from(cell);
            let end = start + i64::from(unit);
            let limit = i64::from(length);
            if !captured && (start >= limit || end <= 0) {
                return None;
            }
            Some((start.clamp(0, limit) + end.clamp(0, limit)) as f64 / (2.0 * f64::from(length)))
        };
        let (x, y) = self.source(
            axis(column, self.column, self.cell.width, self.pixel_width)?,
            axis(row, self.row, self.cell.height, self.pixel_height)?,
        );
        Some(((x * 65535.0).round() as i32, (y * 65535.0).round() as i32))
    }

    fn source(self, x: f64, y: f64) -> (f64, f64) {
        let x = self.left + x * self.extent;
        let y = self.top + y * self.extent;
        (x.clamp(0.0, 1.0), y.clamp(0.0, 1.0))
    }

    fn rgb(self, frame: &Raster<'_>, column: f64, row: f64) -> [u8; 3] {
        let (x, y) = self.source(column / f64::from(self.cols), row / f64::from(self.rows));
        let x = (x * f64::from(frame.width)).floor() as u32;
        let y = (y * f64::from(frame.height)).floor() as u32;
        let index = (y.min(frame.height - 1) as usize * frame.width as usize
            + x.min(frame.width - 1) as usize)
            * 4;
        [
            frame.rgba[index],
            frame.rgba[index + 1],
            frame.rgba[index + 2],
        ]
    }
}

pub(crate) struct Renderer {
    backend: Backend,
    previous: Vec<String>,
    pub cell: Cell,
    layout: Option<Layout>,
    truecolor: bool,
}

impl Renderer {
    pub(crate) fn new(backend: Backend) -> Self {
        let truecolor = env::var("COLORTERM")
            .is_ok_and(|value| matches!(value.as_str(), "truecolor" | "24bit"))
            || env::var_os("WT_SESSION").is_some();
        Self {
            backend,
            previous: Vec::new(),
            cell: Cell::DEFAULT,
            layout: None,
            truecolor,
        }
    }

    pub(crate) fn draw(
        &mut self,
        frame: &PixelFrame,
        viewport: Viewport,
        cols: u16,
        rows: u16,
        out: &mut impl io::Write,
    ) -> io::Result<Option<Layout>> {
        self.draw_raster(
            Raster::new(frame.width, frame.height, &frame.rgba),
            viewport,
            cols,
            rows,
            out,
        )
    }

    fn draw_raster(
        &mut self,
        frame: Option<Raster<'_>>,
        viewport: Viewport,
        cols: u16,
        rows: u16,
        out: &mut impl io::Write,
    ) -> io::Result<Option<Layout>> {
        let Some(frame) = frame else { return Ok(None) };
        if cols < 2 || rows < 4 {
            return Ok(None);
        }
        let layout = viewport.fit(
            (frame.width, frame.height),
            (cols, rows - 3),
            self.cell,
            self.backend,
        );
        if self.layout.is_some_and(|old| old != layout) {
            self.clear(out)?;
        }
        self.layout = Some(layout);
        match self.backend {
            Backend::Ansi => {
                let lines = ansi(&frame, layout, self.truecolor);
                for (row, line) in lines.iter().enumerate() {
                    if self.previous.get(row) != Some(line) {
                        write!(
                            out,
                            "\x1b[{};{}H{}",
                            row + usize::from(layout.row) + 1,
                            layout.column + 1,
                            line
                        )?;
                    }
                }
                self.previous = lines;
            }
            Backend::Kitty => kitty(&frame, layout, out)?,
            Backend::Sixel => sixel::draw(&frame, layout, out)?,
        }
        Ok(Some(layout))
    }

    pub(crate) fn clear(&mut self, out: &mut impl io::Write) -> io::Result<()> {
        if self.backend == Backend::Kitty {
            out.write_all(b"\x1b_Ga=d,d=i,i=9284,q=2;\x1b\\")?;
        }
        out.write_all(b"\x1b[2J")?;
        self.previous.clear();
        self.layout = None;
        Ok(())
    }
}

pub(crate) fn bridge_image(
    frame: &PixelFrame,
    viewport: Viewport,
    cols: u16,
    rows: u16,
) -> Option<(Vec<String>, Layout)> {
    let frame = Raster::new(frame.width, frame.height, &frame.rgba)?;
    let layout = viewport.layout(
        frame.width,
        frame.height,
        cols.clamp(1, 100),
        rows.clamp(1, 30),
    );
    Some((ansi(&frame, layout, true), layout))
}

fn ansi(frame: &Raster<'_>, layout: Layout, truecolor: bool) -> Vec<String> {
    (0..layout.rows)
        .map(|y| {
            let mut row = String::with_capacity(usize::from(layout.cols) * 24);
            let mut foreground = None;
            let mut background = None;
            for x in 0..layout.cols {
                let top = layout.rgb(frame, f64::from(x) + 0.5, f64::from(y) + 0.25);
                let bottom = layout.rgb(frame, f64::from(x) + 0.5, f64::from(y) + 0.75);
                set_color(&mut row, top, &mut foreground, 38, truecolor);
                set_color(&mut row, bottom, &mut background, 48, truecolor);
                row.push('▀');
            }
            row.push_str("\x1b[0m");
            row
        })
        .collect()
}

fn set_color(
    out: &mut String,
    rgb: [u8; 3],
    last: &mut Option<[u8; 3]>,
    mode: u8,
    truecolor: bool,
) {
    let color = if truecolor {
        rgb
    } else {
        rgb.map(|channel| ((u16::from(channel) * 5 + 127) / 255) as u8)
    };
    if *last == Some(color) {
        return;
    }
    let [r, g, b] = color;
    if truecolor {
        let _ = write!(out, "\x1b[{mode};2;{r};{g};{b}m");
    } else {
        let index = 16 + r * 36 + g * 6 + b;
        let _ = write!(out, "\x1b[{mode};5;{index}m");
    }
    *last = Some(color);
}

fn image(frame: &Raster<'_>, layout: Layout) -> Vec<u8> {
    let (width, height) = (layout.pixel_width, layout.pixel_height);
    // Precompute the crop/scale map once per axis instead of per pixel.
    let sample = |i: u32, length: u32, offset: f64, src: u32| {
        let fraction = (f64::from(i) + 0.5) / f64::from(length);
        (((offset + fraction * layout.extent) * f64::from(src)) as u32).min(src - 1) as usize
    };
    let xs: Vec<_> = (0..width)
        .map(|x| 4 * sample(x, width, layout.left, frame.width))
        .collect();
    let mut rgb = Vec::with_capacity((width * height * 3) as usize);
    for y in 0..height {
        let line = sample(y, height, layout.top, frame.height) * frame.width as usize * 4;
        for &x in &xs {
            rgb.extend_from_slice(&frame.rgba[line + x..line + x + 3]);
        }
    }
    rgb
}

fn kitty(frame: &Raster<'_>, layout: Layout, out: &mut impl io::Write) -> io::Result<()> {
    let (width, height) = (layout.pixel_width, layout.pixel_height);
    let pixels = image(frame, layout);
    let mut png = Vec::new();
    let mut encoder = png::Encoder::new(&mut png, width, height);
    encoder.set_color(png::ColorType::Rgb);
    encoder.set_depth(png::BitDepth::Eight);
    encoder.set_compression(png::Compression::Fast);
    encoder.write_header()?.write_image_data(&pixels)?;
    let encoded = STANDARD.encode(png);
    let chunks = encoded.as_bytes().chunks(4096);
    let count = chunks.len();
    write!(
        out,
        "\x1b_Ga=d,d=i,i=9284,q=2;\x1b\\\x1b[{};{}H",
        layout.row + 1,
        layout.column + 1
    )?;
    for (index, chunk) in chunks.enumerate() {
        let more = u8::from(index + 1 < count);
        if index == 0 {
            write!(
                out,
                "\x1b_Ga=T,f=100,i=9284,C=1,q=2,c={},r={},m={more};",
                layout.cols, layout.rows
            )?;
        } else {
            write!(out, "\x1b_Gm={more};")?;
        }
        out.write_all(chunk)?;
        out.write_all(b"\x1b\\")?;
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn fits_real_cell_pixels_and_centers_both_axes() {
        let view = Viewport::default();
        for backend in [Backend::Ansi, Backend::Kitty, Backend::Sixel] {
            let standard = view.fit((1920, 1080), (120, 27), Cell::DEFAULT, backend);
            assert_eq!((standard.pixel_width, standard.pixel_height), (960, 540));
            assert_eq!((standard.column, standard.row), (12, 1));
            assert_eq!(standard.point(11, 2), None);
            assert_eq!(standard.point(108, 2), None);
            assert_eq!(standard.point(50, 28), None);
            assert_eq!(standard.point(50, 0), None);
            let large = view.fit((1920, 1080), (240, 54), Cell::DEFAULT, backend);
            assert_eq!((large.cols, large.rows), (192, 54));
            assert_eq!((large.pixel_width, large.pixel_height), (1920, 1080));
            let tall = view.fit((1600, 900), (160, 80), Cell::DEFAULT, backend);
            assert_eq!((tall.column, tall.row), (0, 18));
            assert_eq!((tall.pixel_width, tall.pixel_height), (1600, 900));
            assert_eq!(tall.point(40, 17), None);
        }
        let custom = view.fit(
            (1920, 1080),
            (141, 47),
            Cell {
                width: 9,
                height: 17,
            },
            Backend::Sixel,
        );
        assert_eq!((custom.pixel_width, custom.pixel_height), (1269, 714));
        assert_eq!(custom.row, 3);
        let portrait = view.fit((900, 1600), (150, 40), Cell::DEFAULT, Backend::Sixel);
        assert_eq!((portrait.pixel_width, portrait.pixel_height), (450, 800));
        assert_eq!(portrait.column, 52);
    }

    #[test]
    fn pixel_and_cell_input_follow_crop_pan_and_partial_sixel_cells() {
        let mut view = Viewport::default();
        view.zoom(2.0);
        view.pan(1.0, 0.0);
        let layout = view.fit((1920, 1080), (120, 27), Cell::DEFAULT, Backend::Sixel);
        assert_eq!(layout.pointer(119, 20, true, false), None);
        assert_eq!(layout.pointer(120, 19, true, false), None);
        assert_eq!(layout.pointer(1080, 400, true, false), None);
        assert_eq!(layout.pointer(120, 560, true, false), None);
        let (x, y) = layout.pointer(600, 290, true, false).unwrap();
        assert!(x.abs_diff(49151) < 20 && y.abs_diff(32768) < 32);
        let (x, y) = layout.point(60, 14).unwrap();
        assert!(x.abs_diff(49151) < 200 && y.abs_diff(32768) <= 1);
        let narrow = Viewport::default().fit((9, 16), (120, 27), Cell::DEFAULT, Backend::Sixel);
        assert_eq!(narrow.pixel_width, 304);
        let right = (narrow.column * 10) + 304;
        assert!(narrow.pointer(right - 1, 25, true, false).is_some());
        assert!(narrow.pointer(right, 25, true, false).is_none());
        assert!(narrow.point(narrow.column + 30, 1).unwrap().0 > 65000);
    }

    #[test]
    fn drag_release_stays_in_bounds_and_wheel_targets_the_pointer() {
        use crate::input::Mouse;
        use crossterm::event::{MouseButton, MouseEvent, MouseEventKind::*};
        let layout =
            Viewport::default().fit((1920, 1080), (120, 27), Cell::DEFAULT, Backend::Sixel);
        let mut mouse = Mouse::default();
        let event = |kind, column| MouseEvent {
            kind,
            column,
            row: 14,
            modifiers: crossterm::event::KeyModifiers::NONE,
        };
        let left = MouseButton::Left;
        assert!(
            mouse
                .actions(layout, event(Down(left), 1), false)
                .is_empty()
        );
        assert!(
            mouse
                .actions(layout, event(Drag(left), 60), false)
                .is_empty()
        );
        let pressed = mouse.actions(layout, event(Down(left), 60), false);
        assert!(pressed[0].down && pressed[0].code == 1);
        let released = mouse.actions(layout, event(Up(left), 119), false);
        assert!(!released[0].down && released[0].x == 65535);
        assert!(mouse.actions(layout, event(Up(left), 60), false).is_empty());
        let wheel = mouse.actions(layout, event(ScrollDown, 60), false);
        assert_eq!(wheel.len(), 2);
        assert_eq!((wheel[0].x, wheel[0].y), layout.point(60, 14).unwrap());
        assert_eq!((wheel[1].x, wheel[1].y), (0, -120));
    }

    #[test]
    fn renderers_honor_margins_and_clear_stale_images_on_resize() -> io::Result<()> {
        for (backend, prefix) in [
            (Backend::Ansi, "\x1b[2;3H\x1b["),
            (Backend::Kitty, "\x1b[2;3H\x1b_Ga=T"),
            (Backend::Sixel, "\x1b[2;3H\x1bP0;0;0q\"1;1;160;90"),
        ] {
            let mut r = Renderer::new(backend);
            r.cell = Cell {
                width: 10,
                height: 18,
            };
            let mut bytes = Vec::new();
            let data = [
                0, 0, 0, 255, 255, 255, 255, 255, 255, 0, 0, 255, 0, 0, 255, 255,
            ]
            .repeat(36);
            for cols in [20, 12] {
                r.draw_raster(
                    Raster::new(16, 9, &data),
                    Viewport::default(),
                    cols,
                    8,
                    &mut bytes,
                )?;
                let out = std::str::from_utf8(&bytes).unwrap();
                if cols == 20 {
                    assert!(out.contains(prefix), "{backend:?}");
                    if backend == Backend::Sixel {
                        assert!(out.contains(";2;100;100;100") && out.contains(";2;0;0;0"));
                        assert!(out.ends_with("$\x1b\\"));
                    }
                } else {
                    assert!(out.contains("\x1b[2J"));
                }
                bytes.clear();
            }
        }
        Ok(())
    }

    #[test]
    fn terminal_backends_skip_empty_and_truncated_frames() -> io::Result<()> {
        for backend in [Backend::Ansi, Backend::Kitty, Backend::Sixel] {
            let mut renderer = Renderer::new(backend);
            let mut output = Vec::new();
            for (width, height, data) in [
                (0, 0, &[][..]),
                (0, 100, &[]),
                (100, 0, &[]),
                (1, 1, &[0; 3]),
            ] {
                let result = renderer.draw_raster(
                    Raster::new(width, height, data),
                    Viewport::default(),
                    80,
                    24,
                    &mut output,
                )?;
                assert!(result.is_none());
            }
            assert!(output.is_empty());
        }
        Ok(())
    }

    #[test]
    fn zoom_and_pan_map_to_the_same_source_pixel() {
        let mut viewport = Viewport::default();
        let original = viewport.layout(1920, 1080, 100, 30);
        let initial = original.point(50, 15).expect("interior point");
        viewport.zoom(2.0);
        let zoomed = viewport.layout(1920, 1080, 100, 30);
        let center = zoomed.point(50, 15).expect("interior point");
        assert!((initial.0 - center.0).abs() < 350);
        viewport.pan(10.0, 0.0);
        let right = viewport.layout(1920, 1080, 100, 30);
        assert!(right.point(50, 15).expect("panned point").0 > 48_000);
        assert_eq!(right.point(50, 0), None);
    }
}
