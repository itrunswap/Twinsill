use super::rows;
use crate::api::{Api, Fault, text, token};
use rusqlite::{Connection, OptionalExtension, params};
use serde::Deserialize;
use serde_json::{Value, json};

pub const ACCESS_SECONDS: i64 = 900;
pub const REFRESH_SECONDS: i64 = 30 * 86400;

pub struct Principal {
    pub user: String,
    pub session: String,
    pub expires: i64,
}

pub struct Session {
    pub access_hash: String,
    pub refresh_hash: String,
}

pub struct Client {
    pub client_kind: String,
    pub client_label: String,
    pub ip_masked: String,
}

impl Client {
    pub fn validate(&self) -> Api<()> {
        text(&self.client_kind, 32)?;
        text(&self.client_label, 128)
    }
}

#[derive(Deserialize)]
pub struct Wrapped {
    pub vault_salt: Option<String>,
    pub vault_kdf_ver: Option<u32>,
    pub wrapped_avk: String,
    pub wrapped_avk_iv: String,
}

impl Wrapped {
    pub fn validate(&self, registration: bool) -> Api<()> {
        if let Some(salt) = &self.vault_salt {
            text(salt, 256)?;
        } else if registration {
            return Err(Fault::invalid());
        }
        if self.vault_kdf_ver == Some(0) {
            return Err(Fault::invalid());
        }
        text(&self.wrapped_avk, 4096)?;
        text(&self.wrapped_avk_iv, 256)
    }
}

pub struct NewAccount {
    pub email: String,
    pub display_name: String,
    pub password_hash: String,
    pub invite: Option<String>,
    pub vault: Wrapped,
}

pub trait Accounts {
    fn settings(&self) -> Api<Value>;
    fn register_user(&self, account: NewAccount) -> Api<String>;
    fn password(&self, email: &str) -> Api<Option<String>>;
    fn login(&self, email: &str, verified: &str) -> Api<(String, Value)>;
    fn user(&self, id: &str) -> Api<Value>;
    fn issue(&self, user: &str, client: &Client, session: &Session) -> Api<()>;
    fn authorize(&self, access: &str) -> Api<Principal>;
    fn rotate(&self, refresh: &str, session: &Session) -> Api<Principal>;
    fn revoke_session(&self, owner: &str, id: &str) -> Api<()>;
    fn sessions(&self, owner: &str) -> Api<Vec<Value>>;
    fn current_hash(&self, id: &str) -> Api<String>;
    fn reset_password(&self, email: &str, digest: &str, next: &str, vault: Wrapped) -> Api<String>;
    fn change_password(
        &self,
        p: &Principal,
        current: &str,
        next: &str,
        vault: Wrapped,
        revoke: bool,
    ) -> Api<()>;
    fn start_flow(&self, kind: &str, label: &str, key: Option<String>) -> Api<Value>;
    fn lookup_flow(&self, id: Option<&str>, code: Option<&str>) -> Api<Value>;
    fn approve(
        &self,
        user: &str,
        id: &str,
        code: Option<String>,
        sealed: Option<String>,
    ) -> Api<()>;
    fn poll(&self, id: &str, ip: &str, session: &Session) -> Api<Value>;
    fn turn_policy(&self, device: &str, access: Option<&str>) -> Api<String>;
}

pub(super) fn quotas(tier: &str) -> Api<(u32, u32, bool)> {
    match tier {
        "free" => Ok((5, 12, false)),
        "pro" => Ok((50, 50, true)),
        "unlimited" => Ok((i32::MAX as u32, 0, true)),
        _ => Err(Fault::invalid()),
    }
}

pub(super) fn invalidate(db: &Connection, owner: &str, keep: Option<&str>) -> Api<()> {
    let revoke_sessions = "UPDATE user_sessions
             SET revoked_at=unixepoch()
             WHERE user_id=?1 AND id IS NOT ?2 AND revoked_at IS NULL";
    let expire_challenges = "UPDATE auth_challenges
             SET status='expired', sealed_avk=NULL
             WHERE approved_user=?1 AND status='approved'";
    db.execute(revoke_sessions, params![owner, keep])?;
    db.execute(expire_challenges, [owner])?;
    Ok(())
}

