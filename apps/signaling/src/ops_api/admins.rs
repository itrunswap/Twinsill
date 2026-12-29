use super::{
    AdminLogin, Api, ConnectInfo, Deserialize, Engine, Fault, HeaderMap, Input, Json, Operator,
    Path, Read, SocketAddr, URL_SAFE_NO_PAD, Value, Write, credential_error, credentials, hmac,
    json, limit, signed, token_bytes,
};
use serde::Serialize;
use std::{
    fmt::Write as _,
    time::{SystemTime, UNIX_EPOCH},
};

async fn verify_current(op: &Operator, password: String) -> Api<AdminLogin> {
    let login = op.run(Read, |db, admin| db.admin_secret(&admin.id)).await?;
    credentials::verify(password, Some(login.hash.clone()))
        .await
        .map_err(|e| credential_error(e, "invalid_password"))?;
    Ok(login)
}

#[derive(Deserialize)]
pub(super) struct Password {
    current_password: String,
    new_password: String,
}

pub(super) async fn change_password(
    op: Operator,
    ConnectInfo(peer): ConnectInfo<SocketAddr>,
    headers: HeaderMap,
    Input(form): Input<Password>,
) -> Api<Json<Value>> {
    limit(&op.ops, peer, &headers)?;
    credentials::validate_password(&form.new_password)?;
    let login = verify_current(&op, form.current_password).await?;
    let hash = credentials::password_hash(form.new_password).await?;
    let keep = op.digest.clone();
    op.run(Write, move |db, admin| {
        db.change_admin_password(&admin.id, &login.hash, &hash, &keep)
    })
    .await?;
    Ok(Json(json!({"ok":true})))
}

const SETUP_LIFETIME: u64 = 600;

#[derive(Serialize, Deserialize)]
struct Setup {
    admin_id: String,
    secret: String,
    exp: u64,
}

fn now() -> Api<u64> {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|time| time.as_secs())
        .map_err(|_| Fault::busy())
}

fn setup_token(key: &hmac::Key, setup: &Setup) -> Api<String> {
    let payload = serde_json::to_vec(setup).map_err(|_| Fault::busy())?;
    Ok(signed(key, &URL_SAFE_NO_PAD.encode(payload)))
}

fn verify_setup(key: &hmac::Key, token: &str, admin_id: &str, now: u64) -> Api<Setup> {
    let expired = || Fault::unauthorized_with("setup_expired");
    let (payload, tag) = token.split_once('.').ok_or_else(expired)?;
    let tag = token_bytes::<32>(tag).ok_or_else(expired)?;
    hmac::verify(key, payload.as_bytes(), &tag).map_err(|_| expired())?;
    let json = URL_SAFE_NO_PAD.decode(payload).map_err(|_| expired())?;
    let setup: Setup = serde_json::from_slice(&json).map_err(|_| expired())?;
    if setup.admin_id != admin_id || setup.exp <= now {
        return Err(expired());
    }
    Ok(setup)
}

fn account_label(username: &str) -> String {
    let mut encoded = String::new();
    for b in username.bytes() {
        if b.is_ascii_alphanumeric() || b"-._~".contains(&b) {
            encoded.push(char::from(b));
        } else {
            let _ = write!(encoded, "%{b:02X}");
        }
    }
    encoded
}

pub(super) async fn setup(op: Operator) -> Api<Json<Value>> {
    let admin = op.run(Read, |_, admin| Ok(admin)).await?;
    if admin.totp_enabled {
        return Err(Fault::conflict("totp_already_enabled"));
    }
    let setup = Setup {
        admin_id: admin.id,
        secret: credentials::secret()?,
        exp: now()? + SETUP_LIFETIME,
    };
    let token = setup_token(&op.ops.key, &setup)?;
    let label = account_label(&admin.username);
    let uri = format!(
        "otpauth://totp/Twinsill%20Ops:{label}?secret={}&issuer=Twinsill%20Ops",
        setup.secret
    );
    Ok(Json(
        json!({"secret":setup.secret,"otpauth_uri":uri,"setup_token":token,"expires_in":SETUP_LIFETIME}),
    ))
}

#[derive(Deserialize)]
pub(super) struct Enable {
    current_password: String,
    setup_token: String,
    totp: String,
}

