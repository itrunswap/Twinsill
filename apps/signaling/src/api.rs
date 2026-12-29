//! Shared HTTP boundaries. Credentials are resolved again inside the operation's
//! transaction, including the write that consumes a challenge or refresh token.
use crate::{
    Engine, Service, URL_SAFE_NO_PAD, check_origin, client_address, rate_limit_key, sha256,
    store::{Operation, Principal, Store},
    token_bytes,
};
use axum::{
    Json,
    extract::{ConnectInfo, FromRequest, FromRequestParts, Request, State},
    http::{HeaderMap, StatusCode, header, request::Parts},
    middleware::Next,
    response::{IntoResponse, Response},
};
use serde::de::DeserializeOwned;
use serde_json::json;
use std::{
    net::{IpAddr, SocketAddr},
    sync::Arc,
    time::{Duration, Instant},
};

pub type Api<T> = Result<T, Fault>;

#[derive(Debug)]
pub struct Fault(StatusCode, &'static str);

impl Fault {
    pub fn invalid() -> Self {
        Self(StatusCode::BAD_REQUEST, "invalid_request")
    }
    pub fn unauthorized() -> Self {
        Self::unauthorized_with("unauthorized")
    }
    pub fn unauthorized_with(reason: &'static str) -> Self {
        Self(StatusCode::UNAUTHORIZED, reason)
    }
    pub fn is_unauthorized(&self) -> bool {
        self.0 == StatusCode::UNAUTHORIZED
    }
    pub fn denied(reason: &'static str) -> Self {
        Self(StatusCode::FORBIDDEN, reason)
    }
    pub fn conflict(reason: &'static str) -> Self {
        Self(StatusCode::CONFLICT, reason)
    }
    pub fn missing() -> Self {
        Self(StatusCode::NOT_FOUND, "not_found")
    }
    pub fn busy() -> Self {
        Self(StatusCode::SERVICE_UNAVAILABLE, "unavailable")
    }
    pub fn limited() -> Self {
        Self(StatusCode::TOO_MANY_REQUESTS, "rate_limited")
    }
}

impl From<rusqlite::Error> for Fault {
    fn from(_: rusqlite::Error) -> Self {
        Self::busy()
    }
}

impl IntoResponse for Fault {
    fn into_response(self) -> Response {
        (self.0, Json(json!({"error":self.1,"code":self.1}))).into_response()
    }
}

pub struct Input<T>(pub T);
impl<T: DeserializeOwned + Send, S: Send + Sync> FromRequest<S> for Input<T> {
    type Rejection = Fault;
    async fn from_request(req: Request, state: &S) -> Api<Self> {
        let Json(input) = Json::<T>::from_request(req, state)
            .await
            .map_err(|_| Fault::invalid())?;
        Ok(Self(input))
    }
}

pub fn text(s: &str, max: usize) -> Api<()> {
    if s.trim().is_empty() || s.len() > max || s.chars().any(char::is_control) {
        return Err(Fault::invalid());
    }
    Ok(())
}

pub fn token() -> Api<String> {
    crate::random::<32>().map_err(|_| Fault::busy())
}
pub fn hash(s: &str) -> String {
    URL_SAFE_NO_PAD.encode(sha256(s.as_bytes()))
}

pub fn cookie<'a>(headers: &'a HeaderMap, name: &str) -> Option<&'a str> {
    headers
        .get_all(header::COOKIE)
        .iter()
        .filter_map(|v| v.to_str().ok())
        .flat_map(|s| s.split(';'))
        .find_map(|part| {
            let (key, value) = part.trim().split_once('=')?;
            (name == key).then_some(value)
        })
}

pub fn bearer<'a>(headers: &'a HeaderMap, name: &str) -> Option<&'a str> {
    if let Some(value) = headers.get(header::AUTHORIZATION) {
        let (kind, token) = value.to_str().ok()?.split_once(' ')?;
        kind.eq_ignore_ascii_case("Bearer").then_some(token)
    } else {
        cookie(headers, name)
    }
}

pub fn access_hash(headers: &HeaderMap) -> Option<String> {
    let token = bearer(headers, "nexdesk_access")?;
    token_bytes::<32>(token)?;
    Some(hash(token))
}

