use super::{Clipboard, ClipboardFormat, InputError, png};
use std::{ffi::c_void, ptr::NonNull};

unsafe extern "C" {
    fn nexdesk_os_clipboard_format() -> i32;
    fn nexdesk_os_clipboard_read_png(out: *mut u8, capacity: usize, pixels: u64) -> usize;
    fn nexdesk_os_clipboard_prepare(data: *const u8, len: usize, pixels: u64) -> *mut c_void;
    #[cfg(windows)]
    fn nexdesk_os_clipboard_acquire(image: *mut c_void) -> bool;
    fn nexdesk_os_clipboard_publish(image: *mut c_void, expected: u64) -> i32;
    fn nexdesk_os_clipboard_free(image: *mut c_void);
}

pub(super) fn format() -> Result<ClipboardFormat, InputError> {
    // SAFETY: Only queries the types advertised by the system clipboard.
    match unsafe { nexdesk_os_clipboard_format() } {
        1 => Ok(ClipboardFormat::Text),
        2 => Ok(ClipboardFormat::Png),
        3 => Ok(ClipboardFormat::Files),
        4 => Ok(ClipboardFormat::Other),
        _ => Err(InputError::Unavailable),
    }
}

pub(super) fn read_png() -> Result<Vec<u8>, InputError> {
    let mut bytes = vec![0; png::MAX_BYTES];
    // SAFETY: The bridge writes at most capacity bytes without retaining out.
    let size =
        unsafe { nexdesk_os_clipboard_read_png(bytes.as_mut_ptr(), bytes.len(), png::MAX_PIXELS) };
    if size == 0 {
        return Err(InputError::Unavailable);
    }
    let data = bytes.get(..size).ok_or(InputError::Rejected)?;
    let length = png::length(data).ok_or(InputError::Rejected)?;
    if !cfg!(windows) && length != size {
        return Err(InputError::Rejected);
    }
    bytes.truncate(length);
    bytes.shrink_to_fit();
    Ok(bytes)
}

struct Image(NonNull<c_void>);

impl Drop for Image {
    fn drop(&mut self) {
        // SAFETY: Each prepared native object is released exactly once.
        unsafe { nexdesk_os_clipboard_free(self.0.as_ptr()) };
    }
}

impl Image {
    fn prepare(data: &[u8]) -> Result<Self, InputError> {
        if !Clipboard::valid_png(data) {
            return Err(InputError::Rejected);
        }
        // SAFETY: The bridge decodes the checked slice synchronously and owns
        // both the original bytes and the native bitmap it returns.
        let ptr =
            unsafe { nexdesk_os_clipboard_prepare(data.as_ptr(), data.len(), png::MAX_PIXELS) };
        NonNull::new(ptr).map(Self).ok_or(InputError::Rejected)
    }
}

pub(super) fn write_png(
    expected: Option<u64>,
    data: &[u8],
    still_active: impl FnOnce() -> bool,
) -> Result<bool, InputError> {
    let Some(expected) = expected else {
        return Ok(false);
    };
    // Decode and stage both representations before changing ownership.
    let image = Image::prepare(data)?;
    // SAFETY: The prepared image owns the writer until it drops on this thread.
    #[cfg(windows)]
    let acquired = unsafe { nexdesk_os_clipboard_acquire(image.0.as_ptr()) };
    if !still_active() {
        return Ok(false);
    }
    #[cfg(windows)]
    if !acquired {
        return Err(InputError::Unavailable);
    }
    // SAFETY: The image remains live for the call. The bridge checks the
    // generation immediately before clearing, under OpenClipboard on Windows.
    match unsafe { nexdesk_os_clipboard_publish(image.0.as_ptr(), expected) } {
        1 => Ok(true),
        0 => Ok(false),
        _ => Err(InputError::Unavailable),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn cancelled_and_invalid_images_never_publish() -> Result<(), InputError> {
        assert!(Image::prepare(&[]).is_err());
        // A matching CRC alone cannot establish that IDAT decompresses.
        let mut corrupt = png::RED.to_vec();
        corrupt[41..54].fill(0);
        corrupt[54..58].copy_from_slice(&[66, 247, 78, 250]);
        assert!(Image::prepare(&corrupt).is_err());
        assert!(!write_png(None, png::RED, || true)?);
        // Exercise the real platform decoder without changing the clipboard.
        assert!(!write_png(Some(1), png::RED, || false)?);
        Ok(())
    }

    #[cfg(windows)]
    #[test]
    fn bitmap_screenshots_are_bounded_and_round_trip_through_wic() -> Result<(), InputError> {
        unsafe extern "C" {
            fn nexdesk_os_clipboard_encode_dib(
                data: *const u8,
                length: usize,
                out: *mut u8,
                capacity: usize,
                limit: u64,
            ) -> usize;
        }
        let mut out = [0u8; 4096];
        for (bits, height) in [(24u16, 2i32), (32, -2)] {
            // BITMAPINFOHEADER, one four-byte aligned pixel on each row.
            let mut dib = [0u8; 48];
            dib[..4].copy_from_slice(&40u32.to_le_bytes());
            dib[4..8].copy_from_slice(&1u32.to_le_bytes());
            dib[8..12].copy_from_slice(&height.to_le_bytes());
            dib[12..14].copy_from_slice(&1u16.to_le_bytes());
            dib[14..16].copy_from_slice(&bits.to_le_bytes());
            dib[40..].copy_from_slice(&[0, 0, 255, 0, 255, 0, 0, 0]);
            let mut encode = |input: &[u8], limit| {
                // SAFETY: The native function borrows the input and output
                // slices for this call only, within their respective lengths.
                unsafe {
                    nexdesk_os_clipboard_encode_dib(
                        input.as_ptr(),
                        input.len(),
                        out.as_mut_ptr(),
                        out.len(),
                        limit,
                    )
                }
            };
            assert_eq!(encode(&dib[..47], 2), 0);
            assert!(encode(&dib, 1) > 4096);
            let len = encode(&dib, 2);
            let data = out.get(..len).ok_or(InputError::Rejected)?;
            assert!(Clipboard::valid_png(data));
            Image::prepare(data)?;
        }
        Ok(())
    }
}
