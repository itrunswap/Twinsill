//! Per-session clipboard snapshots. Nothing is written until the last chunk
//! and a fresh check of the recipient's version and the live session.
use std::{
    hash::{BuildHasher, RandomState},
    path::PathBuf,
    sync::{Arc, Mutex},
    time::{Duration, Instant},
};

use nexdesk_files::{FileError, RelativePath, Root};
use nexdesk_platform::{Clipboard, ClipboardFormat, InputError};
use nexdesk_session::collaboration::{
    CLIPBOARD_LIMIT, CLIPBOARD_PNG_CHUNK, CLIPBOARD_PNG_LIMIT, Problem, Reply, Request, TEXT_LIMIT,
    decode_png_chunk, encode_png_chunk, valid_clipboard_text, valid_text,
};
use zeroize::Zeroizing;

// Serialize the final compare/write with other sessions in this agent.
static WRITER: Mutex<()> = Mutex::new(());
const CHUNK_TIMEOUT: Duration = Duration::from_secs(30);

pub(super) trait Pasteboard {
    fn sequence(&self) -> Option<u64>;
    fn format(&mut self) -> Result<ClipboardFormat, Problem>;
    fn read(&mut self) -> Result<String, Problem>;
    fn read_png(&mut self) -> Result<Vec<u8>, Problem>;
    fn read_files(&mut self) -> Result<Vec<PathBuf>, Problem>;
    fn write_png(
        &mut self,
        expected: Option<u64>,
        png: &[u8],
        active: &impl Fn() -> Result<(), Problem>,
    ) -> Result<(), Problem>;
    fn write(
        &mut self,
        expected: Option<u64>,
        text: &str,
        active: &impl Fn() -> Result<(), Problem>,
    ) -> Result<(), Problem>;
}

impl Pasteboard for Clipboard {
    fn sequence(&self) -> Option<u64> {
        Clipboard::sequence()
    }

    fn format(&mut self) -> Result<ClipboardFormat, Problem> {
        self.format().map_err(|_| Problem::Unavailable)
    }

    fn read(&mut self) -> Result<String, Problem> {
        self.read().map_err(|_| Problem::Unavailable)
    }

    fn read_png(&mut self) -> Result<Vec<u8>, Problem> {
        self.read_png().map_err(|error| match error {
            InputError::Unsupported => Problem::Unsupported,
            InputError::Rejected => Problem::ImageLimit,
            InputError::Unavailable => Problem::Unavailable,
        })
    }

    fn read_files(&mut self) -> Result<Vec<PathBuf>, Problem> {
        self.read_files().map_err(|error| match error {
            InputError::Rejected => Problem::ClipboardLimit,
            InputError::Unsupported => Problem::Unsupported,
            InputError::Unavailable => Problem::Unavailable,
        })
    }

    fn write_png(
        &mut self,
        expected: Option<u64>,
        png: &[u8],
        active: &impl Fn() -> Result<(), Problem>,
    ) -> Result<(), Problem> {
        if !self
            .write_png_if_unchanged(expected, png, || active().is_ok())
            .map_err(|error| match error {
                InputError::Rejected => Problem::Invalid,
                InputError::Unsupported => Problem::Unsupported,
                InputError::Unavailable => Problem::Unavailable,
            })?
        {
            active()?;
            return Err(Problem::Changed);
        }
        Ok(())
    }

    fn write(
        &mut self,
        expected: Option<u64>,
        text: &str,
        active: &impl Fn() -> Result<(), Problem>,
    ) -> Result<(), Problem> {
        if self
            .write_if_unchanged(expected, text, || active().is_ok())
            .map_err(|_| Problem::Unavailable)?
        {
            Ok(())
        } else {
            active()?;
            Err(Problem::Changed)
        }
    }
}

struct Snapshot {
    native: Option<u64>,
    version: u64,
    format: ClipboardFormat,
    size: i32,
    text: Zeroizing<String>,
    // A mixed image/text item stays an image for automatic and legacy reads.
    // Populate this cache only after the explicit text command for this version.
    alternate_text: Option<(Zeroizing<String>, Instant)>,
    png: Option<(Zeroizing<Vec<u8>>, Instant)>,
}

impl Snapshot {
    fn state(&self) -> Reply {
        Reply::ClipboardState {
            version: self.version,
            size: self.size,
        }
    }

    fn media_state(&self) -> Reply {
        Reply::ClipboardMediaState {
            version: self.version,
            format: self.format,
            size: self
                .png
                .as_ref()
                .map_or(self.size, |(png, _)| png.len() as i32),
        }
    }
}

