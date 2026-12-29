use std::{fmt::Write as _, io};

use super::{Layout, Raster, image};

#[derive(Default, Clone, Copy)]
struct Color {
    sum: [u32; 3],
    count: u32,
}

// Keep 46 neutral levels for text, shadows and dark themes. Use the mean
// of the actual pixels in each bucket instead of fixed RGB cube corners.
fn index(rgb: &[u8]) -> (Vec<u8>, [Color; 256]) {
    let mut palette = [Color::default(); 256];
    let mut indices = Vec::with_capacity(rgb.len() / 3);
    for pixel in rgb.chunks_exact(3) {
        let (r, g, b) = (pixel[0], pixel[1], pixel[2]);
        let bin = |v: u8, n: u16| ((u16::from(v) * n) >> 8) as u8;
        let i = if r.max(g).max(b) - r.min(g).min(b) <= 6 {
            210 + bin(g, 46)
        } else {
            (bin(r, 6) * 7 + bin(g, 7)) * 5 + bin(b, 5)
        };
        let color = &mut palette[usize::from(i)];
        color.count += 1;
        for (sum, &channel) in color.sum.iter_mut().zip(pixel) {
            *sum += u32::from(channel);
        }
        indices.push(i);
    }
    (indices, palette)
}

fn repeat(data: &mut String, count: usize, mask: u8) {
    let ch = char::from(63 + mask);
    if count >= 4 {
        let _ = write!(data, "!{count}{ch}");
    } else {
        data.extend(std::iter::repeat_n(ch, count));
    }
}

pub(super) fn draw(frame: &Raster<'_>, layout: Layout, out: &mut impl io::Write) -> io::Result<()> {
    let (width, height) = (layout.pixel_width as usize, layout.pixel_height);
    let (indexed, palette) = index(&image(frame, layout));
    let mut data = format!(
        "\x1b[{};{}H\x1bP0;0;0q\"1;1;{width};{height}",
        layout.row + 1,
        layout.column + 1
    );
    for (i, color) in palette.iter().enumerate() {
        if color.count == 0 {
            continue;
        }
        let [r, g, b] = color.sum.map(|sum| {
            (u64::from(sum) * 100 + u64::from(color.count) * 127) / (u64::from(color.count) * 255)
        });
        let _ = write!(data, "#{i};2;{r};{g};{b}");
    }

    // One sparse row per color. Only visit populated columns, even for very wide desktops.
    let mut rows: [Vec<(usize, u8)>; 256] = std::array::from_fn(|_| Vec::new());
    for (band, pixels) in indexed.chunks(width * 6).enumerate() {
        if band > 0 {
            data.push('-');
        }
        for x in 0..width {
            for (bit, &color) in pixels[x..].iter().step_by(width).enumerate() {
                let row = &mut rows[usize::from(color)];
                if let Some((last, mask)) = row.last_mut()
                    && *last == x
                {
                    *mask |= 1 << bit;
                } else {
                    row.push((x, 1 << bit));
                }
            }
        }
        for (i, row) in rows.iter_mut().enumerate() {
            if row.is_empty() {
                continue;
            }
            let _ = write!(data, "#{i}");
            let mut column = 0;
            for run in row.chunk_by(|a, b| a.1 == b.1 && b.0 == a.0 + 1) {
                repeat(&mut data, run[0].0 - column, 0);
                repeat(&mut data, run.len(), run[0].1);
                column = run[0].0 + run.len();
            }
            data.push('$');
            row.clear();
        }
    }
    data.push_str("\x1b\\");
    out.write_all(data.as_bytes())
}
