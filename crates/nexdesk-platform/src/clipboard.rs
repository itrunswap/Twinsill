use crate::InputError;
use std::path::PathBuf;

#[cfg(any(windows, target_os = "macos"))]
#[allow(unsafe_code)]
mod media;
mod png;

#[derive(Debug, Copy, Clone, Eq, PartialEq, serde::Serialize, serde::Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ClipboardFormat {
    Text,
    Png,
    Files,
    Other,
}

fn file_paths(paths: Vec<PathBuf>) -> Result<Vec<PathBuf>, InputError> {
    if paths.len() > 32 {
        return Err(InputError::Rejected);
    }
    if paths.is_empty() || paths.iter().any(|path| !path.is_absolute()) {
        return Err(InputError::Unavailable);
    }
    Ok(paths)
}

pub struct Clipboard(arboard::Clipboard);

impl Clipboard {
    pub fn media_supported() -> bool {
        cfg!(any(windows, target_os = "macos"))
    }

    /// Inspect the offered types without asking the owner to render an image
    /// or exposing file names. Text-only backends use read() to probe content.
    pub fn format(&mut self) -> Result<ClipboardFormat, InputError> {
        #[cfg(any(windows, target_os = "macos"))]
        return media::format();
        #[cfg(not(any(windows, target_os = "macos")))]
        Ok(ClipboardFormat::Text)
    }

    pub fn read_files(&mut self) -> Result<Vec<PathBuf>, InputError> {
        if !Self::media_supported() {
            return Err(InputError::Unsupported);
        }
        let paths = self
            .0
            .get()
            .file_list()
            .map_err(|_| InputError::Unavailable)?;
        file_paths(paths)
    }

    /// Validate the PNG container before the native image decoder sees it.
    pub fn valid_png(data: &[u8]) -> bool {
        png::length(data) == Some(data.len())
    }

    pub fn read_png(&mut self) -> Result<Vec<u8>, InputError> {
        #[cfg(any(windows, target_os = "macos"))]
        return media::read_png();
        #[cfg(not(any(windows, target_os = "macos")))]
        Err(InputError::Unsupported)
    }

    pub fn write_png_if_unchanged(
        &mut self,
        expected: Option<u64>,
        png: &[u8],
        still_active: impl FnOnce() -> bool,
    ) -> Result<bool, InputError> {
        #[cfg(any(windows, target_os = "macos"))]
        return media::write_png(expected, png, still_active);
        #[cfg(not(any(windows, target_os = "macos")))]
        {
            let _ = (expected, png, still_active);
            Err(InputError::Unsupported)
        }
    }

    /// A native generation avoids rereading the owner's clipboard on every
    /// polling tick. A generation that cannot be obtained is never cached.
    pub fn sequence() -> Option<u64> {
        sequence()
    }

    pub fn open() -> Result<Self, InputError> {
        arboard::Clipboard::new()
            .map(Self)
            .map_err(|_| InputError::Unavailable)
    }

    pub fn read(&mut self) -> Result<String, InputError> {
        match self.0.get_text() {
            Ok(value) => Ok(value),
            Err(arboard::Error::ContentNotAvailable) => Ok(String::new()),
            Err(_) => Err(InputError::Unavailable),
        }
    }

    pub fn write(&mut self, text: String) -> Result<(), InputError> {
        if text.is_empty() {
            return Err(InputError::Rejected);
        }
        self.0.set_text(text).map_err(|_| InputError::Rejected)
    }

    /// Recheck the generation *after* obtaining the writer. In particular,
    /// arboard on Windows already holds OpenClipboard at this point.
    pub fn write_if_unchanged(
        &mut self,
        expected: Option<u64>,
        text: &str,
        still_active: impl FnOnce() -> bool,
    ) -> Result<bool, InputError> {
        if text.is_empty() {
            return Err(InputError::Rejected);
        }
        #[cfg(windows)]
        let windows_text = text.replace('\n', "\r\n");
        #[cfg(windows)]
        let text = windows_text.as_str();
        let writer = self.0.set();
        if expected != sequence() || !still_active() {
            return Ok(false);
        }
        writer.text(text).map_err(|_| InputError::Rejected)?;
        Ok(true)
    }
}

#[cfg(windows)]
#[allow(unsafe_code)]
fn sequence() -> Option<u64> {
    #[link(name = "user32")]
    unsafe extern "system" {
        fn GetClipboardSequenceNumber() -> u32;
    }
    // SAFETY: No parameters or borrowed memory. Zero indicates a failed read.
    let n = unsafe { GetClipboardSequenceNumber() };
    (n != 0).then_some(u64::from(n))
}

#[cfg(target_os = "macos")]
#[allow(unsafe_code)]
fn sequence() -> Option<u64> {
    use objc2::{
        msg_send,
        rc::{Retained, autoreleasepool},
        runtime::{AnyClass, AnyObject},
    };
    autoreleasepool(|_| {
        let class = AnyClass::get(c"NSPasteboard")?;
        // SAFETY: generalPasteboard returns a shared NSPasteboard object,
        // possibly nil in a non-GUI login context. changeCount returns NSInteger.
        let board: Option<Retained<AnyObject>> = unsafe { msg_send![class, generalPasteboard] };
        let board = board?;
        let count: isize = unsafe { msg_send![&*board, changeCount] };
        u64::try_from(count).ok()
    })
}

#[cfg(not(any(windows, target_os = "macos")))]
fn sequence() -> Option<u64> {
    None
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn file_lists_are_absolute_and_never_partially_accepted() -> Result<(), InputError> {
        let path = std::env::temp_dir().join("照片.png");
        assert_eq!(file_paths(vec![path.clone(); 32])?.len(), 32);
        assert!(matches!(
            file_paths(vec![path.clone(); 33]),
            Err(InputError::Rejected)
        ));
        assert!(file_paths(vec![path, PathBuf::from("relative.txt")]).is_err());
        assert!(file_paths(Vec::new()).is_err());
        Ok(())
    }
}
