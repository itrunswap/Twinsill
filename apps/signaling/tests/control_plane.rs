#![forbid(unsafe_code)]
mod support;

use serde_json::{Value, json};
use std::{
    process::Command,
    time::{Duration, Instant},
};
use support::*;

fn open_signups(s: &Server) -> Client {
    let admin = s.admin();
    admin.patch("/settings", json!({"registration_mode":"open"}));
    admin
}

#[test]
fn registration_invite_rotation_and_flow() {
    let s = Server::new();
    let config = s.user.get("/auth/config");
    assert_eq!(
        config,
        json!({"auth_mode":"saas","registration_mode":"invite","latest_client_ver":"1.0.0","min_client_ver":"1.0.0"})
    );
    let admin = s.admin();
    let pass = random();
    let mut form = registration("client@example.test", &pass);
    let fields = form.as_object_mut().unwrap();
    fields.remove("client_kind");
    fields.remove("client_label");
    let register = |data| s.user.request("POST", "/auth/register", data);
    assert_eq!(register(form.clone()).json(403)["error"], "invalid_invite");
    admin.patch("/settings", json!({"registration_mode":"closed"}));
    assert_eq!(
        register(form.clone()).json(403)["error"],
        "registration_closed"
    );
    admin.patch("/settings", json!({"registration_mode":"invite"}));
    let invite = admin.post(
        "/invites",
        json!({"default_tier":"pro","max_uses":1,"expires_in_days":2}),
    );
    form["invite_code"] = invite["code"].clone();
    let mut other = form.clone();
    other["email"] = "other@example.test".into();
    let (first, second) = std::thread::scope(|scope| {
        let task = scope.spawn(|| register(other));
        let first = register(form);
        (first, task.join().unwrap())
    });
    let (ok, rejected) = if first.status == 200 {
        (first, second)
    } else {
        (second, first)
    };
    assert_eq!(rejected.json(403)["error"], "invalid_invite");
    assert!(ok.headers.contains("HttpOnly; SameSite=Lax"));
    let cookies = ok.cookies();
    let data = ok.json(200);
    let user = s.user.authorized(&data);
    let sessions = user.get("/auth/sessions");
    assert_eq!(sessions["sessions"][0]["client_kind"], "web");
    assert_eq!(sessions["sessions"][0]["client_label"], "Web");
    assert_eq!(data["user"]["plan_tier"], "pro");
    assert_eq!(data["user"]["ai_enabled"], true);
    assert_eq!(admin.get("/invites")["invites"][0]["used_count"], 1);
    admin.delete(&format!("/invites/{}", invite["code"].as_str().unwrap()));
    assert_eq!(
        s.user
            .raw(
                "GET",
                "/api/v1/user/me",
                Value::Null,
                &format!("Cookie: {cookies}\r\n")
            )
            .json(200)["id"],
        data["user"]["id"]
    );
    let mut watcher = Socket::open(
        &s.user,
        "/api/v1/ws/user",
        &format!("Origin: {}\r\nCookie: {cookies}\r\n", s.user.origin),
    );
    let rotated = s
        .user
        .raw(
            "POST",
            "/api/v1/auth/refresh",
            json!({}),
            &format!("Cookie: {cookies}\r\n"),
        )
        .json(200);
    assert_ne!(data["refresh_token"], rotated["refresh_token"]);
    assert_eq!(watcher.recv(), Value::Null);
    assert_eq!(
        s.user
            .request(
                "POST",
                "/auth/refresh",
                json!({"refresh_token":data["refresh_token"]})
            )
            .status,
        401
    );
    assert_eq!(user.request("GET", "/user/me", Value::Null).status, 401);
    let user = s.user.authorized(&rotated);
    let lookup = "/auth/device/lookup";
    assert_eq!(user.request("GET", lookup, Value::Null).status, 400);
    assert_eq!(
        user.request("GET", &format!("{lookup}?code_id=missing"), Value::Null)
            .status,
        404
    );
    for kind in ["cli_device", "web_qr"] {
        let key = random();
        let start = s.user.post(
            "/auth/device/start",
            json!({"kind":kind,"client_label":"new","ephemeral_pubkey":key}),
        );
        let id = start["code_id"].as_str().unwrap();
        let code = start["user_code"].as_str().unwrap();
        let (left, right) = code.split_once('-').unwrap();
        for part in [left, right] {
            assert_eq!(part.len(), 4);
            assert!(
                part.bytes()
                    .all(|c| b"ABCDEFGHJKMNPQRSTUVWXYZ23456789".contains(&c))
            );
        }
        let by_id = format!("{lookup}?code_id={id}");
        let by_code = format!("{lookup}?user_code={code}");
        assert_eq!(s.user.request("GET", &by_id, Value::Null).status, 401);
        let challenge = user.get(&by_id);
        assert_eq!(user.get(&by_code), challenge);
        assert_eq!(challenge["code_id"], id);
        assert_eq!(challenge["user_code"], code);
        assert_eq!(challenge["kind"], kind);
        assert_eq!(challenge["client_label"], "new");
        assert_eq!(challenge["ephemeral_pubkey"], key);
        assert!(challenge["expires_at"].is_i64());
        let path = format!("/auth/device/{id}");
        let poll = format!("{path}/poll");
        assert_eq!(
            s.user
                .raw(
                    "GET",
                    &format!("/api/v1{poll}"),
                    Value::Null,
                    "Sec-Fetch-Site: cross-site\r\n"
                )
                .status,
            403
        );
        assert_eq!(s.user.get(&poll)["status"], "pending");
        assert_eq!(
            user.request(
                "POST",
                &format!("{path}/approve"),
                json!({"user_code":"invalid"})
            )
            .status,
            403
        );
        user.post(
            &format!("{path}/approve"),
            json!({"user_code":start["user_code"],"sealed_avk":"sealed"}),
        );
        for query in [&by_id, &by_code] {
            assert_eq!(user.request("GET", query, Value::Null).status, 404);
        }
        let session = s.user.get(&poll);
        assert_eq!(session["status"], "approved");
        assert_eq!(session["sealed_avk"], "sealed");
        assert_eq!(session["user"]["id"], data["user"]["id"]);
        assert_eq!(s.user.request("GET", &poll, Value::Null).status, 409);
        let extra = s.user.authorized(&session);
        let current = extra.get("/auth/sessions");
        assert_eq!(current["sessions"].as_array().unwrap().len(), 2);
        user.delete(&format!(
            "/auth/sessions/{}",
            current["current_session_id"].as_str().unwrap()
        ));
        assert_eq!(extra.request("GET", "/user/me", Value::Null).status, 401);
    }
    let flow = s.user.post(
        "/auth/device/start",
        json!({"kind":"cli_device","client_label":"expired"}),
    );
    let by_id = format!("{lookup}?code_id={}", flow["code_id"].as_str().unwrap());
    assert_eq!(user.get(&by_id).get("ephemeral_pubkey"), Some(&Value::Null));
    s.db()
        .execute("UPDATE auth_challenges SET expires_at=unixepoch()-1", [])
        .unwrap();
    assert_eq!(user.request("GET", &by_id, Value::Null).status, 404);
    assert_eq!(
        s.user.get(&format!(
            "/auth/device/{}/poll",
            flow["code_id"].as_str().unwrap()
        ))["status"],
        "expired"
    );
    user.post("/auth/logout", json!({}));
    assert_eq!(user.request("GET", "/user/me", Value::Null).status, 401);
    let saved: String = s
        .db()
        .query_row("SELECT password_hash FROM users", [], |r| r.get(0))
        .unwrap();
    assert!(saved.starts_with("$argon2id$"));
}

