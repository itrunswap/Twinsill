use std::sync::{
    Mutex,
    atomic::{AtomicU64, Ordering},
};

use nexdesk_store::StoreError;
use serde_json::{Value, json};

use super::{Handle, Store, Target, TransferHistoryRecord, notify_transfer_history};

static HISTORY: History = History {
    generation: AtomicU64::new(0),
    failures: Mutex::new(Failures::empty()),
};

#[derive(Default)]
struct History {
    generation: AtomicU64,
    // Serializes clear with a single SQLite transaction, never a network wait.
    failures: Mutex<Failures>,
}

#[derive(Default, Clone, Copy, serde::Serialize)]
struct Failures {
    runtime: u64,
    open: u64,
    busy: u64,
    read_only: u64,
    invalid: u64,
    write: u64,
}

impl Failures {
    const fn empty() -> Self {
        Self {
            runtime: 0,
            open: 0,
            busy: 0,
            read_only: 0,
            invalid: 0,
            write: 0,
        }
    }

    fn record(&mut self, error: &StoreError, count: u64) {
        let category = if error.is_busy() {
            &mut self.busy
        } else if error.is_read_only() {
            &mut self.read_only
        } else if matches!(error, StoreError::Invalid) {
            &mut self.invalid
        } else {
            &mut self.write
        };
        *category = category.saturating_add(count);
    }
}

impl History {
    fn failures(&self) -> std::sync::MutexGuard<'_, Failures> {
        self.failures.lock().unwrap_or_else(|e| e.into_inner())
    }

    fn clear(&self, store: &Store) -> Result<(), StoreError> {
        let mut failures = self.failures();
        store.clear_transfer_history()?;
        self.generation.fetch_add(1, Ordering::Release);
        *failures = Failures::empty();
        Ok(())
    }

    fn append(
        &self,
        generation: u64,
        store: &Store,
        records: Vec<TransferHistoryRecord>,
        label: Option<String>,
    ) {
        let label = label.filter(|label| !label.is_empty());
        let mut records = records.into_iter();
        while let Some(mut record) = records.next() {
            if let Some(label) = &label {
                record.device_label.clone_from(label);
            }
            let mut failures = self.failures();
            if generation != self.generation.load(Ordering::Acquire) {
                return;
            }
            // Store uses BEGIN IMMEDIATE and a two-second SQLite busy handler.
            // Retry lock acquisition in SQLite only. Never replay a committed
            // row, or wait out a fresh busy budget for every row in a batch.
            if let Err(error) = store.append_transfer_history(&record) {
                if error.is_busy() || error.is_read_only() {
                    failures.record(&error, 1 + records.len() as u64);
                    break;
                }
                failures.record(&error, 1);
            }
        }
    }
}

// Also accounts for tasks dropped by the runtime before spawn_blocking starts.
struct Pending {
    generation: u64,
    count: u64,
}

impl Drop for Pending {
    fn drop(&mut self) {
        if self.count > 0 {
            let mut failures = HISTORY.failures();
            if self.generation == HISTORY.generation.load(Ordering::Acquire) {
                failures.runtime = failures.runtime.saturating_add(self.count);
            }
        }
        notify_transfer_history();
    }
}

// Capture this before publishing a terminal revision. A clear between the
// terminal notification and scheduling must still invalidate the old write.
pub(super) fn generation() -> u64 {
    HISTORY.generation.load(Ordering::Acquire)
}

pub(super) fn persist_history(
    generation: u64,
    target: Target,
    records: Vec<TransferHistoryRecord>,
) {
    if records.is_empty() {
        return;
    }
    let pending = Pending {
        generation,
        count: records.len() as u64,
    };
    let Ok(runtime) = Handle::try_current() else {
        return;
    };
    runtime.spawn_blocking(move || {
        let mut pending = pending;
        match Store::open() {
            Ok(store) => {
                let label = target.history_device_label(&store, &records[0].device_id);
                HISTORY.append(pending.generation, &store, records, label);
            }
            Err(error) => {
                let mut failures = HISTORY.failures();
                if pending.generation == HISTORY.generation.load(Ordering::Acquire) {
                    if error.is_busy() || error.is_read_only() {
                        failures.record(&error, pending.count);
                    } else {
                        failures.open = failures.open.saturating_add(pending.count);
                    }
                }
            }
        }
        pending.count = 0;
    });
}

pub(crate) fn clear_history(store: &Store) -> Result<(), StoreError> {
    HISTORY.clear(store)
}

pub(crate) fn history_status() -> Value {
    json!(*HISTORY.failures())
}

#[cfg(test)]
mod history_tests {
    use std::{
        env,
        path::Path,
        process::Command,
        sync::{OnceLock, mpsc},
        time::{Duration, Instant},
    };

    use rusqlite::{Connection, auto_extension, ffi};
    use tokio::runtime::Builder;

    use super::*;
    use crate::file_transfer::{TRANSFER_HISTORY_PORTS, register_port, reliability_tests};

    type TestResult = Result<(), Box<dyn std::error::Error>>;
    const WAIT: Duration = Duration::from_secs(10);