struct Upload {
    version: u64,
    transfer: u64,
    format: ClipboardFormat,
    bytes: Zeroizing<Vec<u8>>,
    updated: Instant,
}

pub(super) struct ClipboardSession<C = Clipboard> {
    pub(super) quick: Option<Arc<crate::quick_files::QuickSession>>,
    board: C,
    file_root: Option<Arc<Root>>,
    snapshot: Snapshot,
    upload: Option<Upload>,
}

impl ClipboardSession {
    pub(super) fn open(file_root: Option<Arc<Root>>) -> Result<Self, Problem> {
        Ok(Self::new(
            Clipboard::open().map_err(|_| Problem::Unavailable)?,
            file_root,
        ))
    }
}

fn normalize(text: String) -> String {
    if text.contains('\r') {
        text.replace("\r\n", "\n").replace('\r', "\n")
    } else {
        text
    }
}

impl<C: Pasteboard> ClipboardSession<C> {
    fn new(board: C, file_root: Option<Arc<Root>>) -> Self {
        Self {
            board,
            quick: None,
            file_root,
            snapshot: Snapshot {
                native: None,
                version: 0,
                format: ClipboardFormat::Other,
                size: 0,
                text: Zeroizing::default(),
                alternate_text: None,
                png: None,
            },
            upload: None,
        }
    }

    fn refresh(&mut self) -> Result<(), Problem> {
        let native = self.board.sequence();
        if native.is_some() && self.snapshot.native == native {
            return Ok(());
        }
        // A copied file or image may also advertise a text representation.
        // Treat that representation as private even for legacy requests.
        let format = self.board.format()?;
        let raw = Zeroizing::new(if format == ClipboardFormat::Text {
            self.board.read()?
        } else {
            String::new()
        });
        if self.board.sequence() != native {
            return Err(Problem::Busy);
        }
        // 1 MiB of LF on the wire may occupy 2 MiB of CRLF on the host.
        let mut text = Zeroizing::new(if raw.len() <= 2 * CLIPBOARD_LIMIT {
            normalize(raw.to_string())
        } else {
            String::new()
        });
        let size = if raw.len() > 2 * CLIPBOARD_LIMIT || !valid_clipboard_text(&text) {
            text = Zeroizing::default();
            -1
        } else {
            text.len() as i32
        };
        // Backends without a generation counter compare the actual contents.
        if native.is_none()
            && self.snapshot.native.is_none()
            && self.snapshot.version != 0
            && self.snapshot.format == format
            && self.snapshot.size == size
            && self.snapshot.text == text
        {
            return Ok(());
        }
        self.upload = None;
        self.snapshot = Snapshot {
            native,
            // Keep the token opaque and exactly representable in JSON clients.
            version: 1 + (RandomState::new().hash_one(self.snapshot.version) >> 12),
            format,
            size,
            text,
            alternate_text: None,
            png: None,
        };
        Ok(())
    }

    fn check_version(&mut self, version: u64) -> Result<(), Problem> {
        if version == 0 || version != self.snapshot.version {
            return Err(Problem::Changed);
        }
        // A native version change alone invalidates this request. Only a
        // subsequent probe should have to inspect the user's new copy.
        if self.snapshot.native.is_some() {
            if self.board.sequence() != self.snapshot.native {
                self.upload = None;
                self.snapshot.png = None;
                self.snapshot.alternate_text = None;
                return Err(Problem::Changed);
            }
            return Ok(());
        }
        self.refresh()?;
        if version != self.snapshot.version {
            return Err(Problem::Changed);
        }
        Ok(())
    }

    pub(super) fn expire(&mut self) {
        if self
            .snapshot
            .alternate_text
            .as_ref()
            .is_some_and(|(_, updated)| updated.elapsed() >= CHUNK_TIMEOUT)
        {
            self.snapshot.alternate_text = None;
        }
        if self
            .upload
            .as_ref()
            .is_some_and(|upload| upload.updated.elapsed() >= CHUNK_TIMEOUT)
        {
            self.upload = None;
        }
        if self
            .snapshot
            .png
            .as_ref()
            .is_some_and(|(_, updated)| updated.elapsed() >= CHUNK_TIMEOUT)
        {
            self.snapshot.png = None;
        }
    }

