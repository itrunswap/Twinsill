//! This router is served only by the separate management listener.
mod admins;

use crate::{
    Engine, Service, URL_SAFE_NO_PAD,
    api::{self, Api, Fault, Input, hash, token},
    credentials, static_files,
    store::{
        Admin, AdminLogin, Filter, Invite,
        Operation::{self, *},
        Plan, Store,
    },
    token_bytes, user_api,
};
use axum::{
    Json, Router,
    body::Bytes,
    extract::{ConnectInfo, FromRequestParts, Path, Query, Request, State},
    http::{HeaderMap, StatusCode, header, request::Parts},
    middleware::{Next, from_fn_with_state},
    response::{IntoResponse, Response},
    routing::{delete, get, patch, post},
};
use ring::hmac;
use serde::Deserialize;
use serde_json::{Value, json};
use std::{net::SocketAddr, path::PathBuf, sync::Arc, time::Instant};

pub struct Ops {
    pub service: Arc<Service>,
    pub origin: String,
    pub web: Option<PathBuf>,
    pub key: hmac::Key,
}

pub fn router(ops: Arc<Ops>) -> Router {
    let api = Router::new()
        .route("/auth/login", post(login))
        .route("/auth/login/totp", post(login_totp))
        .route("/auth/password", post(admins::change_password))
        .route("/auth/totp/setup", post(admins::setup))
        .route("/auth/totp/enable", post(admins::enable))
        .route("/auth/totp/disable", post(admins::disable))
        .route("/admins", get(admins::list).post(admins::create))
        .route("/admins/{id}/password", post(admins::reset_password))
        .route("/admins/{id}/totp/disable", post(admins::reset_totp))
        .route("/admins/{id}", delete(admins::delete_admin))
        .route("/auth/logout", post(logout))
        .route("/auth/me", get(me))
        .route("/overview", get(overview))
        .route("/users", get(users))
        .route("/users/{id}", patch(plan))
        .route("/users/{id}/reset-code", post(reset_code))
        .route("/users/{id}/ban", post(ban_user))
        .route("/users/{id}/unban", post(unban_user))
        .route("/devices", get(devices))
        .route("/devices/{id}/ban", post(ban_device))
        .route("/devices/{id}/unban", post(unban_device))
        .route("/invites", get(invites).post(invite))
        .route("/invites/{code}", delete(remove_invite))
        .route("/settings", get(settings).patch(configure))
        .route("/relays", get(relays))
        .route("/relays/drain", post(drain))
        .route("/audit", get(audit))
        .layer(from_fn_with_state(ops.clone(), boundary));
    Router::new()
        .nest("/ops/api/v1", api)
        .fallback(static_files::ops)
        .layer(axum::extract::DefaultBodyLimit::max(16 * 1024))
        .with_state(ops)
}

async fn boundary(State(ops): State<Arc<Ops>>, request: Request, next: Next) -> Response {
    let headers = request.headers();
    if headers
        .get_all(header::ORIGIN)
        .iter()
        .any(|o| o != ops.origin.as_str())
        || headers
            .get("sec-fetch-site")
            .is_some_and(|s| s != "same-origin" && s != "none")
        || (!request.method().is_safe() && !headers.contains_key(header::ORIGIN))
    {
        return StatusCode::FORBIDDEN.into_response();
    }
    let mut result = next.run(request).await;
    result.headers_mut().insert(
        header::CACHE_CONTROL,
        header::HeaderValue::from_static("no-store"),
    );
    result
}

struct Operator {
    ops: Arc<Ops>,
    digest: String,
}

impl FromRequestParts<Arc<Ops>> for Operator {
    type Rejection = Fault;
    async fn from_request_parts(parts: &mut Parts, ops: &Arc<Ops>) -> Api<Self> {
        let raw = api::bearer(&parts.headers, "nexdesk_ops").ok_or_else(Fault::unauthorized)?;
        let (id, tag) = raw.split_once('.').ok_or_else(Fault::unauthorized)?;
        token_bytes::<32>(id).ok_or_else(Fault::unauthorized)?;
        let tag = token_bytes::<32>(tag).ok_or_else(Fault::unauthorized)?;
        hmac::verify(&ops.key, id.as_bytes(), &tag).map_err(|_| Fault::unauthorized())?;
        Ok(Self {
            ops: ops.clone(),
            digest: hash(raw),
        })
    }
}

