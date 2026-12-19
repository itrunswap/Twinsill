//! Local diagnostics for an ICE/NMP attempt. Only allowlisted error text and
//! locally generated fields are passed to the sink.

use std::{
    fs::{self, OpenOptions},
    io::{self, Write},
    path::{Path, PathBuf},
    sync::{
        Arc, Mutex, OnceLock,
        atomic::{AtomicU64, Ordering},
        mpsc::{SyncSender, sync_channel},
    },
    thread,
    time::{SystemTime, UNIX_EPOCH},
};

const LOG_LIMIT: u64 = 256 * 1024;
static NEXT_ATTEMPT: AtomicU64 = AtomicU64::new(1);
static LOG: OnceLock<Option<SyncSender<String>>> = OnceLock::new();

#[derive(Clone, Debug, Eq, PartialEq, serde::Serialize)]
pub struct NativeDiagnostic {
    pub code: &'static str,
    pub detail: String,
}

/// Confirmed milestones of one controller attempt. Never inferred from log text.
#[derive(Clone, Copy, Debug, Eq, Ord, PartialEq, PartialOrd, serde::Serialize)]
#[serde(rename_all = "snake_case")]
pub enum NativeStartupStage {
    Accepted,
    IceSelected,
    FirstFrameWait,
    FirstFrameDecoded,
}

#[derive(Clone)]
pub struct NativeDiagnostics {
    revision: Option<Arc<AtomicU64>>,
    attempt: u64,
    state: Arc<Mutex<AttemptState>>,
}

#[derive(Default)]
struct AttemptState {
    startup: Option<NativeStartupStage>,
    diagnostic: Option<NativeDiagnostic>,
    terminal: bool,
}

#[derive(Clone, Copy)]
enum Record {
    IfEmpty,
    Replace,
    Terminal,
}

impl Default for NativeDiagnostics {
    fn default() -> Self {
        Self {
            revision: None,
            attempt: NEXT_ATTEMPT.fetch_add(1, Ordering::Relaxed),
            state: Arc::default(),
        }
    }
}

impl NativeDiagnostics {
    pub fn with_revision(revision: Arc<AtomicU64>) -> Self {
        Self {
            revision: Some(revision),
            ..Self::default()
        }
    }

    fn changed(&self) {
        if let Some(revision) = &self.revision {
            revision.fetch_add(1, Ordering::Release);
        }
    }

    pub fn startup_stage(&self) -> Option<NativeStartupStage> {
        self.state.lock().ok()?.startup
    }

    pub fn advance_startup(&self, stage: NativeStartupStage) {
        if let Ok(mut state) = self.state.lock()
            && !state.terminal
            && state.startup < Some(stage)
        {
            state.startup = Some(stage);
            self.changed();
        }
    }

    pub fn latest(&self) -> Option<NativeDiagnostic> {
        self.state.lock().ok()?.diagnostic.clone()
    }

    /// Record a reason for this attempt. The detail must already be redacted.
    pub fn fail(&self, code: &'static str, detail: impl AsRef<str>) {
        self.record(code, detail.as_ref(), Record::Replace);
    }

    /// Log a secondary cause and surface it only if no more specific cause is known.
    pub fn fail_if_empty(&self, code: &'static str, detail: impl AsRef<str>) {
        self.record(code, detail.as_ref(), Record::IfEmpty);
    }

    /// This attempt has failed. Keep its final observation even if the ICE
    /// bridge reports further errors while shutting down. Retries own a new
    /// NativeDiagnostics, whereas clones always refer to this same attempt.
    pub fn fail_terminal(&self, code: &'static str, detail: impl AsRef<str>) {
        self.record(code, detail.as_ref(), Record::Terminal);
    }

    fn record(&self, code: &'static str, detail: &str, mode: Record) {
        if let Ok(mut latest) = self.state.lock()
            && !latest.terminal
            && (!matches!(mode, Record::IfEmpty) || latest.diagnostic.is_none())
        {
            self.changed();
            latest.terminal = matches!(mode, Record::Terminal);
            latest.diagnostic = Some(NativeDiagnostic {
                code,
                detail: detail.to_owned(),
            });
        }
        self.note(code, detail);
    }

    /// Log redacted context without overwriting the last failure.
    pub fn note(&self, code: &'static str, detail: impl AsRef<str>) {
        log_event(self.attempt, code, detail.as_ref());
    }

    /// A dependency warning that cannot be attributed to a single attempt.
    pub fn unscoped(code: &'static str, detail: impl AsRef<str>) {
        log_event(0, code, detail.as_ref());
    }
}