    fn png(&mut self) -> Result<&[u8], Problem> {
        if self.snapshot.format != ClipboardFormat::Png || self.snapshot.native.is_none() {
            return Err(Problem::Unavailable);
        }
        if self.snapshot.png.is_none() {
            let bytes = Zeroizing::new(self.board.read_png()?);
            if bytes.len() > CLIPBOARD_PNG_LIMIT {
                return Err(Problem::ImageLimit);
            }
            if !Clipboard::valid_png(&bytes) {
                return Err(Problem::Invalid);
            }
            self.snapshot.png = Some((bytes, Instant::now()));
        }
        if self.board.sequence() != self.snapshot.native {
            self.snapshot.png = None;
            return Err(Problem::Changed);
        }
        let (png, updated) = self.snapshot.png.as_mut().ok_or(Problem::Unavailable)?;
        *updated = Instant::now();
        Ok(png)
    }

    fn probe_alternate_text(
        &mut self,
        version: u64,
        active: impl Fn() -> Result<(), Problem>,
    ) -> Result<Reply, Problem> {
        self.check_version(version)?;
        if self.snapshot.format != ClipboardFormat::Png || self.snapshot.native.is_none() {
            return Err(Problem::Denied);
        }
        let raw = Zeroizing::new(self.board.read()?);
        self.check_version(version)?;
        active()?;
        if raw.len() > 2 * CLIPBOARD_LIMIT {
            return Err(Problem::ClipboardLimit);
        }
        let text = Zeroizing::new(normalize(raw.to_string()));
        if !valid_clipboard_text(&text) {
            return Err(Problem::Invalid);
        }
        let size = text.len() as i32;
        self.snapshot.alternate_text = Some((text, Instant::now()));
        Ok(Reply::ClipboardState { version, size })
    }

    fn files(
        &mut self,
        version: u64,
        active: impl Fn() -> Result<(), Problem>,
    ) -> Result<Reply, Problem> {
        self.check_version(version)?;
        if self.quick.is_none() && self.file_root.is_none() {
            return Err(Problem::Denied);
        }
        if self.snapshot.format != ClipboardFormat::Files || self.snapshot.native.is_none() {
            return Err(Problem::Unavailable);
        }
        let paths = self.board.read_files()?;
        if paths.len() > RelativePath::MAX_CLIPBOARD_ITEMS {
            return Err(Problem::ClipboardLimit);
        }
        if let Some(q) = &self.quick {
            active()?;
            let (source, items) = q.offer(
                version,
                self.snapshot.native.ok_or(Problem::Changed)?,
                &paths,
            )?;
            self.check_version(version)?;
            active()?;
            return Ok(Reply::ClipboardFiles {
                version,
                source,
                items,
            });
        }
        let root = self.file_root.as_ref().ok_or(Problem::Denied)?;
        let mut source = None;
        let mut items = Vec::with_capacity(paths.len());
        for path in paths {
            active()?;
            if self.board.sequence() != self.snapshot.native {
                return Err(Problem::Changed);
            }
            let mut relative = root.clipboard_path(&path).map_err(|error| match error {
                FileError::Missing | FileError::Changed => Problem::Changed,
                FileError::Limit => Problem::ClipboardLimit,
                _ => Problem::ClipboardScope,
            })?;
            let item = relative.0.pop().ok_or(Problem::ClipboardScope)?;
            if source.as_ref().is_some_and(|parent| parent != &relative) {
                return Err(Problem::ClipboardScope);
            }
            source = Some(relative);
            items.push(item);
        }
        let source = source.ok_or(Problem::Unavailable)?;
        source
            .validate_clipboard_items(&items)
            .map_err(|error| match error {
                FileError::Limit => Problem::ClipboardLimit,
                _ => Problem::ClipboardScope,
            })?;
        self.check_version(version)?;
        active()?;
        Ok(Reply::ClipboardFiles {
            version,
            source: source.0,
            items,
        })
    }

