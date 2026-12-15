//! Local-only clipboard bridge. No viewer RPC accepts host paths or a writer
//! ticket. Flutter performs native image conversion on a worker isolate.
use std::{
    ptr, slice,
    sync::atomic::{AtomicU64, Ordering},
};

use nexdesk_platform::{Clipboard, ClipboardFormat, InputError};

use crate::ffi_guard;

const PNG: i32 = 2;
const FILES: i32 = 3;
const MAX_PNG: usize = 8 * 1024 * 1024;
const MAX_LIST: usize = 128 * 1024;
const UNAVAILABLE: i32 = -1;
const CHANGED: i32 = -2;
const LIMIT: i32 = -3;
const INVALID: i32 = -4;

// The clipboard is global across all viewer windows. Revoke stale decodes
// without sharing Dart-managed memory or holding a lock over the OS call.
static WRITER: AtomicU64 = AtomicU64::new(0);

fn error(e: InputError) -> i32 {
    match e {
        InputError::Rejected => LIMIT,
        _ => UNAVAILABLE,
    }
}

fn check(sequence: u64) -> Result<(), i32> {
    if sequence == 0 || Clipboard::sequence() != Some(sequence) {
        Err(CHANGED)
    } else {
        Ok(())
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn nexdesk_clipboard_sequence() -> u64 {
    ffi_guard(0, || Clipboard::sequence().unwrap_or_default())
}

#[unsafe(no_mangle)]
pub extern "C" fn nexdesk_clipboard_format(sequence: u64) -> i32 {
    ffi_guard(UNAVAILABLE, || {
        let read = || {
            check(sequence)?;
            let kind = Clipboard::open().map_err(error)?.format().map_err(error)?;
            check(sequence)?;
            Ok(match kind {
                ClipboardFormat::Text => 1,
                ClipboardFormat::Png => PNG,
                ClipboardFormat::Files => FILES,
                ClipboardFormat::Other => 4,
            })
        };
        read().unwrap_or_else(|status| status)
    })
}

fn read_media(sequence: u64, format: i32) -> Result<Vec<u8>, i32> {
    check(sequence)?;
    let mut board = Clipboard::open().map_err(error)?;
    let bytes = match (format, board.format().map_err(error)?) {
        (PNG, ClipboardFormat::Png) => board.read_png().map_err(error)?,
        (FILES, ClipboardFormat::Files) => {
            let paths = board.read_files().map_err(error)?;
            if paths.is_empty() || paths.len() > 32 {
                return Err(LIMIT);
            }
            if paths
                .iter()
                .any(|p| !p.is_absolute() || p.parent().is_none() || p.to_str().is_none())
            {
                return Err(INVALID);
            }
            serde_json::to_vec(&paths).map_err(|_| INVALID)?
        }
        _ => return Err(CHANGED),
    };
    check(sequence)?;
    Ok(bytes)
}

/// # Safety
/// The caller supplies a writable buffer of at least capacity bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn nexdesk_clipboard_read(
    sequence: u64,
    format: i32,
    output: *mut u8,
    capacity: usize,
) -> i32 {
    ffi_guard(UNAVAILABLE, || {
        if output.is_null() || !matches!(format, PNG | FILES) {
            return INVALID;
        }
        let bytes = match read_media(sequence, format) {
            Ok(bytes) => bytes,
            Err(code) => return code,
        };
        if bytes.len() > capacity.min(if format == PNG { MAX_PNG } else { MAX_LIST }) {
            return LIMIT;
        }
        // SAFETY: the owned source is independent of the caller's checked buffer.
        unsafe { ptr::copy_nonoverlapping(bytes.as_ptr(), output, bytes.len()) };
        bytes.len() as i32
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn nexdesk_clipboard_writer() -> u64 {
    WRITER.fetch_add(1, Ordering::AcqRel).wrapping_add(1)
}

#[unsafe(no_mangle)]
pub extern "C" fn nexdesk_clipboard_cancel(ticket: u64) {
    let _ = WRITER.compare_exchange(
        ticket,
        ticket.wrapping_add(1),
        Ordering::AcqRel,
        Ordering::Acquire,
    );
}

/// # Safety
/// data points to length readable bytes and remains valid for this call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn nexdesk_clipboard_write_png(
    sequence: u64,
    ticket: u64,
    data: *const u8,
    length: usize,
) -> i32 {
    ffi_guard(UNAVAILABLE, || {
        if data.is_null() || length == 0 || length > MAX_PNG {
            return INVALID;
        }
        let current = || ticket != 0 && WRITER.load(Ordering::Acquire) == ticket;
        if !current() || check(sequence).is_err() {
            return CHANGED;
        }
        // SAFETY: non-null bounded input owned by caller for this call.
        let png = unsafe { slice::from_raw_parts(data, length) };
        if !Clipboard::valid_png(png) {
            return INVALID;
        }
        let result = Clipboard::open()
            .and_then(|mut board| board.write_png_if_unchanged(Some(sequence), png, current));
        match result {
            Ok(true) => 1,
            Ok(false) => CHANGED,
            Err(e) => error(e),
        }
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn old_window_cannot_cancel_a_new_writer_and_stale_data_is_never_used() {
        let first = nexdesk_clipboard_writer();
        let second = nexdesk_clipboard_writer();
        nexdesk_clipboard_cancel(first);
        assert_eq!(WRITER.load(Ordering::Acquire), second);
        nexdesk_clipboard_cancel(second);
        assert_ne!(WRITER.load(Ordering::Acquire), second);
        let bytes = [0u8; 4];
        // SAFETY: the input is a live array of the specified length.
        assert_eq!(
            unsafe { nexdesk_clipboard_write_png(1, second, bytes.as_ptr(), bytes.len()) },
            CHANGED
        );
        assert_eq!(nexdesk_clipboard_format(0), CHANGED);
        assert_eq!(read_media(0, FILES), Err(CHANGED));
    }
}
