//! Split a single desktop clipboard call into a bounded window of ordered
//! collaboration RPCs. Only the version and total size are kept between calls.
use std::{sync::atomic::Ordering::Relaxed, time::Duration};

use nexdesk_platform::ClipboardFormat;
use nexdesk_session::collaboration::{
    CLIPBOARD_PNG_CHUNK as CHUNK, CLIPBOARD_PNG_LIMIT as LIMIT, CLIPBOARD_PNG_WINDOW as WINDOW,
    Problem, Reply, Request, decode_png_chunk,
};
use serde_json::{Value, json};
use tokio::sync::Mutex;

use super::{CallError, Context, Link};

const BATCH: usize = CHUNK * WINDOW;
const DEADLINE: Duration = Duration::from_secs(8);

#[derive(Default)]
pub(super) struct Transfer {
    // Serialize batches on one attachment. A reconnect starts with no cached size.
    download: Mutex<Option<(u64, usize)>>,
}

impl Transfer {
    pub(super) async fn run(&self, context: &Context, link: &Link, request: Request) -> Value {
        let Ok(mut download) = self.download.try_lock() else {
            return error(Problem::Busy);
        };
        let previous = download.take();
        let work = async {
            match request {
                Request::ClipboardPngFetch { version, offset } => {
                    let known = previous
                        .filter(|(v, _)| *v == version)
                        .map(|(_, size)| size);
                    fetch(context, link, version, offset, known).await
                }
                Request::ClipboardPngPush {
                    version,
                    transfer,
                    offset,
                    data,
                    finish,
                } => {
                    let (parts, end) =
                        split(version, transfer, offset, &data, finish).map_err(error)?;
                    let mut replies = batch(context, link, parts).await?;
                    let last = replies.pop().ok_or_else(|| error(Problem::Invalid))?;
                    let valid = match last {
                        Reply::ClipboardMediaState {
                            format: ClipboardFormat::Png,
                            version: next,
                            size,
                        } => finish && next != 0 && next != version && size == end as i32,
                        Reply::Ok => !finish,
                        _ => false,
                    };
                    if !valid || !replies.iter().all(|reply| matches!(reply, Reply::Ok)) {
                        return Err(error(Problem::Invalid));
                    }
                    Ok(last)
                }
                _ => Err(error(Problem::Invalid)),
            }
        };
        match tokio::time::timeout(DEADLINE, work).await {
            Ok(Ok(reply)) => {
                if let Reply::ClipboardPngChunk { version, size, .. } = reply {
                    *download = Some((version, size));
                }
                json!({"ok":reply})
            }
            Ok(Err(failure)) => failure,
            Err(_) => json!({"error":"timeout"}),
        }
    }
}

fn split(
    version: u64,
    transfer: u64,
    offset: usize,
    data: &str,
    finish: bool,
) -> Result<(Vec<Request>, usize), Problem> {
    if version == 0 || transfer == 0 || data.is_empty() || data.len() > BATCH / 3 * 4 {
        return Err(Problem::Invalid);
    }
    let mut requests = Vec::with_capacity(WINDOW);
    // CHUNK is divisible by three, so only the last part can have padding.
    let mut parts = data.as_bytes().chunks(CHUNK / 3 * 4).peekable();
    let mut position = offset;
    while let Some(part) = parts.next() {
        let part = std::str::from_utf8(part).map_err(|_| Problem::Invalid)?;
        let len = decode_png_chunk(part)?.len();
        let last = parts.peek().is_none();
        if (!last && len != CHUNK) || position > LIMIT - len {
            return Err(Problem::Invalid);
        }
        requests.push(Request::ClipboardPngPush {
            version,
            transfer,
            offset: position,
            data: part.to_owned(),
            finish: finish && last,
        });
        position += len;
    }
    Ok((requests, position))
}

async fn fetch(
    context: &Context,
    link: &Link,
    version: u64,
    offset: usize,
    mut total: Option<usize>,
) -> Result<Reply, Value> {
    if version == 0 || offset >= total.unwrap_or(LIMIT) {
        return Err(error(Problem::Invalid));
    }
    let mut position = offset;
    let mut data = String::new();
    // The first response establishes the size without a speculative read
    // past EOF. Subsequent calls can send the entire window at once.
    loop {
        let end = total.unwrap_or(offset + 1).min(offset + BATCH);
        let requests = (position..end)
            .step_by(CHUNK)
            .map(|offset| Request::ClipboardPngFetch { version, offset })
            .collect();
        for reply in batch(context, link, requests).await? {
            let Reply::ClipboardPngChunk {
                version: returned,
                size,
                data: part,
            } = reply
            else {
                return Err(error(Problem::Invalid));
            };
            if returned != version
                || total.is_some_and(|previous| size != previous)
                || size > LIMIT
                || position >= size
                || decode_png_chunk(&part).map_err(error)?.len() != (size - position).min(CHUNK)
            {
                return Err(error(Problem::Invalid));
            }
            total = Some(size);
            data.push_str(&part);
            position += (size - position).min(CHUNK);
        }
        let size = total.ok_or_else(|| error(Problem::Invalid))?;
        if position == size || position == offset + BATCH {
            return Ok(Reply::ClipboardPngChunk {
                version,
                size,
                data,
            });
        }
    }
}