#[test]
fn binding_proofs_quotas_vault_and_atomic_transfer() {
    let s = Server::new();
    let admin = open_signups(&s);
    let password = random();
    let (a, data) = s.user.register("a@example.test", &password);
    let (b, _) = s.user.register("b@example.test", &random());
    let page = admin.get("/users?page_size=1");
    assert_eq!(page["users"].as_array().unwrap().len(), 1);
    assert_eq!(page["total"], 2);
    let filtered = admin.get("/users?q=a%40example&tier=free&status=active&page=2&page_size=1");
    assert_eq!(filtered["users"], json!([]));
    assert_eq!(filtered["total"], 1);
    let mut watcher = a.watch();
    let host = Host::new();
    let (_socket,registered)=host.connect(&s.user,Some(json!({"hostname":"my\nPC","os_family":"Windows","os_version":"11","app_version":"1.0.0"})),None);
    let device = registered["device"].as_str().unwrap();
    let proof = host.proof(&a, device);
    let mut bad = proof.clone();
    bad["signature"] = random().into();
    assert_eq!(a.request("POST", "/user/devices/bind", bad).status, 403);
    let mut forged = Host::new().proof(&a, device);
    assert_eq!(
        a.request("POST", "/user/devices/bind", forged.clone())
            .status,
        403
    );
    forged = host.proof(&a, device);
    a.post("/user/devices/bind", forged.clone());
    assert_eq!(watcher.recv()["action"], "bind");
    assert_eq!(a.request("POST", "/user/devices/bind", forged).status, 403);
    let list = a.get("/user/devices");
    let row = &list["devices"][0];
    assert_eq!(row["hostname"], "myPC");
    assert_eq!(row["unattended"], false);
    assert_eq!(row["online"], true);
    assert_eq!(a.get("/user/me")["bound_devices"], 1);
    let path = format!("/user/devices/{device}");
    let vault = format!("/user/vault/{device}");
    a.patch(&path, json!({"alias":"edited","unattended":true}));
    assert_eq!(watcher.recv()["action"], "update");
    let mut item = json!({"expected_revision":0,"fingerprint":"pin","nonce":"unique","ciphertext":"opaque-cipher"});
    assert_eq!(
        a.request("PUT", &vault, item.clone()).json(200)["revision"],
        1
    );
    assert_eq!(
        a.request("PUT", &vault, item.clone()).json(409)["code"],
        "revision_conflict"
    );
    item["expected_revision"] = 1.into();
    assert_eq!(
        a.request("PUT", &vault, item.clone()).json(200)["revision"],
        2
    );
    assert_eq!(a.get("/user/devices")["devices"][0]["revision"], 2);
    for (method, target, data) in [
        ("GET", &vault, Value::Null),
        ("PUT", &vault, item.clone()),
        ("DELETE", &vault, Value::Null),
        ("PATCH", &path, json!({"alias":"blocked"})),
        ("DELETE", &path, Value::Null),
    ] {
        assert_eq!(b.request(method, target, data).status, 404);
    }
    assert_eq!(b.get("/user/devices")["devices"], json!([]));
    let uid = data["user"]["id"].as_str().unwrap();
    admin.patch(
        &format!("/users/{uid}"),
        json!({"max_devices":1,"ai_enabled":true}),
    );
    assert_eq!(watcher.recv()["max_devices"], 1);
    let another = Host::new();
    let (_other, r) = another.connect(&s.user, None, None);
    let too_many = another.proof(&a, r["device"].as_str().unwrap());
    assert_eq!(
        a.request("POST", "/user/devices/bind", too_many).json(403)["code"],
        "quota_exceeded"
    );
    let before = a.get(&vault);
    let login = |pass: &str| {
        s.user.request(
            "POST",
            "/auth/login",
            json!({"email":"a@example.test","password":pass}),
        )
    };
    let old = s.user.authorized(&login(&password).json(200));
    let new = random();
    let mut change = json!({"old_password":random(),"new_password":new,"wrapped_avk":"rewrapped","wrapped_avk_iv":"iv2","revoke_other_sessions":true});
    assert_eq!(
        a.request("POST", "/auth/change-password", change.clone())
            .status,
        401
    );
    change["old_password"] = password.clone().into();
    a.post("/auth/change-password", change);
    assert_eq!(old.request("GET", "/user/me", Value::Null).status, 401);
    assert_eq!(login(&password).status, 401);
    let logged = login(&new).json(200);
    assert_eq!(logged["vault"]["wrapped_avk"], "rewrapped");
    assert_eq!(logged["vault"]["wrapped_avk_iv"], "iv2");
    assert_eq!(a.get(&vault), before);
    let mut transfer = host.proof(&b, device);
    assert_eq!(
        b.request("POST", "/user/devices/bind", transfer.clone())
            .json(409)["code"],
        "already_bound"
    );
    transfer["force_transfer"] = true.into();
    b.post("/user/devices/bind", transfer);
    assert_eq!(watcher.recv()["action"], "unbind");
    assert_eq!(a.request("GET", &vault, Value::Null).status, 404);
    assert_eq!(b.request("GET", &vault, Value::Null).status, 404);
    assert_eq!(
        s.db()
            .query_row("SELECT count(*) FROM user_vault_items", [], |r| r
                .get::<_, i32>(0))
            .unwrap(),
        0
    );
    item["expected_revision"] = 0.into();
    b.request("PUT", &vault, item.clone()).json(200);
    b.delete(&vault);
    b.request("PUT", &vault, item).json(200);
    b.delete(&path);
    assert_eq!(
        s.db()
            .query_row("SELECT count(*) FROM user_vault_items", [], |r| r
                .get::<_, i32>(0))
            .unwrap(),
        0
    );
}