    // The local API uses process-wide counters, notification ports and a data
    // directory. Never replace any of those under another test or a real user.
    fn isolated(
        name: &str,
        run: impl FnOnce(&Path, &Store, Target, mpsc::Receiver<()>) -> TestResult,
    ) -> TestResult {
        const CHILD: &str = "NEXDESK_TEST_HISTORY_PROFILE";
        let Some(profile) = env::var_os(CHILD) else {
            let dir = tempfile::tempdir()?;
            let module = module_path!().split_once("::").unwrap().1;
            let result = Command::new(env::current_exe()?)
                .args(["--exact", &format!("{module}::{name}")])
                .env(CHILD, dir.path())
                .env("NEXDESK_DATA_DIR", dir.path())
                .output()?;
            assert!(result.status.success(), "{result:?}");
            assert!(dir.path().join("desktop.sqlite3").is_file(), "{result:?}");
            return Ok(());
        };
        assert_eq!(env::var_os("NEXDESK_DATA_DIR").as_ref(), Some(&profile));
        let directory = Path::new(&profile);
        assert!(!directory.join("desktop.sqlite3").exists());
        static NOTICES: OnceLock<mpsc::Sender<()>> = OnceLock::new();
        extern "C" fn posted(_: i64, _: *mut std::ffi::c_void) -> bool {
            NOTICES.get().is_some_and(|tx| tx.send(()).is_ok())
        }
        let (tx, rx) = mpsc::channel();
        NOTICES.set(tx).unwrap();
        assert!(register_port(&TRANSFER_HISTORY_PORTS, 1, Some(posted)));
        let target = Target::Lan("127.0.0.1:53980".parse()?);
        run(directory, &Store::open()?, target, rx)
    }

    fn assert_failures(runtime: u64, busy: u64, read_only: u64) {
        assert_eq!(
            history_status(),
            json!({"runtime": runtime, "open": 0, "busy": busy,
                "read_only": read_only, "invalid": 0, "write": 0})
        );
    }

    fn occupy_worker() -> mpsc::Sender<()> {
        let (started, ready) = mpsc::channel();
        let (release, blocked) = mpsc::channel();
        tokio::task::spawn_blocking(move || {
            started.send(()).unwrap();
            blocked.recv_timeout(WAIT).unwrap();
        });
        ready.recv_timeout(WAIT).unwrap();
        release
    }

    #[test]
    fn queued_history_shutdown() -> TestResult {
        isolated("queued_history_shutdown", |_, store, target, notices| {
            let runtime = Builder::new_current_thread()
                .max_blocking_threads(1)
                .build()?;
            let handle = runtime.handle().clone();
            let _guard = handle.enter();
            let release = occupy_worker();
            persist_history(generation(), target.clone(), vec![record(&target); 2]);
            assert!(notices.try_recv().is_err());
            assert_eq!(store.transfer_history_count()?, 0);
            runtime.shutdown_background();
            release.send(())?;
            notices.recv_timeout(WAIT)?;
            // Tokio can drain queued work or drop it during shutdown. The
            // entire batch must be accounted for exactly once in either case.
            let rows = store.transfer_history_count()?;
            assert!(matches!(rows, 0 | 2));
            let dropped = 2 - u64::from(rows);
            assert_failures(dropped, 0, 0);
            // Submission through a closed handle always drops Pending.
            persist_history(generation(), target.clone(), vec![record(&target); 3]);
            notices.recv_timeout(WAIT)?;
            assert_eq!(store.transfer_history_count()?, rows);
            assert_failures(dropped + 3, 0, 0);
            Ok(())
        })
    }

    #[test]
    fn clear_fences_queued_history() -> TestResult {
        isolated(
            "clear_fences_queued_history",
            |_, store, target, notices| {
                let runtime = Builder::new_current_thread()
                    .max_blocking_threads(1)
                    .build()?;
                let _guard = runtime.enter();
                let release = occupy_worker();
                store.append_transfer_history(&record(&target))?;
                persist_history(generation(), target.clone(), vec![record(&target); 2]);
                clear_history(store)?;
                let mut latest = record(&target);
                latest.file_name = "latest.bin".to_owned();
                persist_history(generation(), target, vec![latest.clone()]);
                release.send(())?;
                notices.recv_timeout(WAIT)?;
                notices.recv_timeout(WAIT)?;
                let rows = store.list_transfer_history(None, 10)?;
                assert_eq!(rows.len(), 1);
                assert_eq!(rows[0].record, latest);
                assert_failures(0, 0, 0);
                Ok(())
            },
        )
    }