impl Operator {
    async fn run<T: Send + 'static>(
        &self,
        mode: Operation,
        f: impl FnOnce(&dyn Store, Admin) -> Api<T> + Send + 'static,
    ) -> Api<T> {
        self.run_then(mode, f, |_, _| {}).await
    }

    async fn run_then<T: Send + 'static>(
        &self,
        mode: Operation,
        task: impl FnOnce(&dyn Store, Admin) -> Api<T> + Send + 'static,
        publish: impl FnOnce(&Service, &T) + Send + 'static,
    ) -> Api<T> {
        let digest = self.digest.clone();
        let service = self.ops.service.clone();
        self.ops
            .service
            .registry
            .run_then(
                mode,
                move |db| task(db, db.admin(&digest)?),
                move |result| publish(&service, result),
            )
            .await
    }
}

fn response(ops: &Ops, raw: &str, data: Value) -> Api<Response> {
    let age = if raw.is_empty() { 0 } else { 3600 };
    let secure = if ops.origin.starts_with("https://") {
        "; Secure"
    } else {
        ""
    };
    let cookie = format!(
        "nexdesk_ops={raw}; Path=/ops/api/v1; Max-Age={age}; HttpOnly; SameSite=Strict{secure}"
    );
    let mut response = Json(data).into_response();
    response.headers_mut().insert(
        header::SET_COOKIE,
        cookie.parse().map_err(|_| Fault::busy())?,
    );
    Ok(response)
}

#[derive(Deserialize)]
struct Login {
    username: String,
    password: String,
    #[serde(alias = "totp_code")]
    totp: Option<String>,
}

fn limit(ops: &Ops, peer: SocketAddr, headers: &HeaderMap) -> Api<()> {
    let ip = crate::client_address(&ops.service, peer, headers).map_err(|_| Fault::invalid())?;
    api::limit(&ops.service, ip, true)
}

fn signed(key: &hmac::Key, value: &str) -> String {
    let tag = URL_SAFE_NO_PAD.encode(hmac::sign(key, value.as_bytes()).as_ref());
    format!("{value}.{tag}")
}

fn authenticated(ops: &Ops, raw: &str, admin: Admin) -> Api<Response> {
    response(
        ops,
        raw,
        json!({"access_token":raw,"expires_in":3600,"admin":admin}),
    )
}

fn credential_error(error: Fault, reason: &'static str) -> Fault {
    if error.is_unauthorized() {
        Fault::unauthorized_with(reason)
    } else {
        error
    }
}

async fn login(
    State(ops): State<Arc<Ops>>,
    ConnectInfo(peer): ConnectInfo<SocketAddr>,
    headers: HeaderMap,
    Input(form): Input<Login>,
) -> Api<Response> {
    limit(&ops, peer, &headers)?;
    let registry = &ops.service.registry;
    let username = form.username.clone();
    let login = registry
        .run(Read, move |db| db.admin_login(&username))
        .await?;
    credentials::verify(form.password, login.as_ref().map(|a| a.hash.clone())).await?;
    let login = login.ok_or_else(Fault::unauthorized)?;
    let code = form.totp.as_deref().unwrap_or_default().trim();
    if login.secret.is_some() && code.is_empty() {
        let challenge = token()?;
        let digest = hash(&challenge);
        registry
            .run(Write, move |db| db.admin_challenge_create(&login, &digest))
            .await?;
        return Ok(Json(json!({
            "totp_required":true, "challenge_token":challenge, "expires_in":300,
            "username":form.username
        }))
        .into_response());
    }
    let step = login
        .secret
        .as_deref()
        .map(|secret| credentials::check_totp(secret, code))
        .transpose()
        .map_err(|e| credential_error(e, "invalid_totp"))?;
    let raw = signed(&ops.key, &token()?);
    let digest = hash(&raw);
    let admin = registry
        .run(Write, move |db| db.admin_issue(&login, step, &digest))
        .await?;
    authenticated(&ops, &raw, admin)
}

#[derive(Deserialize)]
struct SecondFactor {
    challenge_token: String,
    totp: String,
}