fn log_event(attempt: u64, code: &str, detail: &str) {
    let Some(queue) = LOG.get_or_init(|| {
        let directory = log_directory()?;
        let (queue, entries) = sync_channel::<String>(128);
        thread::Builder::new()
            .name("nexdesk-native-log".into())
            .spawn(move || {
                while let Ok(line) = entries.recv() {
                    let _ = write_log(&directory, line.as_bytes(), LOG_LIMIT);
                }
            })
            .ok()?;
        Some(queue)
    }) else {
        return;
    };
    let millis = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis();
    let pid = std::process::id();
    let detail: String = detail
        .chars()
        .filter(|ch| !ch.is_control())
        .take(256)
        .collect();
    let _ = queue.try_send(format!(
        "{millis} pid={pid} attempt={attempt} {code} {detail}\n"
    ));
}

fn log_directory() -> Option<PathBuf> {
    if let Some(dir) = std::env::var_os("NEXDESK_DATA_DIR").map(PathBuf::from) {
        return dir.is_absolute().then_some(dir);
    }
    if cfg!(windows) {
        return Some(PathBuf::from(std::env::var_os("LOCALAPPDATA")?).join("NexDesk"));
    }
    if cfg!(target_os = "macos") {
        return Some(PathBuf::from(std::env::var_os("HOME")?).join("Library/Logs/NexDesk"));
    }
    let state = std::env::var_os("XDG_STATE_HOME")
        .map(PathBuf::from)
        .filter(|dir| dir.is_absolute())
        .or_else(|| Some(PathBuf::from(std::env::var_os("HOME")?).join(".local/state")))?;
    Some(state.join("nexdesk"))
}

fn write_log(directory: &Path, line: &[u8], limit: u64) -> io::Result<()> {
    fs::create_dir_all(directory)?;
    let lock = OpenOptions::new()
        .read(true)
        .write(true)
        .create(true)
        .truncate(false)
        .open(directory.join("native-transport.lock"))?;
    // Agent and desktop Flutter/FFI are separate processes sharing the log.
    lock.lock()?;
    let current = directory.join("native-transport.log");
    let previous = directory.join("native-transport.log.1");
    let length = fs::metadata(&current).map_or(0, |info| info.len());
    if length + line.len() as u64 > limit {
        match fs::remove_file(&previous) {
            Ok(()) => {}
            Err(error) if error.kind() == io::ErrorKind::NotFound => {}
            Err(error) => return Err(error),
        }
        fs::rename(&current, &previous)?;
    }
    OpenOptions::new()
        .create(true)
        .append(true)
        .open(current)?
        .write_all(line)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rotates_the_log_before_it_exceeds_the_limit() {
        let dir = tempfile::tempdir().unwrap();
        write_log(dir.path(), b"first\n", 12).unwrap();
        write_log(dir.path(), b"second\n", 12).unwrap();
        assert_eq!(
            fs::read(dir.path().join("native-transport.log")).unwrap(),
            b"second\n"
        );
        assert_eq!(
            fs::read(dir.path().join("native-transport.log.1")).unwrap(),
            b"first\n"
        );
        write_log(dir.path(), b"third\n", 12).unwrap();
        assert_eq!(
            fs::read(dir.path().join("native-transport.log.1")).unwrap(),
            b"second\n"
        );
    }

    #[test]
    fn a_generic_close_does_not_replace_a_specific_failure() {
        let diagnostics = NativeDiagnostics::default();
        diagnostics.fail("ice_receive", "buffer: closed");
        diagnostics
            .clone()
            .fail_if_empty("actor_closed", "datagram path closed");
        assert_eq!(diagnostics.latest().unwrap().code, "ice_receive");
    }

    #[test]
    fn progress_never_becomes_a_failure_or_regresses_across_clones() {
        use NativeStartupStage::*;
        let diagnostics = NativeDiagnostics::default();
        assert_eq!(diagnostics.startup_stage(), None);
        let media = diagnostics.clone();
        diagnostics.advance_startup(Accepted);
        media.advance_startup(IceSelected);
        diagnostics.advance_startup(Accepted);
        assert_eq!(diagnostics.startup_stage(), Some(IceSelected));
        media.advance_startup(FirstFrameWait);
        assert_eq!(diagnostics.latest(), None);
        diagnostics.fail_terminal("first_frame_no_packets", "packets=0");
        media.advance_startup(FirstFrameDecoded);
        assert_eq!(diagnostics.startup_stage(), Some(FirstFrameWait));
        assert_eq!(NativeDiagnostics::default().startup_stage(), None);
    }

    #[test]
    fn terminal_observation_survives_teardown_only_for_that_attempt() {
        let diagnostics = NativeDiagnostics::default();
        let bridge = diagnostics.clone();
        diagnostics.fail("ice_send", "send failed");
        diagnostics.fail_terminal("first_frame_no_packets", "packets=0");
        let retry = NativeDiagnostics::default();
        retry.fail("ice_timeout", "timeout");
        bridge.fail("ice_receive_closed", "closing");
        bridge.fail_if_empty("actor_closed", "closed");
        assert_eq!(diagnostics.latest().unwrap().code, "first_frame_no_packets");
        assert_eq!(retry.latest().unwrap().code, "ice_timeout");
    }
}