    pub(super) fn execute(
        &mut self,
        request: Request,
        active: impl Fn() -> Result<(), Problem>,
    ) -> Result<Reply, Problem> {
        if let Err(problem) = active() {
            self.upload = None;
            self.snapshot.png = None;
            self.snapshot.alternate_text = None;
            return Err(problem);
        }
        match request {
            Request::ClipboardFiles { version } => self.files(version, active),
            Request::ClipboardTextProbe { version } => self.probe_alternate_text(version, active),
            Request::ClipboardProbe | Request::ClipboardMediaProbe => {
                self.refresh()?;
                active()?;
                if matches!(request, Request::ClipboardMediaProbe) {
                    Ok(self.snapshot.media_state())
                } else {
                    Ok(self.snapshot.state())
                }
            }
            Request::ClipboardFetch { version, offset } => {
                self.check_version(version)?;
                active()?;
                let text = match self.snapshot.alternate_text.as_mut() {
                    Some((text, updated)) => {
                        *updated = Instant::now();
                        &*text
                    }
                    None => &self.snapshot.text,
                };
                let rest = text
                    .get(offset..)
                    .filter(|rest| !rest.is_empty())
                    .ok_or(Problem::Invalid)?;
                Ok(Reply::ClipboardChunk {
                    version,
                    text: rest[..rest.floor_char_boundary(TEXT_LIMIT)].into(),
                })
            }
            Request::ClipboardPngFetch { version, offset } => {
                self.check_version(version)?;
                let png = self.png()?;
                let bytes = png
                    .get(offset..)
                    .filter(|rest| !rest.is_empty())
                    .ok_or(Problem::Invalid)?;
                active()?;
                Ok(Reply::ClipboardPngChunk {
                    version,
                    size: png.len(),
                    data: encode_png_chunk(&bytes[..bytes.len().min(CLIPBOARD_PNG_CHUNK)]),
                })
            }
            Request::ClipboardPush { .. } | Request::ClipboardPngPush { .. } => {
                self.push(request, active)
            }
            Request::ClipboardRead => {
                self.refresh()?;
                active()?;
                let text = self.snapshot.text.to_string();
                if text.is_empty() || !valid_text(&text) {
                    return Err(Problem::Unavailable);
                }
                Ok(Reply::Clipboard { text })
            }
            Request::ClipboardWrite { text } => {
                if text.is_empty() || !valid_text(&text) {
                    return Err(Problem::Invalid);
                }
                let _guard = WRITER.lock().map_err(|_| Problem::Unavailable)?;
                self.upload = None;
                self.board
                    .write(self.board.sequence(), &normalize(text), &active)?;
                Ok(Reply::Ok)
            }
            _ => Err(Problem::Invalid),
        }
    }

