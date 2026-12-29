use crate::{
    DeviceId, Service,
    api::{Access, Api, Fault},
    store::Operation,
};
use axum::{
    extract::{
        WebSocketUpgrade,
        ws::{Message, WebSocket},
    },
    response::Response,
};
use serde_json::{Value, json};
use std::{
    sync::Arc,
    time::{Duration, SystemTime, UNIX_EPOCH},
};
use tokio::sync::mpsc;

pub struct Watcher {
    session: String,
    send: mpsc::Sender<Value>,
}

impl Service {
    fn retain_watchers(&self, user: &str, mut keep: impl FnMut(&Watcher) -> bool) {
        if let Ok(mut live) = self.live.lock()
            && let Some(watchers) = live.user_watchers.get_mut(user)
        {
            watchers.retain(|w| !w.send.is_closed() && keep(w));
            if watchers.is_empty() {
                live.user_watchers.remove(user);
            }
        }
    }

    pub fn notify(&self, user: &str, event: Value) {
        // Disconnect slow readers; a fresh snapshot on reconnect restores state.
        self.retain_watchers(user, |w| w.send.try_send(event.clone()).is_ok());
    }

    pub fn close_sessions(&self, user: &str, session: Option<&str>, keep_current: bool) {
        self.retain_watchers(user, |w| {
            session.is_some_and(|s| (w.session == s) == keep_current)
        });
    }

    pub fn binding_changed(&self, user: &str, device: &str, action: &str) {
        self.notify(
            user,
            json!({"type":"device_binding_changed","device_id":device,"action":action}),
        );
    }

    pub fn presence_changed(&self, device: &DeviceId, online: bool) {
        if let Some(owner) = self.registry.owner(device) {
            self.notify(
                &owner,
                json!({
                    "type": "device_presence",
                    "device_id": device.to_string(),
                    "online": online,
                    "last_seen_at": now(),
                }),
            );
        }
    }
}

fn now() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs() as i64
}

struct Subscription {
    service: Arc<Service>,
    user: String,
    receiver: mpsc::Receiver<Value>,
}

impl Drop for Subscription {
    fn drop(&mut self) {
        self.receiver.close();
        self.service.retain_watchers(&self.user, |_| true);
    }
}

pub async fn upgrade(access: Access, ws: WebSocketUpgrade) -> Api<Response> {
    let p = access.run(Operation::Read, |_, p| Ok(p)).await?;
    let (send, receiver) = mpsc::channel(32);
    {
        let mut live = access.service.live.lock().map_err(|_| Fault::busy())?;
        if live.user_watchers.len() >= 4096 {
            return Err(Fault::limited());
        }
        let watchers = live.user_watchers.entry(p.user.clone()).or_default();
        if watchers.len() >= 16 {
            return Err(Fault::limited());
        }
        watchers.push(Watcher {
            session: p.session,
            send,
        });
    }
    let sub = Subscription {
        service: access.service.clone(),
        user: p.user,
        receiver,
    };
    // Cover logout or a ban between authorization and installing the sender.
    access.run(Operation::Read, |_, _| Ok(())).await?;
    Ok(ws
        .max_frame_size(4096)
        .max_message_size(4096)
        .on_upgrade(move |socket| run(socket, sub, p.expires)))
}

async fn run(mut socket: WebSocket, mut sub: Subscription, expires: i64) {
    let mut shutdown = sub.service.shutdown.subscribe();
    let mut interval = tokio::time::interval(Duration::from_secs(20));
    let mut last_activity = tokio::time::Instant::now();
    let deadline = tokio::time::sleep(Duration::from_secs((expires - now()).max(0) as u64));
    tokio::pin!(deadline);
    loop {
        let next = tokio::select! {
            _ = shutdown.wait_for(|stop| *stop) => break,
            _ = &mut deadline => break,
            message = socket.recv() => match message {
                Some(Ok(Message::Ping(_) | Message::Pong(_))) => {
                    last_activity = tokio::time::Instant::now();
                    continue;
                }
                _ => break,
            },
            _ = interval.tick() => {
                if last_activity.elapsed() >= Duration::from_secs(60) { break; }
                Message::Ping(Default::default())
            },
            event = sub.receiver.recv() => match event {
                Some(value) => Message::Text(value.to_string().into()),
                None => break,
            }
        };
        if !matches!(
            tokio::time::timeout(Duration::from_secs(3), socket.send(next)).await,
            Ok(Ok(()))
        ) {
            break;
        }
    }
    let _ = tokio::time::timeout(Duration::from_secs(1), socket.send(Message::Close(None))).await;
}