impl Accounts for Connection {
    fn settings(&self) -> Api<Value> {
        let public_settings = "SELECT key, value
             FROM platform_settings
             WHERE key IN
                 ('registration_mode','guest_turn_policy','latest_client_ver','min_client_ver')";
        let mut data = json!({});
        let mut stmt = self.prepare(public_settings)?;
        let mut items = stmt.query([])?;
        while let Some(row) = items.next()? {
            data[row.get::<_, String>(0)?] = row.get::<_, String>(1)?.into();
        }
        Ok(data)
    }

    fn register_user(&self, account: NewAccount) -> Api<String> {
        let consume_invite = "UPDATE invite_codes
             SET used_count=used_count+1
             WHERE code=?1 AND used_count<max_uses AND (expires_at IS NULL OR expires_at>unixepoch())
             RETURNING default_tier";
        let insert_user =
            "INSERT INTO users(id, email, display_name, password_hash, plan_tier, max_devices,
                 relay_bw_mbps, ai_enabled, vault_salt, vault_kdf_ver, wrapped_avk, wrapped_avk_iv,
                 created_at)
             VALUES(?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11,?12, unixepoch())
             ON CONFLICT(email) DO NOTHING";
        let tier = match self.settings()?["registration_mode"].as_str() {
            Some("open") => "free".to_owned(),
            Some("invite") => self
                .query_row(consume_invite, [account.invite], |row| {
                    row.get::<_, String>(0)
                })
                .optional()?
                .ok_or_else(|| Fault::denied("invalid_invite"))?,
            _ => return Err(Fault::denied("registration_closed")),
        };
        let (limit, bw, ai) = quotas(&tier)?;
        let id = token()?;
        let v = account.vault;
        let inserted = self.execute(
            insert_user,
            params![
                id,
                account.email,
                account.display_name,
                account.password_hash,
                tier,
                limit,
                bw,
                ai,
                v.vault_salt,
                v.vault_kdf_ver.unwrap_or(1),
                v.wrapped_avk.as_bytes(),
                v.wrapped_avk_iv.as_bytes()
            ],
        )?;
        if inserted == 0 {
            return Err(Fault::conflict("email_taken"));
        }
        Ok(id)
    }

    fn password(&self, email: &str) -> Api<Option<String>> {
        Ok(self
            .query_row(
                "SELECT password_hash FROM users WHERE email=?1",
                [email],
                |r| r.get(0),
            )
            .optional()?)
    }

    fn login(&self, email: &str, verified: &str) -> Api<(String, Value)> {
        let load_vault = "SELECT id, vault_salt, vault_kdf_ver, CAST(wrapped_avk AS TEXT), CAST(wrapped_avk_iv AS
                 TEXT)
             FROM users
             WHERE email=?1 AND password_hash=?2 AND status<>'banned'";
        self.query_row(load_vault, [email, verified], |r| {
            Ok((
                r.get(0)?,
                json!({
                    "vault_salt": r.get::<_, String>(1)?,
                    "vault_kdf_ver": r.get::<_, u32>(2)?,
                    "wrapped_avk": r.get::<_, String>(3)?,
                    "wrapped_avk_iv": r.get::<_, String>(4)?,
                }),
            ))
        })
        .optional()?
        .ok_or_else(Fault::unauthorized)
    }

    fn user(&self, id: &str) -> Api<Value> {
        let summary =
            "SELECT id, email, display_name, plan_tier, max_devices, relay_bw_mbps, ai_enabled,
                 status, created_at, last_login_at,(SELECT COUNT(*)
             FROM user_device_bindings
             WHERE user_id=users.id)
             FROM users
             WHERE id=?1";
        self.query_row(summary, [id], user_summary)
            .optional()?
            .ok_or_else(Fault::missing)
    }

    fn issue(&self, user: &str, client: &Client, session: &Session) -> Api<()> {
        let insert_session = "INSERT INTO user_sessions(id, user_id, refresh_hash, access_hash, client_kind,
                 client_label, ip_masked, expires_at, access_expires_at, created_at, last_used_at)
             VALUES(?1,?2,?3,?4,?5,?6,?7, unixepoch()+?8, unixepoch()+?9, unixepoch(), unixepoch())";
        if self.execute(
            "UPDATE users SET last_login_at=unixepoch() WHERE id=?1 AND status<>'banned'",
            [user],
        )? == 0
        {
            return Err(Fault::unauthorized());
        }
        self.execute(
            "DELETE FROM user_sessions WHERE expires_at<=unixepoch()",
            [],
        )?;
        self.execute(
            insert_session,
            params![
                token()?,
                user,
                session.refresh_hash,
                session.access_hash,
                client.client_kind,
                client.client_label,
                client.ip_masked,
                REFRESH_SECONDS,
                ACCESS_SECONDS
            ],
        )?;
        Ok(())
    }

    fn authorize(&self, access: &str) -> Api<Principal> {
        let active_session = "SELECT s.user_id, s.id, s.access_expires_at
             FROM user_sessions s JOIN users u ON u.id=s.user_id
             WHERE access_hash=?1 AND revoked_at IS NULL AND expires_at>unixepoch() AND
                 access_expires_at>unixepoch() AND u.status<>'banned'";
        self.query_row(active_session, [access], principal)
            .optional()?
            .ok_or_else(Fault::unauthorized)
    }

    fn rotate(&self, refresh: &str, session: &Session) -> Api<Principal> {
        let rotate_tokens = "UPDATE user_sessions
             SET refresh_hash=?2, access_hash=?3, access_expires_at=unixepoch()+?4,
                 expires_at=unixepoch()+?5, last_used_at=unixepoch()
             WHERE refresh_hash=?1 AND revoked_at IS NULL AND expires_at>unixepoch()
             AND EXISTS(SELECT 1
             FROM users
             WHERE id=user_id AND status<>'banned')
             RETURNING user_id, id, access_expires_at";
        self.query_row(
            rotate_tokens,
            params![
                refresh,
                session.refresh_hash,
                session.access_hash,
                ACCESS_SECONDS,
                REFRESH_SECONDS
            ],
            principal,
        )
        .optional()?
        .ok_or_else(Fault::unauthorized)
    }

    fn revoke_session(&self, owner: &str, id: &str) -> Api<()> {
        let revoke = "UPDATE user_sessions
             SET revoked_at=unixepoch()
             WHERE user_id=?1 AND id=?2 AND revoked_at IS NULL";
        if self.execute(revoke, [owner, id])? == 0 {
            return Err(Fault::missing());
        }
        Ok(())
    }

    fn sessions(&self, owner: &str) -> Api<Vec<Value>> {
        let list_sessions =
            "SELECT id, client_kind, client_label, ip_masked, created_at, last_used_at, expires_at
             FROM user_sessions
             WHERE user_id=?1 AND revoked_at IS NULL AND expires_at>unixepoch()
             ORDER BY last_used_at DESC";
        rows(self, list_sessions, [owner], |r| {
            Ok(json!({
                "id": r.get::<_, String>(0)?,
                "client_kind": r.get::<_, String>(1)?,
                "client_label": r.get::<_, String>(2)?,
                "ip_masked": r.get::<_, String>(3)?,
                "created_at": r.get::<_, i64>(4)?,
                "last_used_at": r.get::<_, i64>(5)?,
                "expires_at": r.get::<_, i64>(6)?,
            }))
        })
    }

    fn current_hash(&self, id: &str) -> Api<String> {
        Ok(
            self.query_row("SELECT password_hash FROM users WHERE id=?1", [id], |r| {
                r.get(0)
            })?,
        )
    }

    fn change_password(
        &self,
        p: &Principal,
        current: &str,
        next: &str,
        v: Wrapped,
        revoke: bool,
    ) -> Api<()> {
        let update_password = "UPDATE users
             SET password_hash=?3, wrapped_avk=?4, wrapped_avk_iv=?5, vault_salt=COALESCE(?6,
                 vault_salt), vault_kdf_ver=COALESCE(?7, vault_kdf_ver)
             WHERE id=?1 AND password_hash=?2";
        if self.execute(
            update_password,
            params![
                p.user,
                current,
                next,
                v.wrapped_avk.as_bytes(),
                v.wrapped_avk_iv.as_bytes(),
                v.vault_salt,
                v.vault_kdf_ver
            ],
        )? == 0
        {
            return Err(Fault::unauthorized());
        }
        self.execute(
            "DELETE FROM password_reset_codes WHERE user_id=?1 AND used_at IS NULL",
            [&p.user],
        )?;
        if revoke {
            invalidate(self, &p.user, Some(&p.session))?;
        }
        Ok(())
    }

    fn reset_password(&self, email: &str, digest: &str, next: &str, vault: Wrapped) -> Api<String> {
        // Claim the code and check the account in one conditional write. A failed
        // session issue rolls this back together with the key and vault changes.
        let user = self
            .query_row(
                "UPDATE password_reset_codes SET used_at=unixepoch()
             WHERE code_hash=?1 AND used_at IS NULL AND expires_at>unixepoch()
             AND user_id=(SELECT id FROM users WHERE email=?2 AND status<>'banned')
             RETURNING user_id",
                [digest, email],
                |row| row.get::<_, String>(0),
            )
            .optional()?
            .ok_or_else(Fault::unauthorized)?;
        self.execute(
            "UPDATE users SET password_hash=?2, vault_salt=?3, vault_kdf_ver=?4,
             wrapped_avk=?5, wrapped_avk_iv=?6 WHERE id=?1",
            params![
                user,
                next,
                vault.vault_salt,
                vault.vault_kdf_ver,
                vault.wrapped_avk.as_bytes(),
                vault.wrapped_avk_iv.as_bytes()
            ],
        )?;
        // A new AVK cannot decrypt the previous items. Device ownership is independent.
        self.execute("DELETE FROM user_vault_items WHERE user_id=?1", [&user])?;
        invalidate(self, &user, None)?;
        Ok(user)
    }

    fn start_flow(&self, kind: &str, label: &str, key: Option<String>) -> Api<Value> {
        let start_challenge =
            "INSERT INTO auth_challenges(code_id, user_code, kind, client_label, ephemeral_pubkey,
                 expires_at, created_at)
             VALUES(?1,?2,?3,?4,?5, unixepoch()+300, unixepoch())
             ON CONFLICT(user_code) DO NOTHING";
        self.execute(
            "DELETE FROM auth_challenges WHERE expires_at<=unixepoch()-600",
            [],
        )?;
        let id = token()?;
        for _ in 0..16 {
            let code = crate::credentials::user_code()?;
            if self.execute(start_challenge, params![id, code, kind, label, key])? == 1 {
                return Ok(json!({"code_id":id,"user_code":code,"expires_in":300}));
            }
        }
        Err(Fault::busy())
    }

    fn lookup_flow(&self, id: Option<&str>, code: Option<&str>) -> Api<Value> {
        let pending = "SELECT code_id, user_code, kind, client_label, ephemeral_pubkey, expires_at
             FROM auth_challenges
             WHERE (code_id=?1 OR user_code=?2) AND status='pending' AND expires_at>unixepoch()";
        self.query_row(pending, params![id, code], |r| {
            Ok(json!({
                "code_id": r.get::<_, String>(0)?,
                "user_code": r.get::<_, String>(1)?,
                "kind": r.get::<_, String>(2)?,
                "client_label": r.get::<_, String>(3)?,
                "ephemeral_pubkey": r.get::<_, Option<String>>(4)?,
                "expires_at": r.get::<_, i64>(5)?,
            }))
        })
        .optional()?
        .ok_or_else(Fault::missing)
    }

    fn approve(
        &self,
        user: &str,
        id: &str,
        code: Option<String>,
        sealed: Option<String>,
    ) -> Api<()> {
        let approve_challenge = "UPDATE auth_challenges
             SET approved_user=?1, sealed_avk=?2, status='approved'
             WHERE code_id=?3 AND status='pending' AND expires_at>unixepoch() AND (?4 IS NULL OR
                 user_code=?4)";
        let changed = self.execute(
            approve_challenge,
            params![user, sealed.as_deref().map(str::as_bytes), id, code],
        )?;
        if changed == 0 {
            return Err(Fault::denied("invalid_challenge"));
        }
        Ok(())
    }

    fn poll(&self, id: &str, ip: &str, session: &Session) -> Api<Value> {
        let approved_challenge =
            "SELECT approved_user, kind, client_label, CAST(sealed_avk AS TEXT)
             FROM auth_challenges
             WHERE code_id=?1";
        let (status, expired) = self
            .query_row(
                "SELECT status,expires_at<=unixepoch() FROM auth_challenges WHERE code_id=?1",
                [id],
                |r| Ok((r.get::<_, String>(0)?, r.get::<_, bool>(1)?)),
            )
            .optional()?
            .ok_or_else(Fault::missing)?;
        if status == "consumed" {
            return Err(Fault::conflict("already_consumed"));
        }
        if expired || status == "expired" {
            self.execute(
                "UPDATE auth_challenges SET status='expired',sealed_avk=NULL WHERE code_id=?1",
                [id],
            )?;
            return Ok(json!({"status":"expired"}));
        }
        if status == "pending" {
            return Ok(json!({"status":"pending"}));
        }
        let (user, client, sealed) = self.query_row(approved_challenge, [id], |r| {
            Ok((
                r.get::<_, String>(0)?,
                Client {
                    client_kind: r.get(1)?,
                    client_label: r.get(2)?,
                    ip_masked: ip.to_owned(),
                },
                r.get::<_, Option<String>>(3)?,
            ))
        })?;
        self.execute(
            "UPDATE auth_challenges SET status='consumed',sealed_avk=NULL WHERE code_id=?1",
            [id],
        )?;
        self.issue(&user, &client, session)?;
        Ok(json!({"status":"approved","user":self.user(&user)?,"sealed_avk":sealed}))
    }

    fn turn_policy(&self, device: &str, access: Option<&str>) -> Api<String> {
        let authenticated = "SELECT EXISTS(SELECT 1
             FROM user_device_bindings b JOIN users u ON b.user_id=u.id
             WHERE b.device_id=?1 AND u.status='active')
             OR EXISTS(SELECT 1
             FROM user_sessions s JOIN users u ON s.user_id=u.id
             WHERE access_hash=?2 AND revoked_at IS NULL AND access_expires_at>unixepoch() AND
                 expires_at>unixepoch() AND u.status<>'banned')";
        let allowed: bool = self.query_row(authenticated, params![device, access], |r| r.get(0))?;
        if allowed {
            return Ok("allow".into());
        }
        Ok(self.query_row(
            "SELECT value FROM platform_settings WHERE key='guest_turn_policy'",
            [],
            |r| r.get(0),
        )?)
    }
}

fn principal(r: &rusqlite::Row<'_>) -> rusqlite::Result<Principal> {
    Ok(Principal {
        user: r.get(0)?,
        session: r.get(1)?,
        expires: r.get(2)?,
    })
}

pub(super) fn user_summary(r: &rusqlite::Row<'_>) -> rusqlite::Result<Value> {
    Ok(json!({
        "id": r.get::<_, String>(0)?,
        "email": r.get::<_, String>(1)?,
        "display_name": r.get::<_, String>(2)?,
        "plan_tier": r.get::<_, String>(3)?,
        "max_devices": r.get::<_, u32>(4)?,
        "relay_bw_mbps": r.get::<_, u32>(5)?,
        "ai_enabled": r.get::<_, bool>(6)?,
        "status": r.get::<_, String>(7)?,
        "created_at": r.get::<_, i64>(8)?,
        "last_login_at": r.get::<_, Option<i64>>(9)?,
        "bound_devices": r.get::<_, u32>(10)?,
    }))
}
