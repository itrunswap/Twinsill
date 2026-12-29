use crate::{
    Service,
    api::{self, Access, Api, Fault, Input, Source, hash, text, token},
    credentials,
    store::{ACCESS_SECONDS, Client, NewAccount, Operation::*, REFRESH_SECONDS, Session, Wrapped},
    token_bytes,
};
use axum::{
    Extension, Json, Router,
    body::Bytes,
    extract::{Path, Query, State},
    http::{HeaderMap, HeaderValue, header},
    response::{IntoResponse, Response},
    routing::{delete, get, post},
};
use serde::Deserialize;
use serde_json::{Value, json};
use std::sync::Arc;

pub fn routes() -> Router<Arc<Service>> {
    Router::new()
        .route("/config", get(config))
        .route("/register", post(register))
        .route("/login", post(login))
        .route("/refresh", post(refresh))
        .route("/logout", post(logout))
        .route("/change-password", post(change_password))
        .route("/reset-password", post(reset_password))
        .route("/sessions", get(sessions))
        .route("/sessions/{id}", delete(revoke))
        .route("/device/start", post(start))
        .route("/device/lookup", get(lookup))
        .route("/device/{id}/poll", get(poll))
        .route("/device/{id}/approve", post(approve))
}

async fn config(State(service): State<Arc<Service>>) -> Api<Json<Value>> {
    let settings = service.registry.run(Read, |db| db.settings()).await?;
    let mode = service.live.lock().map_err(|_| Fault::busy())?.mode;
    Ok(Json(json!({
        "auth_mode": mode,
        "registration_mode": settings["registration_mode"],
        "latest_client_ver": settings["latest_client_ver"],
        "min_client_ver": settings["min_client_ver"],
    })))
}

struct Tokens {
    access: String,
    refresh: String,
}

impl Tokens {
    fn new() -> Api<Self> {
        Ok(Self {
            access: token()?,
            refresh: token()?,
        })
    }

    fn session(&self) -> Session {
        Session {
            access_hash: hash(&self.access),
            refresh_hash: hash(&self.refresh),
        }
    }

    fn response(self, service: &Service, mut data: Value) -> Api<Response> {
        data["access_token"] = self.access.as_str().into();
        data["refresh_token"] = self.refresh.as_str().into();
        data["expires_in"] = ACCESS_SECONDS.into();
        cookies(service, data, &self.access, &self.refresh)
    }
}

fn cookies(service: &Service, data: Value, access: &str, refresh: &str) -> Api<Response> {
    let mut response = Json(data).into_response();
    let secure = if service.origin.as_str().starts_with("https://") {
        "; Secure"
    } else {
        ""
    };
    for (kind, value, path, seconds) in [
        ("access", access, "/api/v1", ACCESS_SECONDS),
        ("refresh", refresh, "/api/v1/auth", REFRESH_SECONDS),
    ] {
        let age = if value.is_empty() { 0 } else { seconds };
        let cookie = format!(
            "nexdesk_{kind}={value}; Path={path}; Max-Age={age}; HttpOnly; SameSite=Lax{secure}"
        );
        response.headers_mut().append(
            header::SET_COOKIE,
            HeaderValue::from_str(&cookie).map_err(|_| Fault::busy())?,
        );
    }
    Ok(response)
}

fn address(email: &str) -> Api<String> {
    let email = email.trim().to_lowercase();
    text(&email, 254)?;
    if !email
        .split_once('@')
        .is_some_and(|(a, b)| !a.is_empty() && !b.is_empty() && !b.contains('@'))
        || email.chars().any(char::is_whitespace)
    {
        return Err(Fault::invalid());
    }
    Ok(email)
}

#[derive(Deserialize)]
struct ClientInfo {
    client_kind: Option<String>,
    client_label: Option<String>,
}

impl ClientInfo {
    fn into_client(self, source: Source) -> Api<Client> {
        let client = Client {
            client_kind: self.client_kind.unwrap_or_else(|| "web".into()),
            client_label: self.client_label.unwrap_or_else(|| "Web".into()),
            ip_masked: source.masked(),
        };
        client.validate()?;
        Ok(client)
    }
}

#[derive(Deserialize)]
struct Registration {
    email: String,
    display_name: String,
    password: String,
    invite_code: Option<String>,
    #[serde(flatten)]
    vault: Wrapped,
    #[serde(flatten)]
    client: ClientInfo,
}