#[test]
fn password_reset_shares_the_login_rate_limit() {
    let s = Server::new();
    // Malformed requests must count before any Argon2 work is scheduled.
    for _ in 0..40 {
        assert_eq!(
            s.user
                .request("POST", "/auth/reset-password", json!({}))
                .status,
            400
        );
    }
    for path in ["/auth/login", "/auth/reset-password"] {
        assert_eq!(
            s.user.request("POST", path, json!({})).json(429)["code"],
            "rate_limited"
        );
    }
}

#[test]
fn one_time_password_reset_replaces_the_vault_and_revokes_old_access_atomically() {
    use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD};
    use ring::digest::{SHA256, digest};

    let s = Server::new();
    let admin = open_signups(&s);
    let email = "reset@example.test";
    let password = random();
    let (user, first) = s.user.register(email, &password);
    let uid = first["user"]["id"].as_str().unwrap();
    let login = |password: &str| {
        s.user.request(
            "POST",
            "/auth/login",
            json!({ "email":email, "password":password }),
        )
    };
    let second = login(&password).json(200);
    let other = s.user.authorized(&second);
    let host = Host::new();
    let (_socket, registered) = host.connect(&s.user, None, None);
    let device = registered["device"].as_str().unwrap();
    user.post("/user/devices/bind", host.proof(&user, device));
    let vault = format!("/user/vault/{device}");
    user.request(
        "PUT",
        &vault,
        json!({"expected_revision":0,"fingerprint":"pin","nonce":"iv","ciphertext":"old-cipher"}),
    )
    .json(200);
    let mut events = user.watch();
    let mut other_events = other.watch();
    let challenge = s.user.post(
        "/auth/device/start",
        json!({"kind":"cli_device","client_label":"Test"}),
    );
    let path = format!("/auth/device/{}", challenge["code_id"].as_str().unwrap());
    user.post(
        &format!("{path}/approve"),
        json!({"user_code":challenge["user_code"],"sealed_avk":"old-key"}),
    );

    let issue = format!("/users/{uid}/reset-code");
    assert_eq!(s.ops.request("POST", &issue, json!({})).status, 401);
    assert_eq!(
        admin
            .request("POST", "/users/unknown/reset-code", json!({}))
            .status,
        404
    );
    let previous = admin.post(&issue, json!({}));
    let issued = admin.post(&issue, json!({}));
    let code = issued["reset_code"].as_str().unwrap();
    assert_eq!(URL_SAFE_NO_PAD.decode(code).unwrap().len(), 24);
    let db = s.db();
    let (stored, expires, created, actor): (String, i64, i64, String) = db.query_row(
        "SELECT code_hash,expires_at,created_at,created_by FROM password_reset_codes WHERE user_id=?1 AND used_at IS NULL",
        [uid], |r| Ok((r.get(0)?,r.get(1)?,r.get(2)?,r.get(3)?)),
    ).unwrap();
    assert_eq!(
        stored,
        URL_SAFE_NO_PAD.encode(digest(&SHA256, code.as_bytes()))
    );
    assert_eq!(expires - created, 86400);
    assert_eq!(issued["expires_at"], expires);
    let audit = admin.get("/audit");
    let event = &audit["logs"][0];
    assert_eq!(event["actor_id"], actor);
    assert_eq!(event["target_id"], uid);
    assert_eq!(event["action"], "user.reset_code");
    assert!(!audit.to_string().contains(code));
    assert!(!audit.to_string().contains(&stored));

    let next = random();
    let reset = |address: &str, supplied: &str| {
        s.user.request("POST", "/auth/reset-password", json!({
        "email":address,"reset_code":supplied,"new_password":next,
        "vault_salt":"fresh-salt","vault_kdf_ver":1,"wrapped_avk":"fresh-key","wrapped_avk_iv":"fresh-iv"
    }))
    };
    assert_eq!(reset("wrong@example.test", code).status, 401);
    assert_eq!(reset(email, &"a".repeat(32)).status, 401);
    assert_eq!(
        reset(email, previous["reset_code"].as_str().unwrap()).status,
        401
    );
    // A failure at the very last write cannot consume the code or clear the vault.
    db.execute_batch("CREATE TRIGGER fail_issue BEFORE INSERT ON user_sessions BEGIN SELECT RAISE(ABORT,'test'); END;").unwrap();
    assert_eq!(reset(email, code).status, 503);
    db.execute_batch("DROP TRIGGER fail_issue").unwrap();
    assert_eq!(user.get(&vault)["ciphertext"], "old-cipher");
    let result = reset(email, code);
    assert!(result.cookies().contains("nexdesk_refresh="));
    let result = result.json(200);
    assert_eq!(result["user"]["id"], uid);
    assert_eq!(result["user"]["bound_devices"], 1);
    assert!(result["refresh_token"].is_string());
    assert_eq!(events.recv(), Value::Null);
    assert_eq!(other_events.recv(), Value::Null);
    for (old, tokens) in [(user, &first), (other, &second)] {
        assert_eq!(old.request("GET", "/user/me", Value::Null).status, 401);
        assert_eq!(
            s.user
                .request(
                    "POST",
                    "/auth/refresh",
                    json!({"refresh_token":tokens["refresh_token"]})
                )
                .status,
            401
        );
    }
    assert_eq!(
        s.user.get(&format!("{path}/poll")),
        json!({"status":"expired"})
    );
    let fresh = s.user.authorized(&result);
    let sessions = fresh.get("/auth/sessions");
    assert_eq!(sessions["sessions"].as_array().unwrap().len(), 1);
    assert_eq!(sessions["sessions"][0]["client_kind"], "web");
    assert_eq!(sessions["sessions"][0]["client_label"], "Web");
    let devices = fresh.get("/user/devices");
    assert_eq!(devices["devices"][0]["device_id"], device);
    assert_eq!(devices["devices"][0]["has_vault"], false);
    assert_eq!(fresh.request("GET", &vault, Value::Null).status, 404);
    assert_eq!(login(&password).status, 401);
    assert_eq!(
        login(&next).json(200)["vault"],
        json!({"vault_salt":"fresh-salt","vault_kdf_ver":1,"wrapped_avk":"fresh-key","wrapped_avk_iv":"fresh-iv"})
    );
    assert_eq!(reset(email, code).status, 401);
    assert_eq!(fresh.get("/user/me")["id"], uid);
    let expired = admin.post(&issue, json!({}));
    db.execute(
        "UPDATE password_reset_codes SET expires_at=unixepoch() WHERE user_id=?1",
        [uid],
    )
    .unwrap();
    assert_eq!(
        reset(email, expired["reset_code"].as_str().unwrap()).status,
        401
    );
    let blocked = admin.post(&issue, json!({}));
    admin.post(&format!("/users/{uid}/ban"), json!({}));
    assert_eq!(
        reset(email, blocked["reset_code"].as_str().unwrap()).status,
        401
    );
}