async fn login_totp(
    State(ops): State<Arc<Ops>>,
    ConnectInfo(peer): ConnectInfo<SocketAddr>,
    headers: HeaderMap,
    Input(form): Input<SecondFactor>,
) -> Api<Response> {
    limit(&ops, peer, &headers)?;
    let challenge = hash(&form.challenge_token);
    let raw = signed(&ops.key, &token()?);
    let digest = hash(&raw);
    let admin = ops
        .service
        .registry
        .run(Write, move |db| {
            let Some(c) = db.admin_challenge_lookup(&challenge)? else {
                return Err(Fault::unauthorized_with("challenge_expired"));
            };
            let step = match credentials::check_totp(&c.totp_secret, form.totp.trim()) {
                Ok(step) if c.last_step.is_none_or(|last| step > last) => step,
                Err(error) if !error.is_unauthorized() => return Err(error),
                _ => {
                    // Return the business failure *after* committing the failed attempt.
                    let expired = db.admin_challenge_fail(&challenge)?;
                    debug_assert!(expired || c.attempts < 4);
                    let reason = if expired {
                        "challenge_expired"
                    } else {
                        "invalid_totp"
                    };
                    return Ok(Err(Fault::unauthorized_with(reason)));
                }
            };
            let login = AdminLogin {
                id: c.admin_id,
                hash: c.password_hash,
                secret: Some(c.totp_secret),
            };
            let admin = db.admin_challenge_consume(&challenge, &login, step, &digest)?;
            debug_assert_eq!(admin.username, c.username);
            Ok(Ok(admin))
        })
        .await??;
    authenticated(&ops, &raw, admin)
}

async fn logout(op: Operator) -> Api<Response> {
    let digest = op.digest.clone();
    op.run(Write, move |db, a| {
        db.admin_logout(&digest)?;
        db.audit(&a.id, "admin.logout", &a.id, &json!({}))
    })
    .await?;
    response(&op.ops, "", json!({"ok":true}))
}

async fn me(op: Operator) -> Api<Json<Admin>> {
    op.run(Read, |_, a| Ok(Json(a))).await
}

fn activity(service: &Service, data: &mut Value) -> Api<()> {
    let live = service.live.lock().map_err(|_| Fault::busy())?;
    let now = Instant::now();
    let routes = live.routes.values().filter(|r| r.expires > now).count();
    data["online_devices"] = live.devices.len().into();
    data["active_routes"] = routes.into();
    data["draining"] = live.draining.into();
    Ok(())
}

async fn overview(op: Operator) -> Api<Json<Value>> {
    let mut data = op.run(Read, |db, _| db.overview()).await?;
    activity(&op.ops.service, &mut data)?;
    data["concurrent_sessions"] = data["active_routes"].clone();
    Ok(Json(data))
}

async fn users(op: Operator, Query(filter): Query<Filter>) -> Api<Json<Value>> {
    let (users, total) = op.run(Read, move |db, _| db.list_users(filter)).await?;
    Ok(Json(json!({"users":users,"total":total})))
}

fn account_event(s: &Service, id: &str, user: &Value) {
    s.notify(
        id,
        json!({
            "type": "account_updated",
            "plan_tier": user["plan_tier"],
            "max_devices": user["max_devices"],
            "relay_bw_mbps": user["relay_bw_mbps"],
            "ai_enabled": user["ai_enabled"],
            "status": user["status"],
        }),
    );
}

async fn plan(op: Operator, Path(id): Path<String>, Input(plan): Input<Plan>) -> Api<Json<Value>> {
    let (_, user) = op
        .run_then(
            Write,
            move |db, a| {
                let changes = json!(plan);
                db.plan(&id, plan)?;
                db.audit(&a.id, "user.plan", &id, &changes)?;
                let user = db.user(&id)?;
                Ok((id, user))
            },
            |s, (id, user)| account_event(s, id, user),
        )
        .await?;
    Ok(Json(user))
}

async fn set_user(op: Operator, id: String, ban: bool) -> Api<Json<Value>> {
    let (_, user, _) = op
        .run_then(
            Directory,
            move |db, a| {
                let devices = db.ban_user(&id, ban)?;
                db.audit(
                    &a.id,
                    if ban { "user.ban" } else { "user.unban" },
                    &id,
                    &json!({}),
                )?;
                let user = db.user(&id)?;
                Ok((id, user, devices))
            },
            move |service, (id, user, devices)| {
                account_event(service, id, user);
                if ban {
                    for device in devices {
                        service.kick(device);
                    }
                    service.close_sessions(id, None, false);
                }
            },
        )
        .await?;
    Ok(Json(user))
}

async fn ban_user(op: Operator, Path(id): Path<String>) -> Api<Json<Value>> {
    set_user(op, id, true).await
}
async fn unban_user(op: Operator, Path(id): Path<String>) -> Api<Json<Value>> {
    set_user(op, id, false).await
}

async fn reset_code(op: Operator, Path(id): Path<String>) -> Api<Json<Value>> {
    op.run(Write, move |db, admin| {
        db.issue_reset_code(&admin.id, &id).map(Json)
    })
    .await
}