pub(super) async fn enable(
    op: Operator,
    ConnectInfo(peer): ConnectInfo<SocketAddr>,
    headers: HeaderMap,
    Input(form): Input<Enable>,
) -> Api<Json<Value>> {
    limit(&op.ops, peer, &headers)?;
    let login = op.run(Read, |db, admin| db.admin_secret(&admin.id)).await?;
    let setup = verify_setup(&op.ops.key, &form.setup_token, &login.id, now()?)?;
    let hash = credentials::verify(form.current_password, Some(login.hash))
        .await
        .map_err(|e| credential_error(e, "invalid_password"))?;
    let step = credentials::check_totp(&setup.secret, form.totp.trim())
        .map_err(|e| credential_error(e, "invalid_totp"))?;
    let admin = op
        .run(Write, move |db, admin| {
            if setup.exp <= now()? {
                return Err(Fault::unauthorized_with("setup_expired"));
            }
            db.enable_admin_totp(&admin.id, &hash, &setup.secret, step)
        })
        .await?;
    Ok(Json(json!({"admin":admin})))
}

#[derive(Deserialize)]
pub(super) struct Disable {
    current_password: String,
    totp: String,
}

pub(super) async fn disable(
    op: Operator,
    ConnectInfo(peer): ConnectInfo<SocketAddr>,
    headers: HeaderMap,
    Input(form): Input<Disable>,
) -> Api<Json<Value>> {
    limit(&op.ops, peer, &headers)?;
    let login = verify_current(&op, form.current_password).await?;
    let secret = login
        .secret
        .ok_or_else(|| Fault::conflict("totp_not_enabled"))?;
    let step = credentials::check_totp(&secret, form.totp.trim())
        .map_err(|e| credential_error(e, "invalid_totp"))?;
    let admin = op
        .run(Write, move |db, mut admin| {
            db.disable_admin_totp(&admin.id, &login.hash, &secret, step)?;
            admin.totp_enabled = false;
            Ok(admin)
        })
        .await?;
    Ok(Json(json!({"admin":admin})))
}

pub(super) async fn list(op: Operator) -> Api<Json<Value>> {
    let admins = op.run(Read, |db, _| db.list_admins()).await?;
    Ok(Json(json!({"admins":admins})))
}

#[derive(Deserialize)]
pub(super) struct NewAdmin {
    username: String,
    password: String,
}

pub(super) async fn create(op: Operator, Input(form): Input<NewAdmin>) -> Api<Json<Value>> {
    let username = form.username.trim().to_owned();
    if !(1..=64).contains(&username.len())
        || !username
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"._@-".contains(&b))
    {
        return Err(Fault::invalid());
    }
    op.run(Read, |_, _| Ok(())).await?;
    let hash = credentials::password_hash(form.password).await?;
    let admin = op
        .run(Write, move |db, actor| {
            db.create_ops_admin(&actor.id, &username, &hash)
        })
        .await?;
    Ok(Json(json!({"admin":admin})))
}

#[derive(Deserialize)]
pub(super) struct Reset {
    new_password: String,
}

pub(super) async fn reset_password(
    op: Operator,
    Path(id): Path<String>,
    Input(form): Input<Reset>,
) -> Api<Json<Value>> {
    let actor = op.run(Read, |_, admin| Ok(admin)).await?;
    if actor.id == id {
        return Err(Fault::invalid());
    }
    let hash = credentials::password_hash(form.new_password).await?;
    op.run(Write, move |db, actor| {
        db.reset_admin_password(&actor.id, &id, &hash)
    })
    .await?;
    Ok(Json(json!({"ok":true})))
}

pub(super) async fn reset_totp(op: Operator, Path(id): Path<String>) -> Api<Json<Value>> {
    op.run(Write, move |db, actor| db.reset_admin_totp(&actor.id, &id))
        .await?;
    Ok(Json(json!({"ok":true})))
}

pub(super) async fn delete_admin(op: Operator, Path(id): Path<String>) -> Api<Json<Value>> {
    op.run(Write, move |db, actor| db.delete_admin(&actor.id, &id))
        .await?;
    Ok(Json(json!({"ok":true})))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn setup_is_signed_expiring_and_admin_bound() {
        let key = hmac::Key::new(hmac::HMAC_SHA256, &[1; 32]);
        let setup = Setup {
            admin_id: "a".into(),
            secret: credentials::secret().unwrap(),
            exp: 600,
        };
        let token = setup_token(&key, &setup).unwrap();
        assert!(verify_setup(&key, &token, "a", 599).is_ok());
        assert!(verify_setup(&key, &token, "a", 600).is_err());
        assert!(verify_setup(&key, &token, "b", 100).is_err());
        let (_, tag) = token.split_once('.').unwrap();
        let tampered = setup_token(&key, &Setup { exp: 900, ..setup }).unwrap();
        let (payload, _) = tampered.split_once('.').unwrap();
        assert!(verify_setup(&key, &format!("{payload}.{tag}"), "a", 100).is_err());
        assert_eq!(account_label("a+b@x:y &/"), "a%2Bb%40x%3Ay%20%26%2F");
    }
}