#[test]
fn separate_listeners_origin_spa_and_admin_session() {
    let s = Server::new();
    for path in [
        "/ops",
        "/ops/api/v1/users",
        "/api/v1/unknown",
        "/../secret",
        "/%2e%2e/secret",
        "/x//y",
        "/missing.js",
    ] {
        assert_eq!(
            s.user.raw("GET", path, Value::Null, "").status,
            404,
            "{path}"
        );
    }
    let page = s.user.raw("GET", "/devices", Value::Null, "");
    assert_eq!(page.body, "user");
    assert!(page.headers.contains("connect-src 'self' wss: ws:"));
    assert!(page.headers.contains("font-src 'self'"));
    assert!(
        s.user
            .raw("GET", "/face.woff2", Value::Null, "")
            .headers
            .contains("font/woff2")
    );
    assert_eq!(s.ops.raw("GET", "/users", Value::Null, "").body, "ops");
    assert_eq!(
        s.ops
            .raw("GET", "/api/v1/auth/config", Value::Null, "")
            .status,
        404
    );
    assert_eq!(
        s.ops
            .raw("GET", "/ops/api/v1/unknown", Value::Null, "")
            .status,
        404
    );
    assert_eq!(s.ops.request("GET", "/overview", Value::Null).status, 401);
    let mut wrong = s.ops.clone();
    wrong.origin = s.user.origin.clone();
    assert_eq!(
        wrong
            .request(
                "POST",
                "/auth/login",
                json!({"username":"root","password":s.password})
            )
            .status,
        403
    );
    let admin = open_signups(&s);
    let (user, _) = s.user.register("tester@example.test", &random());
    let mut crossed = admin.clone();
    crossed.token = user.token;
    assert_eq!(crossed.request("GET", "/users", Value::Null).status, 401);
    let mut crossed = s.user.clone();
    crossed.token = admin.token.clone();
    assert_eq!(crossed.request("GET", "/user/me", Value::Null).status, 401);
    assert_eq!(admin.get("/auth/me")["username"], "root");
    assert_eq!(admin.get("/overview")["total_users"], 1);
    assert_eq!(
        admin.patch(
            "/settings",
            json!({"guest_turn_policy":"deny","latest_client_ver":"1.1.0"})
        )["guest_turn_policy"],
        "deny"
    );
    assert_eq!(
        admin
            .request(
                "PATCH",
                "/settings",
                json!({"registration_mode":"closed","unsupported":"unknown"})
            )
            .status,
        400
    );
    assert_eq!(admin.get("/settings")["registration_mode"], "open");
    admin.post("/relays/drain", json!({"draining":true}));
    assert_eq!(admin.get("/relays")["draining"], true);
    assert_eq!(
        s.user
            .request(
                "POST",
                "/devices/123456789/session",
                json!({"version":nexdesk_directory::PROTOCOL_VERSION})
            )
            .status,
        503
    );
    admin.post("/relays/drain", json!({"draining":false}));
    let total = admin.get("/audit")["logs"].as_array().unwrap().len();
    assert!(total > 2);
    let audit = admin.get("/audit?page=1&page_size=2");
    assert_eq!(audit["logs"].as_array().unwrap().len(), 2);
    assert_eq!(audit["total"], total);
    assert_eq!(audit["page"], 1);
    assert_eq!(audit["page_size"], 2);
    let empty = admin.get("/audit?page=100&page_size=2");
    assert_eq!(empty["logs"], json!([]));
    assert_eq!(empty["total"], total);
    admin.post("/auth/logout", json!({}));
    assert_eq!(admin.request("GET", "/auth/me", Value::Null).status, 401);
}