    #[test]
    fn history_lock_timeout_and_release() -> TestResult {
        isolated(
            "history_lock_timeout_and_release",
            |dir, store, target, notices| {
                let runtime = Builder::new_current_thread().build()?;
                let _guard = runtime.enter();
                let holder = Connection::open(dir.join("desktop.sqlite3"))?;
                holder.execute_batch("BEGIN IMMEDIATE")?;
                persist_history(generation(), target.clone(), vec![record(&target); 3]);
                notices.recv_timeout(WAIT)?;
                assert_failures(0, 3, 0);
                assert_eq!(store.transfer_history_count()?, 0);

                persist_history(generation(), target.clone(), vec![record(&target)]);
                // Wait for the writer to own the append guard before releasing
                // the SQLite lease. A fixed sleep could release it before open.
                let start = Instant::now();
                while HISTORY.failures.try_lock().is_ok() {
                    assert!(start.elapsed() < WAIT);
                    std::thread::yield_now();
                }
                holder.execute_batch("COMMIT")?;
                notices.recv_timeout(WAIT)?;
                assert_eq!(store.transfer_history_count()?, 1);
                assert_failures(0, 3, 0);
                clear_history(store)?;
                assert_failures(0, 0, 0);
                Ok(())
            },
        )
    }

    #[test]
    fn read_only_history_preserves_published_upload() -> TestResult {
        isolated(
            "read_only_history_preserves_published_upload",
            |_, store, target, notices| {
                unsafe extern "C" fn read_only(
                    db: *mut ffi::sqlite3,
                    message: *mut *mut std::ffi::c_char,
                    _: *const ffi::sqlite3_api_routines,
                ) -> std::ffi::c_int {
                    // SAFETY: SQLite supplies a live connection and error slot for
                    // this callback. Only change that connection's query mode.
                    unsafe {
                        auto_extension::init_auto_extension(db, message, |connection| {
                            if connection
                                .path()
                                .is_some_and(|p| p.ends_with("desktop.sqlite3"))
                            {
                                connection.pragma_update(None, "query_only", true)?;
                            }
                            Ok(())
                        })
                    }
                }
                let runtime = Builder::new_current_thread().enable_all().build()?;
                // SAFETY: the static callback never opens/closes a database or
                // changes the extension list. It runs only in this private child.
                unsafe { auto_extension::register_auto_extension(read_only)? };
                runtime.block_on(reliability_tests::verify_upload_after_history(
                    target.clone(),
                    || {
                        notices.recv_timeout(WAIT)?;
                        Ok(())
                    },
                ))?;
                assert!(auto_extension::cancel_auto_extension(read_only));
                assert_eq!(store.transfer_history_count()?, 0);
                assert_failures(0, 0, 1);
                runtime.block_on(reliability_tests::verify_upload_after_history(
                    target,
                    || {
                        notices.recv_timeout(WAIT)?;
                        Ok(())
                    },
                ))?;
                drop(runtime);
                assert!(notices.try_recv().is_err());
                let rows = store.list_transfer_history(None, 10)?;
                assert_eq!(rows.len(), 1);
                assert_eq!(rows[0].record.status, "complete");
                assert_eq!(rows[0].record.file_name, "published.txt");
                assert_failures(0, 0, 1);
                Ok(())
            },
        )
    }

    fn record(target: &Target) -> TransferHistoryRecord {
        let device_id = target.history_device_id();
        TransferHistoryRecord {
            timestamp_secs: 1,
            direction: "upload".into(),
            file_name: "sample.bin".into(),
            device_label: device_id.clone(),
            device_id,
            size_bytes: 1,
            elapsed_secs: 0,
            status: "complete".into(),
            local_path: String::new(),
            remote_path: String::new(),
        }
    }

    #[test]
    fn empty_saved_label_preserves_the_history_device_id() -> Result<(), Box<dyn std::error::Error>>
    {
        let directory = tempfile::tempdir()?;
        let store = Store::open_in(directory.path())?;
        let target = Target::Lan("127.0.0.1:53980".parse()?);
        let state = History::default();
        state.append(0, &store, vec![record(&target)], Some(String::new()));
        state.append(0, &store, vec![record(&target)], Some("书房电脑".into()));
        let entries = store.list_transfer_history(None, 2)?;
        assert_eq!(entries[0].record.device_label, "书房电脑");
        assert_eq!(entries[1].record.device_label, entries[1].record.device_id);
        Ok(())
    }

    #[test]
    fn partial_failure_and_clear_fence_inflight_history() -> Result<(), Box<dyn std::error::Error>>
    {
        let state = History::default();
        let directory = tempfile::tempdir()?;
        let store = Store::open_in(directory.path())?;
        let target = Target::Lan("127.0.0.1:53980".parse()?);
        let mut invalid = record(&target);
        invalid.status = "invalid".into();
        state.append(
            0,
            &store,
            vec![record(&target), invalid, record(&target)],
            None,
        );
        assert_eq!(state.failures().invalid, 1);
        assert_eq!(store.transfer_history_count()?, 2);
        state.clear(&store)?;
        state.append(0, &store, vec![record(&target)], None);
        assert_eq!(state.failures().invalid, 0);
        assert_eq!(store.transfer_history_count()?, 0);
        state.append(1, &store, vec![record(&target)], None);
        assert_eq!(store.transfer_history_count()?, 1);
        Ok(())
    }

    #[test]
    fn finishing_history_outside_tokio_does_not_panic() {
        let target = Target::Lan("127.0.0.1:53980".parse().unwrap());
        assert!(Handle::try_current().is_err());
        let before = HISTORY.failures().runtime;
        persist_history(generation(), target.clone(), vec![record(&target)]);
        assert!(HISTORY.failures().runtime > before);
    }
}
