//! A single stdout owner keeps blocking writes off the session runtime.
use std::{
    io::{self, Write},
    sync::{Mutex, OnceLock},
    time::Duration,
};

use serde_json::Value;
use tokio::{
    sync::{mpsc, oneshot},
    task::JoinHandle,
};

const CAPACITY: usize = 256;
const RESERVED: usize = 32;
static OUTPUT: OnceLock<Option<Output>> = OnceLock::new();

enum Line {
    Event(Value),
    Drain(oneshot::Sender<()>),
}

struct Output {
    sender: mpsc::Sender<Line>,
    // Some producers report from synchronous callbacks (including Drop).
    // Serialize concurrent slow-path sends even if their tasks run out of order.
    tail: Mutex<Option<JoinHandle<()>>>,
}

impl Output {
    fn start(mut writer: impl Write + Send + 'static) -> io::Result<Self> {
        let (sender, mut lines) = mpsc::channel(CAPACITY);
        std::thread::Builder::new()
            .name("nexdesk-events".into())
            .spawn(move || {
                while let Some(line) = lines.blocking_recv() {
                    match line {
                        Line::Event(event) => {
                            if writeln!(writer, "{event}")
                                .and_then(|()| writer.flush())
                                .is_err()
                            {
                                break;
                            }
                        }
                        Line::Drain(done) => {
                            let _ = done.send(());
                        }
                    }
                }
            })?;
        Ok(Self {
            sender,
            tail: Mutex::default(),
        })
    }

    fn push(&self, line: Line) {
        let progress = matches!(&line, Line::Event(event)
            if event["event"] == "file_transfer_activity" && event["phase"] == "progress");
        // Progress never waits for a producer or for stdout, and concurrent
        // producers cannot race each other past the reserved slots.
        if progress {
            if let Ok(tail) = self.tail.try_lock()
                && tail.as_ref().is_none_or(|task| task.is_finished())
                && self.sender.capacity() > RESERVED
            {
                let _ = self.sender.try_send(line);
            }
            return;
        }
        if self.sender.is_closed() {
            return;
        }
        let Ok(mut tail) = self.tail.lock() else {
            return;
        };
        let line = if tail.as_ref().is_some_and(|task| !task.is_finished()) {
            line
        } else {
            match self.sender.try_send(line) {
                Ok(()) | Err(mpsc::error::TrySendError::Closed(_)) => return,
                Err(mpsc::error::TrySendError::Full(line)) => line,
            }
        };
        // Only a burst of required events can exhaust the reserve. Producers
        // wait asynchronously for room before admitting the next operation.
        let Ok(runtime) = tokio::runtime::Handle::try_current() else {
            return;
        };
        let previous = tail.take();
        let sender = self.sender.clone();
        *tail = Some(runtime.spawn(async move {
            if let Some(previous) = previous {
                let _ = previous.await;
            }
            let _ = sender.send(line).await;
        }));
    }

    async fn drain(&self) {
        let (done, wait) = oneshot::channel();
        self.push(Line::Drain(done));
        let _ = wait.await;
    }
}

pub(crate) fn report(event: Value) {
    if let Some(output) = OUTPUT.get_or_init(|| Output::start(io::stdout()).ok()) {
        output.push(Line::Event(event));
    }
}

// Progress alone can never consume the reserve. Do not retain an unbounded
// sequence of reliable sends when the receiver stops consuming events.
pub(crate) async fn ready() {
    if let Some(Some(output)) = OUTPUT.get()
        && output.sender.capacity() == 0
    {
        let _ = output.sender.reserve().await;
    }
}

pub(crate) async fn drain() {
    if let Some(Some(output)) = OUTPUT.get() {
        // A parent that no longer reads stdout must not prevent process exit.
        let _ = tokio::time::timeout(Duration::from_secs(2), output.drain()).await;
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    use std::sync::Arc;

    struct PausedPipe {
        entered: Option<oneshot::Sender<()>>,
        resume: std::sync::mpsc::Receiver<()>,
        bytes: Arc<Mutex<Vec<u8>>>,
    }

    impl Write for PausedPipe {
        fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
            if let Some(entered) = self.entered.take() {
                let _ = entered.send(());
                self.resume
                    .recv_timeout(Duration::from_secs(5))
                    .map_err(io::Error::other)?;
            }
            self.bytes
                .lock()
                .map_err(|_| io::Error::other("writer"))?
                .write(buf)
        }
        fn flush(&mut self) -> io::Result<()> {
            Ok(())
        }
    }

    #[tokio::test]
    async fn stalled_stdout_drops_progress_but_retains_control_and_terminal_order()
    -> Result<(), Box<dyn std::error::Error>> {
        let (entered, blocked) = oneshot::channel();
        let (resume, wait) = std::sync::mpsc::channel();
        let bytes = Arc::new(Mutex::new(Vec::new()));
        let output = Output::start(PausedPipe {
            entered: Some(entered),
            resume: wait,
            bytes: bytes.clone(),
        })?;
        output.push(Line::Event(json!({"event":"ready"})));
        blocked.await?;
        for _ in 0..(CAPACITY * 4) {
            output.push(Line::Event(
                json!({"event":"file_transfer_activity","phase":"progress"}),
            ));
        }
        assert_eq!(output.sender.capacity(), RESERVED);
        for id in 0..RESERVED {
            output.push(Line::Event(json!({"event":"active","id":id})));
        }
        for phase in ["complete", "canceled"] {
            output.push(Line::Event(
                json!({"event":"file_transfer_activity","phase":phase}),
            ));
        }
        tokio::task::yield_now().await;
        resume.send(())?;
        tokio::time::timeout(Duration::from_secs(2), output.drain()).await?;
        let written = bytes
            .lock()
            .map_err(|_| io::Error::other("reader"))?
            .clone();
        let events = std::str::from_utf8(&written)?
            .lines()
            .map(serde_json::from_str::<Value>)
            .collect::<Result<Vec<_>, _>>()?;
        assert_eq!(events.len(), CAPACITY + 3);
        assert_eq!(events[0]["event"], "ready");
        assert_eq!(events[CAPACITY]["id"], RESERVED - 1);
        assert_eq!(events[CAPACITY + 1]["phase"], "complete");
        assert_eq!(events[CAPACITY + 2]["phase"], "canceled");
        Ok(())
    }

    #[tokio::test]
    async fn a_closed_stdout_stops_the_writer_and_releases_waiters()
    -> Result<(), Box<dyn std::error::Error>> {
        let (entered, blocked) = oneshot::channel();
        let (resume, wait) = std::sync::mpsc::channel();
        drop(resume);
        let output = Output::start(PausedPipe {
            entered: Some(entered),
            resume: wait,
            bytes: Arc::default(),
        })?;
        output.push(Line::Event(json!({"event":"ready"})));
        blocked.await?;
        tokio::time::timeout(Duration::from_secs(2), output.sender.closed()).await?;
        output.push(Line::Event(json!({"event":"ended"})));
        output.drain().await;
        Ok(())
    }
}