#[test]
fn immediate_device_and_account_revocation_with_live_events() {
    let s = Server::new();
    let admin = open_signups(&s);
    let (user, session) = s.user.register("owner@example.test", &random());
    let uid = session["user"]["id"].as_str().unwrap();
    let host = Host::new();
    let (mut ws, r) = host.connect(
        &s.user,
        Some(json!({"hostname":"private-\nname","os_family":"macOS"})),
        None,
    );
    let id = r["device"].as_str().unwrap();
    user.post("/user/devices/bind", host.proof(&user, id));
    let mut events = user.watch();
    let list = admin.get("/devices?q=private&os=macOS&owner_filter=bound&status=online");
    assert_eq!(list["devices"][0]["device_id"], id);
    assert_eq!(list["devices"][0]["hostname"], "private-name");
    let users = admin.get("/users?q=owner&tier=free&status=active");
    assert_eq!(users["users"][0]["id"], uid);
    assert_eq!(users["total"], 1);
    assert_eq!(admin.get("/users?tier=pro")["total"], 0);
    assert_eq!(admin.get("/users?status=banned")["total"], 0);
    for response in [users, list, admin.get("/overview"), admin.get("/audit")] {
        for field in [
            "password_hash",
            "wrapped_avk",
            "ciphertext",
            "registration_key",
            "access_token",
            "refresh_hash",
            "user_vault_items",
            "totp_secret",
        ] {
            assert!(!response.to_string().contains(field), "unexpected {field}");
        }
    }
    let started = Instant::now();
    admin.post(&format!("/devices/{id}/ban"), json!({}));
    assert_eq!(ws.recv()["type"], "revoked");
    assert_eq!(events.recv()["action"], "ban");
    let offline = events.recv();
    assert_eq!(offline["online"], false);
    assert_eq!(ws.recv(), Value::Null);
    assert!(started.elapsed() < Duration::from_secs(1));
    assert_eq!(host.connect(&s.user, None, None).1["type"], "revoked");
    admin.post(&format!("/devices/{id}/unban"), json!({}));
    assert_eq!(events.recv()["action"], "unban");
    let (mut ws, back) = host.connect(&s.user, None, None);
    assert_eq!(back["device"], id);
    let online = events.recv();
    assert_eq!(online["device_id"], id);
    assert_eq!(online["online"], true);
    assert!(online["last_seen_at"].is_number());
    let started = Instant::now();
    admin.post(&format!("/users/{uid}/ban"), json!({}));
    assert_eq!(ws.recv()["type"], "revoked");
    assert_eq!(events.recv()["status"], "banned");
    assert!(started.elapsed() < Duration::from_secs(1));
    assert_eq!(user.request("GET", "/user/me", Value::Null).status, 401);
    assert_eq!(host.connect(&s.user, None, None).1["type"], "revoked");
    admin.post(&format!("/users/{uid}/unban"), json!({}));
    assert_eq!(
        s.user
            .request(
                "POST",
                "/auth/refresh",
                json!({"refresh_token":session["refresh_token"]})
            )
            .status,
        401
    );
    assert_eq!(host.connect(&s.user, None, None).1["device"], id);
    assert!(
        admin.get("/audit")["logs"]
            .as_array()
            .unwrap()
            .iter()
            .any(|e| e["action"] == "user.ban")
    );
}

