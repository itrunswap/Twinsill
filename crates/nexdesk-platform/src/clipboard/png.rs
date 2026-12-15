pub(super) const MAX_BYTES: usize = 8 * 1024 * 1024;
pub(super) const MAX_PIXELS: u64 = 16 * 1024 * 1024;

// PNG checksums cover the chunk type and payload, excluding the length.
fn crc32(bytes: &[u8]) -> u32 {
    const TABLE: [u32; 256] = {
        let mut table = [0; 256];
        let mut index = 0;
        while index < 256 {
            let mut crc = index as u32;
            let mut bit = 0;
            while bit < 8 {
                crc = (crc >> 1) ^ if crc & 1 == 0 { 0 } else { 0xedb8_8320 };
                bit += 1;
            }
            table[index] = crc;
            index += 1;
        }
        table
    };
    !bytes.iter().fold(u32::MAX, |crc, &byte| {
        (crc >> 8) ^ TABLE[usize::from((crc as u8) ^ byte)]
    })
}

fn word(data: &[u8]) -> Option<u32> {
    Some(u32::from_be_bytes(*data.first_chunk()?))
}

fn valid_header(data: &[u8]) -> bool {
    let [w0, w1, w2, w3, h0, h1, h2, h3, depth, color, 0, 0, 0..=1] = *data else {
        return false;
    };
    let width = u32::from_be_bytes([w0, w1, w2, w3]);
    let height = u32::from_be_bytes([h0, h1, h2, h3]);
    let pixels = u64::from(width) * u64::from(height);
    (1..=MAX_PIXELS).contains(&pixels)
        && matches!(
            (color, depth),
            (0, 1 | 2 | 4 | 8 | 16) | (3, 1 | 2 | 4 | 8) | (2 | 4 | 6, 8 | 16)
        )
}

// Native decoders may silently substitute transparent pixels on corrupt
// input. PNG requires a zlib/DEFLATE stream without a preset dictionary.
fn valid_stream([method, flags, block]: [u8; 3]) -> bool {
    method & 15 == 8
        && method >> 4 <= 7
        && flags & 0x20 == 0
        && u16::from_be_bytes([method, flags]).is_multiple_of(31)
        && block & 0b110 != 0b110
}

/// The Windows global allocation can be longer than the actual PNG.
/// Only that reader may discard trailing bytes. Wire payloads must end at IEND.
pub(super) fn length(data: &[u8]) -> Option<usize> {
    if data.len() > MAX_BYTES {
        return None;
    }
    let mut rest = data.strip_prefix(b"\x89PNG\r\n\x1a\n")?;
    let mut color = None;
    let mut palette = false;
    let mut prefix = [0; 3];
    let mut image_bytes = 0usize;
    let mut ended = false;
    while !rest.is_empty() {
        let size = word(rest)? as usize;
        let (chunk, tail) = rest.get(4..)?.split_at_checked(size.checked_add(4)?)?;
        if word(tail)? != crc32(chunk) {
            return None;
        }
        rest = tail.get(4..)?;
        let (kind, payload) = chunk.split_at(4);
        match kind {
            b"IHDR" if color.is_none() && valid_header(payload) => color = Some(payload[9]),
            _ if color.is_none() => return None,
            b"PLTE"
                if !palette
                    && image_bytes == 0
                    && !matches!(color, Some(0 | 4))
                    && (3..=768).contains(&size)
                    && size.is_multiple_of(3) =>
            {
                palette = true
            }
            b"IDAT" if !ended && (color != Some(3) || palette) => {
                // The compressed header may straddle multiple IDAT chunks.
                let copy = size.min(prefix.len().saturating_sub(image_bytes));
                if copy > 0 {
                    prefix[image_bytes..image_bytes + copy].copy_from_slice(&payload[..copy]);
                }
                image_bytes += size;
            }
            b"IEND" if size == 0 && image_bytes >= 8 && valid_stream(prefix) => {
                return Some(data.len() - rest.len());
            }
            // Do not admit animations with an unbounded aggregate frame size.
            b"acTL" | b"fcTL" | b"fdAT" => return None,
            _ if kind[0].is_ascii_lowercase() && kind.iter().all(u8::is_ascii_alphabetic) => {
                ended |= image_bytes > 0;
            }
            _ => return None,
        }
    }
    None
}

#[cfg(test)]
pub(super) const RED: &[u8] = &[
    137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13, 73, 72, 68, 82, 0, 0, 0, 1, 0, 0, 0, 1, 8, 6, 0,
    0, 0, 31, 21, 196, 137, 0, 0, 0, 13, 73, 68, 65, 84, 120, 156, 99, 248, 207, 192, 240, 31, 0,
    5, 0, 1, 255, 137, 153, 61, 29, 0, 0, 0, 0, 73, 69, 78, 68, 174, 66, 96, 130,
];

#[cfg(test)]
mod tests {
    use super::super::Clipboard;
    use super::*;

    #[test]
    fn rejects_bad_checksums_truncated_empty_and_padded_wire_images() {
        assert!(Clipboard::valid_png(RED));
        for size in 0..RED.len() {
            assert!(!Clipboard::valid_png(&RED[..size]));
        }
        for index in 0..RED.len() {
            let mut damaged = RED.to_vec();
            damaged[index] ^= 1;
            assert!(!Clipboard::valid_png(&damaged));
        }
        let padded = [RED, &[0; 8]].concat();
        assert_eq!(length(&padded), Some(RED.len()));
        assert!(!Clipboard::valid_png(&padded));
        assert!(!Clipboard::valid_png(&[&RED[..33], &RED[58..]].concat()));
    }

    #[test]
    fn enforces_png_limits_before_decoding() {
        let mut data = RED.to_vec();
        for (width, height, valid) in [
            (4096u32, 4096u32, true),
            (4097, 4096, false),
            (u32::MAX, u32::MAX, false),
            (0, 1, false),
            (1, 0, false),
        ] {
            data[16..20].copy_from_slice(&width.to_be_bytes());
            data[20..24].copy_from_slice(&height.to_be_bytes());
            let crc = crc32(&data[12..29]);
            data[29..33].copy_from_slice(&crc.to_be_bytes());
            assert_eq!(Clipboard::valid_png(&data), valid);
        }
        let mut oversized = RED.to_vec();
        oversized.resize(MAX_BYTES + 1, 0);
        assert_eq!(length(&oversized), None);
    }
}