pub struct Access {
    pub service: Arc<Service>,
    pub hash: String,
}

impl FromRequestParts<Arc<Service>> for Access {
    type Rejection = Fault;
    async fn from_request_parts(parts: &mut Parts, service: &Arc<Service>) -> Api<Self> {
        Ok(Self {
            service: service.clone(),
            hash: access_hash(&parts.headers).ok_or_else(Fault::unauthorized)?,
        })
    }
}

impl Access {
    pub async fn run<T: Send + 'static>(
        &self,
        operation: Operation,
        f: impl FnOnce(&dyn Store, Principal) -> Api<T> + Send + 'static,
    ) -> Api<T> {
        self.run_then(operation, f, |_, _| {}).await
    }

    pub async fn run_then<T: Send + 'static>(
        &self,
        mode: Operation,
        task: impl FnOnce(&dyn Store, Principal) -> Api<T> + Send + 'static,
        publish: impl FnOnce(&Service, &T) + Send + 'static,
    ) -> Api<T> {
        let digest = self.hash.clone();
        let service = self.service.clone();
        self.service
            .registry
            .run_then(
                mode,
                move |db| task(db, db.authorize(&digest)?),
                move |result| publish(&service, result),
            )
            .await
    }
}

#[derive(Clone)]
pub struct Source(pub IpAddr);
impl Source {
    pub fn masked(&self) -> String {
        match self.0 {
            IpAddr::V4(ip) => {
                let [a, b, c, _] = ip.octets();
                format!("{a}.{b}.{c}.0/24")
            }
            IpAddr::V6(ip) => {
                let [a, b, c, ..] = ip.segments();
                format!("{a:x}:{b:x}:{c:x}::/48")
            }
        }
    }
}

pub fn limit(service: &Service, ip: IpAddr, ops: bool) -> Api<()> {
    let mut live = service.live.lock().map_err(|_| Fault::busy())?;
    let attempts = &mut live.auth_attempts;
    let now = Instant::now();
    while attempts
        .front()
        .is_some_and(|(_, _, at)| now.duration_since(*at) > Duration::from_secs(60))
    {
        attempts.pop_front();
    }
    let key = rate_limit_key(ip);
    if attempts.len() >= 4096
        || attempts
            .iter()
            .filter(|(source, admin, _)| *source == key && *admin == ops)
            .count()
            >= if ops { 10 } else { 40 }
    {
        return Err(Fault::limited());
    }
    attempts.push_back((key, ops, now));
    Ok(())
}

pub async fn user_boundary(
    State(service): State<Arc<Service>>,
    ConnectInfo(peer): ConnectInfo<SocketAddr>,
    mut request: Request,
    next: Next,
) -> Result<Response, StatusCode> {
    let headers = request.headers();
    check_origin(&service, headers)?;
    // An approved poll issues browser cookies even though it is a GET.
    if headers
        .get("sec-fetch-site")
        .is_some_and(|v| v != "same-origin" && v != "none")
        || (request.uri().path().ends_with("/poll")
            && headers
                .get("sec-fetch-mode")
                .is_some_and(|v| v == "navigate"))
    {
        return Err(StatusCode::FORBIDDEN);
    }
    if headers.contains_key(header::COOKIE)
        && !headers.contains_key(header::AUTHORIZATION)
        && !headers.contains_key(header::ORIGIN)
        && (!request.method().is_safe() || request.uri().path().ends_with("/ws/user"))
    {
        return Err(StatusCode::FORBIDDEN);
    }
    let ip = client_address(&service, peer, headers)?;
    if matches!(
        request.uri().path(),
        "/api/v1/auth/login"
            | "/api/v1/auth/register"
            | "/api/v1/auth/change-password"
            | "/api/v1/auth/reset-password"
            | "/api/v1/auth/device/start"
    ) && let Err(error) = limit(&service, ip, false)
    {
        return Ok(error.into_response());
    }
    request.extensions_mut().insert(Source(ip));
    let mut response = next.run(request).await;
    response.headers_mut().insert(
        header::CACHE_CONTROL,
        header::HeaderValue::from_static("no-store"),
    );
    Ok(response)
}