async fn batch(
    context: &Context,
    link: &Link,
    requests: Vec<Request>,
) -> Result<Vec<Reply>, Value> {
    let mut pending = Vec::with_capacity(requests.len());
    for request in requests {
        if !link.clipboard_media.load(Relaxed) {
            return Err(error(Problem::Unsupported));
        }
        pending.push(
            link.remote
                .submit(context.next(), Vec::new(), &request, DEADLINE)
                .await
                .map_err(rpc_error)?,
        );
    }
    let mut replies = Vec::with_capacity(pending.len());
    for pending in pending {
        let (reply, body) = pending
            .receive::<Result<Reply, Problem>>()
            .await
            .map_err(rpc_error)?;
        if !link.clipboard_media.load(Relaxed) {
            return Err(error(Problem::Unsupported));
        }
        if !body.is_empty() {
            return Err(error(Problem::Invalid));
        }
        replies.push(reply.map_err(error)?);
    }
    Ok(replies)
}

fn error(problem: Problem) -> Value {
    match problem {
        Problem::Invalid => json!({"error":"clipboard_invalid"}),
        _ => json!({"error":problem}),
    }
}

fn rpc_error(failure: CallError) -> Value {
    match failure {
        CallError::Lost => json!({"error":"disconnected"}),
        CallError::Timeout => json!({"error":"timeout"}),
        CallError::Invalid => error(Problem::Invalid),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::collaboration::{REPLY_LIMIT, parse_operation};
    use crate::rpc::test_pipe::{TestPeer, pair};
    use nexdesk_session::{
        collaboration::{Capabilities, encode_png_chunk},
        control::SessionSecurity,
    };
    use std::sync::Arc;

    fn setup() -> (Arc<Context>, TestPeer) {
        let (context, _commands) = Context::new(None);
        let (rpc, peer) = pair(12);
        context.set_test_files(rpc, Capabilities::CLIPBOARD);
        context.note_session_security(Some(SessionSecurity {
            clipboard_sync: Some(true),
            clipboard_media: Some(true),
            ..SessionSecurity::default()
        }));
        (context, peer)
    }

    async fn call(context: &Context, request: Request) -> Value {
        context
            .remote(context.next(), context.link().unwrap(), request, false, 0)
            .await
    }

    fn push(data: String) -> Request {
        Request::ClipboardPngPush {
            version: 11,
            transfer: 3,
            offset: 0,
            data,
            finish: true,
        }
    }

    fn get(offset: usize) -> Request {
        Request::ClipboardPngFetch {
            version: 11,
            offset,
        }
    }

    #[tokio::test]
    async fn clipboard_media_never_reaches_a_text_only_or_ungranted_link() {
        let (context, mut peer) = setup();
        // The first generation of media-capable hosts would close the
        // channel on an unknown request. Require the specific opt-in.
        assert_eq!(
            call(&context, Request::ClipboardTextProbe { version: 11 }).await,
            error(Problem::Unsupported)
        );
        assert!(peer.requests.try_recv().is_err());
        for security in [
            None,
            Some(SessionSecurity {
                clipboard_sync: Some(true),
                ..SessionSecurity::default()
            }),
            Some(SessionSecurity {
                clipboard_media: Some(false),
                ..SessionSecurity::default()
            }),
        ] {
            context.note_session_security(security);
            for request in [Request::ClipboardMediaProbe, get(0), push("YQ==".into())] {
                assert_eq!(call(&context, request).await, error(Problem::Unsupported));
            }
            assert!(peer.requests.try_recv().is_err());
        }
        let (rpc, mut peer) = pair(1);
        context.set_test_files(rpc, Capabilities::default());
        context.note_session_security(Some(SessionSecurity {
            clipboard_media: Some(true),
            ..SessionSecurity::default()
        }));
        for request in [Request::ClipboardMediaProbe, get(0), push("YQ==".into())] {
            assert_eq!(call(&context, request).await, error(Problem::Denied));
        }
        assert!(peer.requests.try_recv().is_err());
    }

    #[test]
    fn clipboard_ffi_budget_allows_only_bounded_png_batches() {
        let data = encode_png_chunk(&vec![255; BATCH]);
        let operation =
            |request| serde_json::to_vec(&json!({"operation":"remote","request":request})).unwrap();
        assert!(parse_operation(&operation(push(data.clone()))).is_some());
        assert!(
            parse_operation(&operation(Request::ClipboardWrite { text: data.clone() })).is_none()
        );
        assert!(split(1, 1, LIMIT - BATCH, &data, true).is_ok());
        for (offset, data) in [
            (LIMIT - BATCH + 1, data.clone()),
            (0, format!("{data}AAAA")),
            (usize::MAX, "YQ==".into()),
            (0, format!("{}YQ==", encode_png_chunk(&vec![0; CHUNK - 1]))),
        ] {
            assert!(matches!(
                split(1, 1, offset, &data, true),
                Err(Problem::Invalid)
            ));
        }
    }

    #[tokio::test]
    async fn clipboard_upload_pipelines_in_order_and_finishes_only_on_the_last_chunk() {
        let (context, mut peer) = setup();
        let bytes = vec![7; BATCH - 2];
        let (result, ()) = tokio::join!(call(&context, push(encode_png_chunk(&bytes))), async {
            let mut ids = Vec::new();
            let mut received = Vec::new();
            for i in 0..WINDOW {
                let (id, request, body) = peer.request::<Request>().await;
                assert!(body.is_empty());
                let Request::ClipboardPngPush {
                    version: 11,
                    transfer: 3,
                    offset,
                    data,
                    finish,
                } = request
                else {
                    panic!("PNG upload required");
                };
                assert_eq!(offset, received.len());
                assert_eq!(finish, i + 1 == WINDOW);
                received.extend_from_slice(&decode_png_chunk(&data).unwrap());
                ids.push((id, finish));
            }
            assert_eq!(bytes, received);
            for (id, finish) in ids.into_iter().rev() {
                let reply = if finish {
                    Reply::ClipboardMediaState {
                        version: 12,
                        format: ClipboardFormat::Png,
                        size: bytes.len() as i32,
                    }
                } else {
                    Reply::Ok
                };
                peer.respond(id, &Ok::<_, Problem>(reply), vec![]).await;
            }
        });
        assert_eq!(
            result,
            json!({"ok":{"kind":"clipboard_media_state","version":12,"format":"png","size":bytes.len()}})
        );
    }

    #[tokio::test]
    async fn clipboard_fetch_assembles_out_of_order_replies_and_avoids_reads_past_eof() {
        let (context, mut peer) = setup();
        let bytes = (0..(BATCH * 2 - 1))
            .map(|n| (n / CHUNK) as u8)
            .collect::<Vec<_>>();
        for start in [0, BATCH] {
            let (result, ()) = tokio::join!(call(&context, get(start)), async {
                let mut position = start;
                while position < start + BATCH {
                    let mut pending = Vec::new();
                    let count = if position == 0 {
                        1
                    } else {
                        (start + BATCH - position) / CHUNK
                    };
                    for _ in 0..count {
                        let (id, request, body) = peer.request::<Request>().await;
                        assert!(body.is_empty());
                        assert!(
                            matches!(request, Request::ClipboardPngFetch { version: 11, offset } if offset == position)
                        );
                        let end = (position + CHUNK).min(bytes.len());
                        pending.push((
                            id,
                            Reply::ClipboardPngChunk {
                                version: 11,
                                size: bytes.len(),
                                data: encode_png_chunk(&bytes[position..end]),
                            },
                        ));
                        position += CHUNK;
                    }
                    for (id, reply) in pending.into_iter().rev() {
                        peer.respond(id, &Ok::<_, Problem>(reply), vec![]).await;
                    }
                }
            });
            assert!(serde_json::to_vec(&result).unwrap().len() < REPLY_LIMIT);
            let end = (start + BATCH).min(bytes.len());
            assert_eq!(result["ok"]["size"], bytes.len());
            assert_eq!(result["ok"]["data"], encode_png_chunk(&bytes[start..end]));
            assert!(peer.requests.try_recv().is_err());
        }
    }

    #[tokio::test(start_paused = true)]
    async fn clipboard_rejects_invalid_replies_and_frees_window_on_timeout_or_disconnect() {
        let (context, mut peer) = setup();
        for (version, size, data) in [
            (12, 1, "YQ=="),
            (11, LIMIT + 1, "YQ=="),
            (11, 2, "YQ=="),
            (11, 1, "!"),
        ] {
            let (result, ()) = tokio::join!(call(&context, get(0)), async {
                let (id, _, _) = peer.request::<Request>().await;
                let reply = Reply::ClipboardPngChunk {
                    version,
                    size,
                    data: data.into(),
                };
                peer.respond(id, &Ok::<_, Problem>(reply), vec![]).await;
            });
            assert_eq!(result, json!({"error":"clipboard_invalid"}));
        }
        let (result, ()) = tokio::join!(call(&context, get(0)), async {
            let (id, _, _) = peer.request::<Request>().await;
            peer.respond(id, &Err::<Reply, _>(Problem::ImageLimit), vec![])
                .await;
        });
        assert_eq!(result, json!({"error":"image_limit"}));
        let (result, ()) = tokio::join!(call(&context, get(0)), async {
            peer.request::<Request>().await;
            assert_eq!(call(&context, get(0)).await, error(Problem::Busy));
            tokio::time::advance(DEADLINE).await;
        });
        assert_eq!(result, json!({"error":"timeout"}));
        drop(peer);
        assert_eq!(call(&context, get(0)).await, error(Problem::Disconnected));
    }
}