// Complete the same scoped pairing used by the 1.0.0 host. The relay must
// withhold TURN until the host has accepted the authentication proof.
fn pair(host: &mut Socket, client: &Client, device: &str) -> Value {
    let headers = format!(
        "{}: {}\r\n",
        nexdesk_core::PAIRING_HEADER,
        nexdesk_core::SCOPED_PAIRING_VERSION
    );
    let route = client
        .raw(
            "POST",
            &format!("/api/v1/devices/{device}/session"),
            json!({"version":nexdesk_directory::PROTOCOL_VERSION}),
            &headers,
        )
        .json(200);
    assert_eq!(route["ice"]["servers"], json!([]));
    let mut ice = Value::Null;
    for step in ["start", "authenticate", "finish"] {
        let path = format!("/sessions/{}/{step}", route["id"].as_str().unwrap());
        let result = std::thread::scope(|scope| {
            let task = scope.spawn(|| client.post(&path, json!({})));
            let call = host.recv();
            assert_eq!(call["type"], "request");
            if step == "finish" {
                assert_eq!(
                    call["ice"]["servers"].as_array().unwrap().len(),
                    ice["servers"].as_array().unwrap().len()
                );
            } else {
                assert_eq!(call["ice"]["servers"], json!([]));
            }
            host.send(
                json!({"type":"reply","call":call["call"],"status":200,"body":{"accepted":true}}),
            );
            task.join().unwrap()
        });
        if step == "authenticate" {
            ice = result;
        }
    }
    ice
}