    fn push(
        &mut self,
        request: Request,
        active: impl Fn() -> Result<(), Problem>,
    ) -> Result<Reply, Problem> {
        // One in-flight upload per session. Taking it before parsing the
        // chunk also discards partial data after any invalid continuation.
        let pending = self.upload.take();
        let (version, transfer, offset, finish, format, bytes, limit) = match request {
            Request::ClipboardPush {
                version,
                transfer,
                offset,
                text,
                finish,
            } if !text.is_empty() && valid_text(&text) => (
                version,
                transfer,
                offset,
                finish,
                ClipboardFormat::Text,
                Zeroizing::new(text.into_bytes()),
                CLIPBOARD_LIMIT,
            ),
            Request::ClipboardPngPush {
                version,
                transfer,
                offset,
                data,
                finish,
            } => (
                version,
                transfer,
                offset,
                finish,
                ClipboardFormat::Png,
                decode_png_chunk(&data)?,
                CLIPBOARD_PNG_LIMIT,
            ),
            _ => return Err(Problem::Invalid),
        };
        if version == 0 || version != self.snapshot.version {
            return Err(Problem::Changed);
        }
        if transfer == 0 || offset > limit - bytes.len() {
            return Err(Problem::Invalid);
        }
        if format == ClipboardFormat::Png {
            if self.snapshot.native.is_none() {
                return Err(Problem::Unavailable);
            }
            self.check_version(version)?;
        }
        let mut upload = if offset == 0 {
            Upload {
                version,
                transfer,
                format,
                bytes: Zeroizing::default(),
                updated: Instant::now(),
            }
        } else {
            let upload = pending.ok_or(Problem::Changed)?;
            if upload.updated.elapsed() >= CHUNK_TIMEOUT {
                return Err(Problem::Expired);
            }
            if upload.version != version
                || upload.transfer != transfer
                || upload.format != format
                || upload.bytes.len() != offset
            {
                return Err(Problem::Changed);
            }
            upload
        };
        upload.bytes.extend_from_slice(&bytes);
        if !finish {
            upload.updated = Instant::now();
            self.upload = Some(upload);
            return Ok(Reply::Ok);
        }
        if format == ClipboardFormat::Png && !Clipboard::valid_png(&upload.bytes) {
            return Err(Problem::Invalid);
        }
        let guard = WRITER.lock().map_err(|_| Problem::Unavailable)?;
        active()?;
        self.check_version(version)?;
        if format == ClipboardFormat::Png {
            self.board
                .write_png(self.snapshot.native, &upload.bytes, &active)?;
            drop(guard);
            self.refresh()?;
            if self.snapshot.format != ClipboardFormat::Png
                || self.png()? != upload.bytes.as_slice()
            {
                return Err(Problem::Changed);
            }
            active()?;
            return Ok(self.snapshot.media_state());
        }
        let raw =
            String::from_utf8(std::mem::take(&mut *upload.bytes)).map_err(|_| Problem::Invalid)?;
        let text = Zeroizing::new(normalize(raw));
        self.board.write(self.snapshot.native, &text, &active)?;
        drop(guard);
        self.refresh()?;
        if self.snapshot.text != text {
            return Err(Problem::Changed);
        }
        Ok(self.snapshot.state())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::cell::Cell;

    #[derive(Default)]
    struct Board {
        text: String,
        files: Vec<PathBuf>,
        format: Option<ClipboardFormat>,
        png: Vec<u8>,
        png_reads: usize,
        revision: Option<u64>,
        reads: usize,
        writes: usize,
        race: bool,
    }

    impl Pasteboard for Board {
        fn sequence(&self) -> Option<u64> {
            self.revision
        }

        fn format(&mut self) -> Result<ClipboardFormat, Problem> {
            Ok(self.format.unwrap_or(ClipboardFormat::Text))
        }

        fn read_png(&mut self) -> Result<Vec<u8>, Problem> {
            self.png_reads += 1;
            if self.race {
                self.revision = Some(999);
            }
            Ok(self.png.clone())
        }

        fn write_png(
            &mut self,
            expected: Option<u64>,
            png: &[u8],
            active: &impl Fn() -> Result<(), Problem>,
        ) -> Result<(), Problem> {
            self.write(expected, "", active)?;
            self.png = png.to_vec();
            self.format = Some(ClipboardFormat::Png);
            Ok(())
        }

        fn read(&mut self) -> Result<String, Problem> {
            self.reads += 1;
            if self.race {
                self.revision = Some(999);
            }
            Ok(self.text.clone())
        }

        fn read_files(&mut self) -> Result<Vec<PathBuf>, Problem> {
            self.reads += 1;
            if self.race {
                self.revision = Some(999);
            }
            Ok(self.files.clone())
        }

        fn write(
            &mut self,
            expected: Option<u64>,
            text: &str,
            active: &impl Fn() -> Result<(), Problem>,
        ) -> Result<(), Problem> {
            if self.race {
                self.text = "copied just now".into();
                self.revision = Some(999);
            }
            active()?;
            if expected != self.revision {
                return Err(Problem::Changed);
            }
            self.writes += 1;
            self.format = Some(ClipboardFormat::Text);
            self.text = text.to_owned();
            self.revision = self.revision.map(|n| n + 1);
            Ok(())
        }
    }

    fn session(text: &str) -> ClipboardSession<Board> {
        ClipboardSession::new(
            Board {
                revision: Some(1),
                text: text.into(),
                ..Board::default()
            },
            None,
        )
    }

    impl ClipboardSession<Board> {
        fn run(&mut self, request: Request) -> Result<Reply, Problem> {
            self.execute(request, || Ok(()))
        }

        fn probe(&mut self, expected_size: i32) -> u64 {
            let Reply::ClipboardState { version, size } =
                self.run(Request::ClipboardProbe).unwrap()
            else {
                panic!("state reply required")
            };
            assert_eq!(size, expected_size);
            assert!(version > 0);
            version
        }
    }

    fn push(version: u64, offset: usize, text: &str, finish: bool) -> Request {
        Request::ClipboardPush {
            version,
            transfer: 1,
            offset,
            text: text.into(),
            finish,
        }
    }

    // A 1x1 red pixel with valid PNG checksums.
    const PIXEL: &str = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGP4z8DwHwAFAAH/iZk9HQAAAABJRU5ErkJggg==";

    fn png_push(version: u64, offset: usize, bytes: &[u8], finish: bool) -> Request {
        Request::ClipboardPngPush {
            version,
            transfer: 1,
            offset,
            data: encode_png_chunk(bytes),
            finish,
        }
    }

    #[test]
    fn clipboard_files_expose_only_scoped_siblings_after_explicit_read()
    -> Result<(), Box<dyn std::error::Error>> {
        let temp = tempfile::tempdir()?;
        let base = temp.path().join("share");
        let folder = base.join("inbox");
        let child = folder.join("photos");
        let file = folder.join("note.txt");
        std::fs::create_dir_all(&child)?;
        std::fs::write(&file, b"private bytes")?;
        let mut host = session("hidden");
        host.board.format = Some(ClipboardFormat::Files);
        host.board.files = vec![file.clone(), child];
        let version = host.probe(0);
        let request = || Request::ClipboardFiles { version };
        assert!(matches!(host.run(request()), Err(Problem::Denied)));
        host.file_root = Some(Arc::new(Root::open(&base)?));
        assert!(matches!(
            host.run(Request::ClipboardFiles { version: 0 }),
            Err(Problem::Changed)
        ));
        assert_eq!(host.board.reads, 0);
        let result = host.run(request()).unwrap();
        assert_eq!(
            serde_json::to_value(&result)?,
            serde_json::json!({
                "kind":"clipboard_files","version":version,"source":["inbox"],"items":["note.txt","photos"]
            })
        );
        host.board.files = vec![file.clone(), folder];
        assert!(matches!(host.run(request()), Err(Problem::ClipboardScope)));
        host.board.files = vec![temp.path().to_owned()];
        assert!(matches!(host.run(request()), Err(Problem::ClipboardScope)));
        host.board.files = vec![file.clone(); 33];
        assert!(matches!(host.run(request()), Err(Problem::ClipboardLimit)));
        host.board.files = vec![file];
        host.board.race = true;
        assert!(matches!(host.run(request()), Err(Problem::Changed)));
        Ok(())
    }

    #[test]
    fn format_probes_share_text_versions_and_never_disclose_other_representations() {
        let mut host = session("hello");
        let version = host.probe(5);
        assert!(matches!(host.run(Request::ClipboardMediaProbe),
            Ok(Reply::ClipboardMediaState { format: ClipboardFormat::Text, version: sent, size: 5 }) if sent == version));
        assert!(
            matches!(host.run(Request::ClipboardFetch { version, offset: 0 }),
            Ok(Reply::ClipboardChunk { text, .. }) if text == "hello")
        );
        for format in [
            ClipboardFormat::Files,
            ClipboardFormat::Png,
            ClipboardFormat::Other,
        ] {
            let mut host = session("/private/path");
            host.board.format = Some(format);
            let version = host.probe(0);
            assert!(matches!(host.run(Request::ClipboardMediaProbe),
                Ok(Reply::ClipboardMediaState { version: sent, size: 0, format: actual }) if sent == version && actual == format));
            assert!(host.run(Request::ClipboardRead).is_err());
            assert!(
                host.run(Request::ClipboardFetch { version, offset: 0 })
                    .is_err()
            );
            if format != ClipboardFormat::Png {
                assert!(
                    host.run(Request::ClipboardPngFetch { version, offset: 0 })
                        .is_err()
                );
            }
            assert_eq!((host.board.reads, host.board.png_reads), (0, 0));
        }
    }

    #[test]
    fn only_explicit_text_probes_can_read_a_mixed_image_and_never_a_file() {
        let mut host = session("abc\r\n富");
        host.board.format = Some(ClipboardFormat::Png);
        let version = host.probe(0);
        let probe = || Request::ClipboardTextProbe { version };
        let fetch = || Request::ClipboardFetch { version, offset: 0 };
        assert!(host.run(fetch()).is_err());
        assert!(
            matches!(host.run(probe()), Ok(Reply::ClipboardState{version: sent, size: 7}) if sent == version)
        );
        assert!(
            matches!(host.run(fetch()), Ok(Reply::ClipboardChunk{text,..}) if text == "abc\n富")
        );
        assert!(host.run(Request::ClipboardRead).is_err());
        assert_eq!(host.probe(0), version);
        assert!(matches!(
            host.run(Request::ClipboardMediaProbe),
            Ok(Reply::ClipboardMediaState {
                format: ClipboardFormat::Png,
                size: 0,
                ..
            })
        ));
        host.board.race = true;
        assert!(matches!(host.run(probe()), Err(Problem::Changed)));
        assert!(host.snapshot.alternate_text.is_none());
        host.board.format = Some(ClipboardFormat::Files);
        let version = host.probe(0);
        let reads = host.board.reads;
        assert!(matches!(
            host.run(Request::ClipboardTextProbe { version }),
            Err(Problem::Denied)
        ));
        assert_eq!(host.board.reads, reads);
    }

    #[test]
    fn png_reads_are_lazy_cached_versioned_and_bounded() {
        let mut host = session("");
        host.board.format = Some(ClipboardFormat::Png);
        host.board.png = decode_png_chunk(PIXEL).unwrap().to_vec();
        let version = host.probe(0);
        let fetch = |offset| Request::ClipboardPngFetch { version, offset };
        assert_eq!(host.board.png_reads, 0);
        assert!(matches!(host.run(fetch(0)),
            Ok(Reply::ClipboardPngChunk { version: sent, data, size: 70 }) if sent == version && data == PIXEL));
        assert!(matches!(host.run(fetch(66)),
            Ok(Reply::ClipboardPngChunk { data, .. }) if data == encode_png_chunk(&host.board.png[66..])));
        for offset in [70, usize::MAX] {
            assert!(matches!(host.run(fetch(offset)), Err(Problem::Invalid)));
        }
        assert_eq!(host.probe(0), version);
        assert_eq!(host.board.png_reads, 1);
        host.snapshot.png.as_mut().unwrap().1 -= CHUNK_TIMEOUT;
        host.expire();
        assert!(host.snapshot.png.is_none());
        host.board.race = true;
        assert!(matches!(host.run(fetch(0)), Err(Problem::Changed)));
        assert!(host.snapshot.png.is_none());
        assert!(matches!(host.run(fetch(0)), Err(Problem::Changed)));
        assert_eq!(host.board.png_reads, 2);
    }

    #[test]
    fn png_commit_is_atomic_and_versions_work_across_formats() {
        let mut host = session("before");
        let version = host.probe(6);
        let png = decode_png_chunk(PIXEL).unwrap();
        assert!(matches!(
            host.run(png_push(version, 0, &png[..16], false)),
            Ok(Reply::Ok)
        ));
        assert_eq!(host.board.text, "before");
        assert_eq!(host.board.writes, 0);
        let committed = host.run(png_push(version, 16, &png[16..], true)).unwrap();
        let next = host.probe(0);
        assert_ne!(next, version);
        assert!(matches!(committed, Reply::ClipboardMediaState {
            version, size: 70, format: ClipboardFormat::Png,
        } if version == next));
        assert_eq!(host.board.png.as_slice(), png.as_slice());
        assert!(matches!(
            host.run(png_push(version, 0, &png, true)),
            Err(Problem::Changed)
        ));
        host.run(push(next, 0, "after", true)).unwrap();
        assert_eq!(host.board.text, "after");
        assert_eq!(host.board.writes, 2);
    }

    #[test]
    fn invalid_mixed_expired_or_cancelled_png_chunks_cannot_commit() {
        let mut host = session("stay");
        let version = host.probe(4);
        let png = decode_png_chunk(PIXEL).unwrap();
        for invalid in [
            push(version, 16, "text", true),
            png_push(version, 16, &png[17..], true),
            png_push(version, usize::MAX, &png, true),
            png_push(version, 16, &vec![0; CLIPBOARD_PNG_CHUNK + 1], true),
            png_push(version, CLIPBOARD_PNG_LIMIT - 1, &png, true),
            Request::ClipboardPngPush {
                version,
                transfer: 1,
                offset: 16,
                data: "???".into(),
                finish: true,
            },
            Request::ClipboardPngPush {
                version,
                transfer: 2,
                offset: 16,
                data: encode_png_chunk(&png[16..]),
                finish: true,
            },
        ] {
            host.run(png_push(version, 0, &png[..16], false)).unwrap();
            assert!(host.run(invalid).is_err());
            assert!(host.upload.is_none());
            assert!(host.run(png_push(version, 16, &png[16..], true)).is_err());
        }
        host.run(png_push(version, 0, &png[..16], false)).unwrap();
        host.upload.as_mut().unwrap().updated -= CHUNK_TIMEOUT;
        host.expire();
        assert!(host.upload.is_none());
        let checks = Cell::new(0);
        let result = host.execute(png_push(version, 0, &png, true), || {
            checks.set(checks.get() + 1);
            (checks.get() < 3)
                .then_some(())
                .ok_or(Problem::Disconnected)
        });
        assert!(matches!(result, Err(Problem::Disconnected)));
        assert_eq!(host.board.text, "stay");
        host.board.race = true;
        assert!(matches!(
            host.run(png_push(version, 0, &png, true)),
            Err(Problem::Changed)
        ));
        assert_eq!(host.board.text, "copied just now");
        assert_eq!(host.board.writes, 0);
    }

    #[test]
    fn probe_is_cheap_and_fetch_has_utf8_boundaries_and_a_stable_version() {
        let body = "a".repeat(TEXT_LIMIT - 1);
        let mut host = session(&format!("{body}你\r\n\u{1f4bb}\r"));
        let length = (body.len() + "你\n\u{1f4bb}\n".len()) as i32;
        let version = host.probe(length);
        assert_eq!(host.probe(length), version);
        let fetch = |offset| Request::ClipboardFetch { version, offset };
        assert!(
            matches!(host.run(fetch(0)), Ok(Reply::ClipboardChunk { text, .. }) if text == body)
        );
        assert!(
            matches!(host.run(fetch(body.len())), Ok(Reply::ClipboardChunk { text, .. }) if text == "你\n\u{1f4bb}\n")
        );
        for offset in [TEXT_LIMIT, length as usize, usize::MAX] {
            assert!(matches!(host.run(fetch(offset)), Err(Problem::Invalid)));
        }
        assert_eq!(host.board.reads, 1);
        host.board.revision = Some(2);
        assert!(matches!(host.run(fetch(0)), Err(Problem::Changed)));
        assert_eq!(host.board.reads, 1);
        assert_ne!(host.probe(length), version);
    }

    #[test]
    fn upload_is_atomic_and_returns_the_normalized_new_version() {
        let mut host = session("before");
        let version = host.probe(6);
        assert!(matches!(
            host.run(push(version, 0, "你好\r", false)),
            Ok(Reply::Ok)
        ));
        assert_eq!(host.board.text, "before");
        assert_eq!(host.probe(6), version);
        let result = host.run(push(version, 7, "\nworld", true)).unwrap();
        let updated = host.probe(12);
        assert_ne!(updated, version);
        assert!(
            matches!(result, Reply::ClipboardState { version, size: 12 } if version == updated)
        );
        assert_eq!(host.board.text, "你好\nworld");
        assert!(matches!(
            host.run(push(version, 0, "stale", true)),
            Err(Problem::Changed)
        ));
        assert_eq!(host.board.writes, 1);
    }

    #[test]
    fn cancelled_or_stale_writers_cannot_overwrite_a_later_copy() {
        for revision in [None, Some(1)] {
            let mut host = session("before");
            host.board.revision = revision;
            let version = host.probe(6);
            host.run(push(version, 0, "a", false)).unwrap();
            host.board.text = "user copy".into();
            host.board.revision = revision.map(|n| n + 1);
            assert!(matches!(
                host.run(push(version, 1, "b", true)),
                Err(Problem::Changed)
            ));
            assert_eq!(host.board.text, "user copy");
            assert_eq!(host.board.writes, 0);
        }
        let mut host = session("before");
        let version = host.probe(6);
        let checks = Cell::new(0);
        let result = host.execute(push(version, 0, "a", true), || {
            checks.set(checks.get() + 1);
            if checks.get() >= 3 {
                Err(Problem::Disconnected)
            } else {
                Ok(())
            }
        });
        assert!(matches!(result, Err(Problem::Disconnected)));
        assert_eq!(host.board.text, "before");
        host.board.race = true;
        assert!(matches!(
            host.run(push(version, 0, "a", true)),
            Err(Problem::Changed)
        ));
        assert_eq!(host.board.text, "copied just now");
        assert_eq!(host.board.writes, 0);
    }

    #[test]
    fn missing_mismatched_or_expired_parts_never_commit() {
        let mut host = session("stay");
        let version = host.probe(4);
        for request in [
            push(version, 2, "b", true),
            Request::ClipboardPush {
                version,
                transfer: 2,
                offset: 1,
                text: "b".into(),
                finish: true,
            },
            push(version, usize::MAX, "b", true),
            push(version, 1, "\0", true),
            push(version, 1, "", true),
            push(version, 1, &"x".repeat(TEXT_LIMIT + 1), true),
        ] {
            host.run(push(version, 0, "a", false)).unwrap();
            assert!(host.run(request).is_err());
            assert!(host.run(push(version, 1, "b", true)).is_err());
        }
        host.run(push(version, 0, "a", false)).unwrap();
        host.upload.as_mut().unwrap().updated -= CHUNK_TIMEOUT;
        assert!(matches!(
            host.run(push(version, 1, "b", true)),
            Err(Problem::Expired)
        ));
        assert_eq!(host.board.writes, 0);
        assert_eq!(host.board.text, "stay");
    }

    #[test]
    fn size_cap_and_empty_or_unavailable_text_are_non_destructive() {
        let mut host = session("");
        let version = host.probe(0);
        let chunk = "\t".repeat(TEXT_LIMIT);
        for offset in (0..CLIPBOARD_LIMIT).step_by(TEXT_LIMIT) {
            host.run(push(version, offset, &chunk, false)).unwrap();
        }
        assert!(matches!(
            host.run(push(version, CLIPBOARD_LIMIT, "x", true)),
            Err(Problem::Invalid)
        ));
        assert_eq!(host.board.writes, 0);
        for text in ["\0".to_string(), "x".repeat(CLIPBOARD_LIMIT + 1)] {
            let mut host = session(&text);
            let version = host.probe(-1);
            assert!(
                host.run(Request::ClipboardFetch { version, offset: 0 })
                    .is_err()
            );
        }
        host.run(Request::ClipboardWrite {
            text: "legacy".into(),
        })
        .unwrap();
        assert!(
            host.run(Request::ClipboardWrite {
                text: String::new()
            })
            .is_err()
        );
        assert!(
            matches!(host.run(Request::ClipboardRead), Ok(Reply::Clipboard { text }) if text == "legacy")
        );
        assert_eq!(host.board.writes, 1);
    }
}
