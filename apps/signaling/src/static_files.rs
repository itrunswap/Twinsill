use crate::{ServerOrigin, Service, ops_api::Ops};
use axum::{
    body::Body,
    extract::State,
    http::{Method, StatusCode, Uri, header},
    response::{IntoResponse, Response},
};
use std::{io, path::Path, sync::Arc};
use tokio::{fs, io::AsyncReadExt};
use tokio_util::io::ReaderStream;

pub async fn user(State(service): State<Arc<Service>>, method: Method, uri: Uri) -> Response {
    serve(&service.web, service.origin.as_str(), false, method, uri).await
}

pub async fn ops(State(ops): State<Arc<Ops>>, method: Method, uri: Uri) -> Response {
    let Some(root) = &ops.web else {
        return StatusCode::NOT_FOUND.into_response();
    };
    serve(root, &ops.origin, true, method, uri).await
}

async fn serve(root: &Path, origin: &str, ops: bool, method: Method, uri: Uri) -> Response {
    let raw = uri.path();
    let reserved =
        |name: &str| raw == name || raw.strip_prefix(name).is_some_and(|s| s.starts_with('/'));
    if !matches!(method, Method::GET | Method::HEAD)
        || reserved("/api")
        || reserved("/ops/api")
        || (!ops && reserved("/ops"))
        || raw.contains("//")
    {
        return StatusCode::NOT_FOUND.into_response();
    }
    let path = raw.trim_matches('/');
    let path = if path.is_empty() { "index.html" } else { path };
    if path.is_empty()
        || path.len() > 180
        || path.split('/').any(|piece| {
            piece.is_empty()
                || piece.starts_with('.')
                || !piece
                    .bytes()
                    .all(|byte| byte.is_ascii_alphanumeric() || b"_.-".contains(&byte))
        })
    {
        return StatusCode::NOT_FOUND.into_response();
    }
    let path = if path.rsplit('/').next().is_some_and(|p| !p.contains('.')) {
        if method != Method::GET {
            return StatusCode::NOT_FOUND.into_response();
        }
        "index.html"
    } else {
        path
    };
    let mime = match path.rsplit_once('.').map(|(_, extension)| extension) {
        Some("woff2") => "font/woff2",
        Some("html") => "text/html; charset=utf-8",
        Some("js") => "text/javascript; charset=utf-8",
        Some("css") => "text/css; charset=utf-8",
        Some("wasm") => "application/wasm",
        Some("svg") => "image/svg+xml",
        Some("png") => "image/png",
        Some("ico") => "image/x-icon",
        _ => return StatusCode::NOT_FOUND.into_response(),
    };
    let Ok((file, length)) = open_asset(root, path).await else {
        return StatusCode::NOT_FOUND.into_response();
    };
    let stream = Body::from_stream(ReaderStream::new(file.take(length)));
    let ws = if origin.starts_with("http://") && origin.parse::<ServerOrigin>().is_ok() {
        " ws:"
    } else {
        ""
    };
    let policy = format!(
        "default-src 'self'; connect-src 'self' wss:{ws}; font-src 'self'; script-src 'self' 'wasm-unsafe-eval'; style-src 'self' 'unsafe-inline'; media-src 'self' blob:; img-src 'self' blob:; frame-ancestors 'none'; base-uri 'none'; form-action 'self'"
    );
    let mut response = (
        [
            (header::CONTENT_TYPE, mime),
            (header::CACHE_CONTROL, "no-cache"),
            (header::X_CONTENT_TYPE_OPTIONS, "nosniff"),
            (header::CONTENT_SECURITY_POLICY, policy.as_str()),
        ],
        stream,
    )
        .into_response();
    if let Ok(length) = length.to_string().parse() {
        response
            .headers_mut()
            .insert(header::CONTENT_LENGTH, length);
    }
    response
}

pub(super) async fn open_asset(root: &Path, path: &str) -> io::Result<(fs::File, u64)> {
    let root = fs::canonicalize(root).await?;
    let target = fs::canonicalize(root.join(path)).await?;
    if !target.starts_with(&root) {
        return Err(io::ErrorKind::PermissionDenied.into());
    }
    let metadata = fs::metadata(&target).await?;
    if !metadata.is_file() || metadata.len() > 16 * 1024 * 1024 {
        return Err(io::ErrorKind::InvalidData.into());
    }
    Ok((fs::File::open(target).await?, metadata.len()))
}