#[test]
fn private_key_legacy_host_pairing_cli_unban_and_capacity() {
    let enrollment = random();
    let s = Server::launch(&[
        ("NEXDESK_ENROLLMENT_KEY", &enrollment),
        ("NEXDESK_MAX_ONLINE", "1"),
        ("NEXDESK_MAX_DEVICES", "2"),
    ]);
    assert_eq!(s.user.get("/auth/config")["auth_mode"], "private_key");
    let host = Host::new();
    let (mut ws, reply) = host.connect(&s.user, None, Some(&enrollment));
    let id = reply["device"].as_str().unwrap();
    assert_eq!(
        pair(&mut ws, &s.user, id)["servers"]
            .as_array()
            .unwrap()
            .len(),
        1
    );
    let (_retry, known) = host.connect(&s.user, None, None);
    assert_eq!(known["device"], id);
    let second = Host::new();
    assert_eq!(
        second.detailed(&s.user, None)["type"],
        "enrollment_required"
    );
    assert_eq!(
        second.detailed(&s.user, Some(&enrollment))["type"],
        "enrollment_limited"
    );
    assert_eq!(
        Host::new().detailed(&s.user, Some(&enrollment))["type"],
        "enrollment_limited"
    );
    assert_eq!(
        s.db()
            .query_row("SELECT count(*) FROM device", [], |r| r.get::<_, i32>(0))
            .unwrap(),
        2
    );

    assert_eq!(
        s.user.get(&format!("/devices/{id}/presence"))["online"],
        true
    );
    let db = s.dir.path().join("control.sqlite3");
    let run = |command: &str| {
        Command::new(APP)
            .arg(command)
            .arg(&db)
            .arg(id)
            .output()
            .unwrap()
            .status
            .success()
    };
    assert!(run("revoke"));
    assert_eq!(host.connect(&s.user, None, None).1["type"], "revoked");
    assert!(run("unban"));
    assert_eq!(host.connect(&s.user, None, None).1["device"], id);
}

#[test]
fn guest_turn_policy_only_after_pairing_proof() {
    let s = Server::new();
    let admin = open_signups(&s);
    let (user, _) = s.user.register("turn@example.test", &random());
    let host = Host::new();
    let (mut ws, reply) = host.connect(&s.user, None, None);
    let id = reply["device"].as_str().unwrap();
    let lifetime = |ice: Value| {
        let expires = ice["servers"][0]["username"]
            .as_str()
            .unwrap()
            .split_once(':')
            .unwrap()
            .0
            .parse::<u64>()
            .unwrap();
        expires
            - std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_secs()
    };
    assert!((115..=120).contains(&lifetime(pair(&mut ws, &s.user, id))));
    admin.patch("/settings", json!({"guest_turn_policy":"allow"}));
    assert!((895..=900).contains(&lifetime(pair(&mut ws, &s.user, id))));
    admin.patch("/settings", json!({"guest_turn_policy":"deny"}));
    assert_eq!(pair(&mut ws, &s.user, id)["servers"], json!([]));
    assert!((895..=900).contains(&lifetime(pair(&mut ws, &user, id))));
    user.post("/user/devices/bind", host.proof(&user, id));
    assert!((895..=900).contains(&lifetime(pair(&mut ws, &s.user, id))));
}

fn rfc_test_seed_code() -> String {
    use ring::hmac;
    let step = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap()
        .as_secs()
        / 30;
    let k = hmac::Key::new(hmac::HMAC_SHA1_FOR_LEGACY_USE_ONLY, b"12345678901234567890");
    let tag = hmac::sign(&k, &step.to_be_bytes());
    let b = tag.as_ref();
    let start = (b[19] & 15) as usize;
    let number = u32::from_be_bytes(b[start..start + 4].try_into().unwrap()) & 0x7fff_ffff;
    format!("{:06}", number % 1_000_000)
}