async fn register(
    State(service): State<Arc<Service>>,
    Extension(source): Extension<Source>,
    Input(form): Input<Registration>,
) -> Api<Response> {
    let email = address(&form.email)?;
    text(&form.display_name, 128)?;
    form.vault.validate(true)?;
    let client = form.client.into_client(source)?;
    let account = NewAccount {
        email,
        display_name: form.display_name,
        password_hash: credentials::password_hash(form.password).await?,
        invite: form.invite_code,
        vault: form.vault,
    };
    let tokens = Tokens::new()?;
    let session = tokens.session();
    let user = service
        .registry
        .run(Write, move |db| {
            let id = db.register_user(account)?;
            db.issue(&id, &client, &session)?;
            db.user(&id)
        })
        .await?;
    tokens.response(&service, json!({"user":user}))
}

#[derive(Deserialize)]
struct Login {
    email: String,
    password: String,
    #[serde(flatten)]
    client: ClientInfo,
}

async fn login(
    State(service): State<Arc<Service>>,
    Extension(source): Extension<Source>,
    Input(form): Input<Login>,
) -> Api<Response> {
    let email = address(&form.email)?;
    let client = form.client.into_client(source)?;
    let lookup = email.clone();
    let saved = service
        .registry
        .run(Read, move |db| db.password(&lookup))
        .await?;
    let verified = credentials::verify(form.password, saved).await?;
    let tokens = Tokens::new()?;
    let session = tokens.session();
    let result = service
        .registry
        .run(Write, move |db| {
            let (id, vault) = db.login(&email, &verified)?;
            db.issue(&id, &client, &session)?;
            Ok(json!({"user":db.user(&id)?,"vault":vault}))
        })
        .await?;
    tokens.response(&service, result)
}

#[derive(Deserialize)]
struct Refresh {
    refresh_token: Option<String>,
}

async fn refresh(
    State(service): State<Arc<Service>>,
    headers: HeaderMap,
    body: Bytes,
) -> Api<Response> {
    let supplied = if body.is_empty() {
        None
    } else {
        serde_json::from_slice::<Refresh>(&body)
            .map_err(|_| Fault::invalid())?
            .refresh_token
    };
    let raw = supplied
        .as_deref()
        .or_else(|| api::cookie(&headers, "nexdesk_refresh"))
        .ok_or_else(Fault::unauthorized)?;
    token_bytes::<32>(raw).ok_or_else(Fault::unauthorized)?;
    let digest = hash(raw);
    let tokens = Tokens::new()?;
    let session = tokens.session();
    let listeners = service.clone();
    let (_, user) = service
        .registry
        .run_then(
            Write,
            move |db| {
                let p = db.rotate(&digest, &session)?;
                let user = db.user(&p.user)?;
                Ok((p, user))
            },
            move |(p, _)| listeners.close_sessions(&p.user, Some(&p.session), false),
        )
        .await?;
    tokens.response(&service, json!({"user":user}))
}

async fn logout(access: Access) -> Api<Response> {
    access
        .run_then(
            Write,
            |db, p| {
                db.revoke_session(&p.user, &p.session)?;
                Ok(p)
            },
            |s, p| s.close_sessions(&p.user, Some(&p.session), false),
        )
        .await?;
    cookies(&access.service, json!({"ok":true}), "", "")
}

#[derive(Deserialize)]
struct PasswordChange {
    #[serde(alias = "current_password")]
    old_password: String,
    new_password: String,
    #[serde(default, alias = "revoke_others")]
    revoke_other_sessions: bool,
    #[serde(flatten)]
    vault: Wrapped,
}

async fn change_password(access: Access, Input(form): Input<PasswordChange>) -> Api<Json<Value>> {
    form.vault.validate(false)?;
    let current = access.run(Read, |db, p| db.current_hash(&p.user)).await?;
    let verified = credentials::verify(form.old_password, Some(current)).await?;
    let next = credentials::password_hash(form.new_password).await?;
    let revoke = form.revoke_other_sessions;
    access
        .run_then(
            Write,
            move |db, p| {
                db.change_password(&p, &verified, &next, form.vault, revoke)?;
                Ok(p)
            },
            move |s, p| {
                if revoke {
                    s.close_sessions(&p.user, Some(&p.session), true);
                }
            },
        )
        .await?;
    Ok(Json(json!({"ok":true})))
}