async fn devices(op: Operator, Query(filter): Query<Filter>) -> Api<Json<Value>> {
    let (start, limit) = filter.window();
    let (mut devices, status) = op
        .run(Read, move |db, _| {
            Ok((db.list_devices(&filter)?, filter.status))
        })
        .await?;
    user_api::online(&op.ops.service, &mut devices)?;
    match status.as_deref().unwrap_or("all") {
        "all" => {}
        "online" => devices.retain(|d| d["online"] == true),
        "offline" => devices.retain(|d| d["online"] == false),
        "banned" | "revoked" => {
            devices.retain(|d| d["revoked"] == true || d["owner_banned"] == true)
        }
        "active" => devices.retain(|d| d["revoked"] == false && d["owner_banned"] == false),
        _ => return Err(Fault::invalid()),
    }
    let total = devices.len();
    Ok(Json(json!({
        "devices": devices.into_iter().skip(start).take(limit).collect::<Vec<_>>(),
        "total": total,
    })))
}

async fn set_device(op: Operator, id: String, ban: bool) -> Api<Json<Value>> {
    op.run_then(
        Directory,
        move |db, a| {
            let owner = db.ban_device(&id, ban)?;
            db.audit(
                &a.id,
                if ban { "device.ban" } else { "device.unban" },
                &id,
                &json!({}),
            )?;
            Ok((id, owner))
        },
        move |service, (id, owner)| {
            if let Some(owner) = owner {
                service.binding_changed(owner, id, if ban { "ban" } else { "unban" });
            }
            if ban {
                service.kick(id);
            }
        },
    )
    .await?;
    Ok(Json(json!({"ok":true,"revoked":ban})))
}
async fn ban_device(op: Operator, Path(id): Path<String>) -> Api<Json<Value>> {
    set_device(op, id, true).await
}
async fn unban_device(op: Operator, Path(id): Path<String>) -> Api<Json<Value>> {
    set_device(op, id, false).await
}

async fn invites(op: Operator) -> Api<Json<Value>> {
    let items = op.run(Read, |db, _| db.invites()).await?;
    Ok(Json(json!({"invites":items})))
}

async fn invite(op: Operator, Input(form): Input<Invite>) -> Api<Json<Value>> {
    op.run(Write, move |db, a| db.invite(&a.id, form).map(Json))
        .await
}

async fn remove_invite(op: Operator, Path(code): Path<String>) -> Api<Json<Value>> {
    op.run(Write, move |db, a| {
        db.remove_invite(&code)?;
        db.audit(&a.id, "invite.delete", &hash(&code), &json!({}))
    })
    .await?;
    Ok(Json(json!({"ok":true})))
}

async fn settings(op: Operator) -> Api<Json<Value>> {
    op.run(Read, |db, _| db.settings().map(Json)).await
}

async fn configure(op: Operator, Input(patch): Input<Value>) -> Api<Json<Value>> {
    op.run(Write, move |db, a| {
        db.configure(&patch)?;
        db.audit(&a.id, "settings.update", "platform", &patch)?;
        db.settings().map(Json)
    })
    .await
}

async fn relays(op: Operator) -> Api<Json<Value>> {
    op.run(Read, |_, _| Ok(())).await?;
    let service = &op.ops.service;
    let mut data = json!({"node":"default","stun":service.ice.stun,"turn":service.ice.turn});
    activity(service, &mut data)?;
    Ok(Json(data))
}

#[derive(Deserialize)]
struct Drain {
    #[serde(alias = "enabled")]
    draining: bool,
}

async fn drain(op: Operator, body: Bytes) -> Api<Json<Value>> {
    let draining = if body.is_empty() || body.as_ref() == b"{}" {
        true
    } else {
        serde_json::from_slice::<Drain>(&body)
            .map_err(|_| Fault::invalid())?
            .draining
    };
    op.run_then(
        Write,
        move |db, a| {
            db.audit(
                &a.id,
                "relay.drain",
                "default",
                &json!({"draining":draining}),
            )
        },
        move |service, ()| {
            if let Ok(mut live) = service.live.lock() {
                live.draining = draining;
            }
        },
    )
    .await?;
    Ok(Json(json!({"draining":draining})))
}

async fn audit(op: Operator, Query(filter): Query<Filter>) -> Api<Json<Value>> {
    let (start, limit) = filter.window();
    let (logs, total) = op
        .run(Read, move |db, _| {
            Ok((db.logs(start, limit)?, db.log_count()?))
        })
        .await?;
    Ok(Json(
        json!({"logs":logs,"total":total,"page":start/limit+1,"page_size":limit}),
    ))
}