#[test]
fn optional_admin_totp_is_required_and_each_step_can_only_be_used_once() {
    let s = Server::new();
    let pass = random();
    let init = Command::new(APP)
        .arg("init-ops-admin")
        .arg(s.dir.path().join("control.sqlite3"))
        .arg("secure")
        .env("NEXDESK_OPS_ADMIN_PASSWORD", &pass)
        .env("NEXDESK_OPS_ADMIN_TOTP", "1")
        .output()
        .unwrap();
    assert!(init.status.success());
    let out = String::from_utf8(init.stdout).unwrap();
    let key = out
        .lines()
        .find_map(|l| l.strip_prefix("TOTP Base32: "))
        .unwrap();
    assert_eq!(key.len(), 32);
    assert!(!out.contains(&pass));
    let login = |code: Value| {
        s.ops.request(
            "POST",
            "/auth/login",
            json!({"username":"secure","password":pass,"totp":code}),
        )
    };
    let challenge = login(Value::Null);
    assert!(challenge.cookies().is_empty());
    let challenge = challenge.json(200);
    assert_eq!(challenge["totp_required"], true);
    assert_eq!(challenge["expires_in"], 300);
    assert!(challenge.get("access_token").is_none());
    assert!(challenge.get("admin").is_none());
    for n in 1..=5 {
        let failed = s.ops.request(
            "POST",
            "/auth/login/totp",
            json!({"challenge_token":challenge["challenge_token"],"totp":"wrong"}),
        );
        assert!(failed.cookies().is_empty());
        assert_eq!(
            failed.json(401)["code"],
            if n == 5 {
                "challenge_expired"
            } else {
                "invalid_totp"
            }
        );
    }
    assert_eq!(
        s.db()
            .query_row("SELECT count(*) FROM ops_login_challenges", [], |r| r
                .get::<_, i64>(0))
            .unwrap(),
        0
    );
    assert_eq!(login(json!("wrong")).status, 401);
    // Use the published RFC 6238 SHA-1 test seed to generate an independent
    // live code. The binary also checks the current time and persists its step.
    s.db().execute("UPDATE ops_admins SET totp_secret='GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ' WHERE username='secure'",[]).unwrap();
    let code = json!(rfc_test_seed_code());
    assert_eq!(login(code.clone()).status, 200);
    assert_eq!(login(code).status, 401);
}

#[test]
fn ops_totp_setup_and_password_errors_preserve_the_session() {
    let s = Server::new();
    let current = s.admin();
    let other = s.admin();
    let setup = current.post("/auth/totp/setup", json!({}));
    assert_eq!(setup["expires_in"], 600);
    let token = setup["setup_token"].as_str().unwrap();
    let enable = |ticket: &str, password: &str| {
        current
            .request(
                "POST",
                "/auth/totp/enable",
                json!({"setup_token":ticket,"current_password":password,"totp":"invalid"}),
            )
            .json(401)
    };
    assert_eq!(
        enable(&format!("{token}x"), &s.password)["code"],
        "setup_expired"
    );
    assert_eq!(enable(token, "wrong")["code"], "invalid_password");
    assert_eq!(enable(token, &s.password)["code"], "invalid_totp");
    assert_eq!(current.get("/auth/me")["totp_enabled"], false);
    let login = |password: &str| {
        s.ops.request(
            "POST",
            "/auth/login",
            json!({"username":"root","password":password}),
        )
    };
    let next = random();
    let form = |password: &str| json!({"current_password":password,"new_password":next});
    let wrong = current
        .request("POST", "/auth/password", form("wrong"))
        .json(401);
    assert_eq!(wrong["code"], "invalid_password");
    assert_eq!(other.get("/auth/me")["username"], "root");
    current.post("/auth/password", form(&s.password));
    assert_eq!(current.get("/auth/me")["username"], "root");
    assert_eq!(
        other.request("GET", "/auth/me", Value::Null).json(401)["code"],
        "unauthorized"
    );
    assert_eq!(login(&s.password).status, 401);
    assert_eq!(login(&next).status, 200);
}

#[test]
fn ops_second_factor_is_one_use_even_across_parallel_requests() {
    let s = Server::new();
    s.db().execute("UPDATE ops_admins SET totp_secret='GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ' WHERE username='root'",[]).unwrap();
    let begin = || {
        s.ops.post(
            "/auth/login",
            json!({"username":"root","password":s.password,"totp":"  "}),
        )
    };
    let first = begin();
    let second = begin();
    let code = rfc_test_seed_code();
    let finish = |challenge: &Value| {
        s.ops.request(
            "POST",
            "/auth/login/totp",
            json!({"challenge_token":challenge["challenge_token"],"totp":code}),
        )
    };
    let (a, b) = std::thread::scope(|scope| {
        let pending = scope.spawn(|| finish(&first));
        (finish(&first), pending.join().unwrap())
    });
    let (accepted, rejected) = if a.status == 200 { (a, b) } else { (b, a) };
    assert!(accepted.cookies().starts_with("nexdesk_ops="));
    assert_eq!(accepted.json(200)["admin"]["totp_enabled"], true);
    assert_eq!(rejected.json(401)["code"], "challenge_expired");
    assert_eq!(finish(&second).json(401)["code"], "invalid_totp");
    assert_eq!(
        s.db()
            .query_row("SELECT count(*) FROM ops_sessions", [], |r| r
                .get::<_, i64>(0))
            .unwrap(),
        1
    );
    assert_eq!(
        s.db()
            .query_row(
                "SELECT count(*) FROM audit_logs WHERE action='admin.login'",
                [],
                |r| r.get::<_, i64>(0)
            )
            .unwrap(),
        1
    );
}