#[derive(Deserialize)]
struct PasswordReset {
    email: String,
    reset_code: String,
    new_password: String,
    #[serde(flatten)]
    vault: Wrapped,
    #[serde(flatten)]
    client: ClientInfo,
}

async fn reset_password(
    State(service): State<Arc<Service>>,
    Extension(source): Extension<Source>,
    Input(form): Input<PasswordReset>,
) -> Api<Response> {
    let email = address(&form.email)?;
    token_bytes::<24>(&form.reset_code).ok_or_else(Fault::unauthorized)?;
    let digest = hash(&form.reset_code);
    form.vault.validate(true)?;
    if form.vault.vault_kdf_ver.is_none() {
        return Err(Fault::invalid());
    }
    let client = form.client.into_client(source)?;
    let next = credentials::password_hash(form.new_password).await?;
    let tokens = Tokens::new()?;
    let session = tokens.session();
    let listeners = service.clone();
    let (_, user) = service
        .registry
        .run_then(
            Write,
            move |db| {
                let id = db.reset_password(&email, &digest, &next, form.vault)?;
                db.issue(&id, &client, &session)?;
                let user = db.user(&id)?;
                Ok((id, user))
            },
            move |(id, _)| listeners.close_sessions(id, None, false),
        )
        .await?;
    tokens.response(&service, json!({"user":user}))
}

async fn sessions(access: Access) -> Api<Json<Value>> {
    access
        .run(Read, |db, p| {
            Ok(Json(
                json!({"sessions":db.sessions(&p.user)?,"current_session_id":p.session}),
            ))
        })
        .await
}

async fn revoke(access: Access, Path(id): Path<String>) -> Api<Json<Value>> {
    access
        .run_then(
            Write,
            move |db, p| {
                db.revoke_session(&p.user, &id)?;
                Ok((p.user, id))
            },
            |s, (user, id)| s.close_sessions(user, Some(id), false),
        )
        .await?;
    Ok(Json(json!({"ok":true})))
}

#[derive(Deserialize)]
struct Start {
    kind: String,
    client_label: String,
    ephemeral_pubkey: Option<String>,
}

async fn start(State(service): State<Arc<Service>>, Input(form): Input<Start>) -> Api<Json<Value>> {
    if !matches!(form.kind.as_str(), "web_qr" | "cli_device") {
        return Err(Fault::invalid());
    }
    text(&form.client_label, 128)?;
    if let Some(key) = &form.ephemeral_pubkey {
        text(key, 1024)?;
    }
    service
        .registry
        .run(Write, move |db| {
            db.start_flow(&form.kind, &form.client_label, form.ephemeral_pubkey)
                .map(Json)
        })
        .await
}

#[derive(Deserialize)]
struct Lookup {
    code_id: Option<String>,
    user_code: Option<String>,
}

async fn lookup(access: Access, Query(query): Query<Lookup>) -> Api<Json<Value>> {
    let code = match (&query.code_id, &query.user_code) {
        (Some(code), None) | (None, Some(code)) => code,
        _ => return Err(Fault::invalid()),
    };
    text(code, 128)?;
    access
        .run(Read, move |db, _| {
            db.lookup_flow(query.code_id.as_deref(), query.user_code.as_deref())
                .map(Json)
        })
        .await
}

#[derive(Deserialize)]
struct Approve {
    user_code: Option<String>,
    sealed_avk: Option<String>,
}

async fn approve(
    access: Access,
    Path(id): Path<String>,
    Input(form): Input<Approve>,
) -> Api<Json<Value>> {
    if let Some(sealed) = &form.sealed_avk {
        text(sealed, 8192)?;
    }
    access
        .run(Write, move |db, p| {
            db.approve(&p.user, &id, form.user_code, form.sealed_avk)
        })
        .await?;
    Ok(Json(json!({"ok":true})))
}

async fn poll(
    State(service): State<Arc<Service>>,
    Path(id): Path<String>,
    Extension(source): Extension<Source>,
) -> Api<Response> {
    let tokens = Tokens::new()?;
    let session = tokens.session();
    let data = service
        .registry
        .run(Write, move |db| db.poll(&id, &source.masked(), &session))
        .await?;
    if data["status"] == "approved" {
        tokens.response(&service, data)
    } else {
        Ok(Json(data).into_response())
    }
}
