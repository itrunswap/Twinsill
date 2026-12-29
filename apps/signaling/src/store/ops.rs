//! Governance projections are allowlists. No user key material, bearer
//! credentials, vault records or live route identifiers enter these results.
use super::{
    accounts::{invalidate, quotas, user_summary},
    rows,
};
use crate::api::{Api, Fault, hash, text, token};
use rusqlite::{Connection, OptionalExtension, params};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

pub struct AdminLogin {
    pub id: String,
    pub hash: String,
    pub secret: Option<String>,
}

#[derive(Serialize)]
pub struct Admin {
    pub id: String,
    pub username: String,
    pub role: String,
    pub totp_enabled: bool,
}

pub struct AdminChallenge {
    pub admin_id: String,
    pub username: String,
    pub password_hash: String,
    pub totp_secret: String,
    pub attempts: u32,
    pub last_step: Option<u64>,
}

fn login_row(row: &rusqlite::Row<'_>) -> rusqlite::Result<AdminLogin> {
    Ok(AdminLogin {
        id: row.get(0)?,
        hash: row.get(1)?,
        secret: row.get(2)?,
    })
}

fn admin_row(row: &rusqlite::Row<'_>) -> rusqlite::Result<Admin> {
    Ok(Admin {
        id: row.get(0)?,
        username: row.get(1)?,
        role: row.get(2)?,
        totp_enabled: row.get(3)?,
    })
}

fn admin_summary(row: &rusqlite::Row<'_>) -> rusqlite::Result<Value> {
    let mut admin = json!(admin_row(row)?);
    admin["created_at"] = row.get::<_, i64>(4)?.into();
    Ok(admin)
}

fn admin_name(db: &Connection, id: &str) -> Api<String> {
    db.query_row("SELECT username FROM ops_admins WHERE id=?1", [id], |r| {
        r.get(0)
    })
    .optional()?
    .ok_or_else(Fault::missing)
}

fn clear_challenges(db: &Connection, id: &str) -> Api<()> {
    db.execute("DELETE FROM ops_login_challenges WHERE admin_id=?1", [id])?;
    Ok(())
}

#[derive(Deserialize, Default)]
pub struct Filter {
    pub q: Option<String>,
    pub tier: Option<String>,
    pub status: Option<String>,
    pub os: Option<String>,
    pub owner_filter: Option<String>,
    pub page: Option<u32>,
    pub page_size: Option<u32>,
}

impl Filter {
    pub fn window(&self) -> (usize, usize) {
        let limit = self.page_size.unwrap_or(100).clamp(1, 500);
        let start = self
            .page
            .unwrap_or(1)
            .saturating_sub(1)
            .saturating_mul(limit);
        (start as usize, limit as usize)
    }
}

#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub struct Plan {
    pub plan_tier: Option<String>,
    max_devices: Option<u32>,
    relay_bw_mbps: Option<u32>,
    ai_enabled: Option<bool>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Invite {
    default_tier: Option<String>,
    max_uses: Option<u32>,
    expires_in_days: Option<u32>,
}

pub trait Governance {
    fn create_admin(&self, username: &str, password: &str, secret: Option<&str>) -> Api<()>;
    fn admin_login(&self, name: &str) -> Api<Option<AdminLogin>>;
    fn admin_issue(&self, login: &AdminLogin, step: Option<u64>, digest: &str) -> Api<Admin>;
    fn admin(&self, digest: &str) -> Api<Admin>;
    fn admin_logout(&self, digest: &str) -> Api<()>;
    fn admin_secret(&self, id: &str) -> Api<AdminLogin>;
    fn admin_challenge_create(&self, login: &AdminLogin, digest: &str) -> Api<()>;
    fn admin_challenge_lookup(&self, digest: &str) -> Api<Option<AdminChallenge>>;
    fn admin_challenge_fail(&self, digest: &str) -> Api<bool>;
    fn admin_challenge_consume(
        &self,
        challenge_digest: &str,
        login: &AdminLogin,
        step: u64,
        session_digest: &str,
    ) -> Api<Admin>;
    fn change_admin_password(
        &self,
        id: &str,
        expected_hash: &str,
        new_hash: &str,
        keep_session_digest: &str,
    ) -> Api<()>;
    fn enable_admin_totp(
        &self,
        id: &str,
        expected_hash: &str,
        secret: &str,
        step: u64,
    ) -> Api<Admin>;
    fn disable_admin_totp(
        &self,
        id: &str,
        expected_hash: &str,
        expected_secret: &str,
        step: u64,
    ) -> Api<()>;
    fn list_admins(&self) -> Api<Vec<Value>>;
    fn create_ops_admin(&self, actor_id: &str, username: &str, password_hash: &str) -> Api<Value>;
    fn reset_admin_password(&self, actor_id: &str, target_id: &str, new_hash: &str) -> Api<()>;
    fn reset_admin_totp(&self, actor_id: &str, target_id: &str) -> Api<()>;
    fn delete_admin(&self, actor_id: &str, target_id: &str) -> Api<()>;
    fn overview(&self) -> Api<Value>;
    fn list_users(&self, filter: Filter) -> Api<(Vec<Value>, i64)>;
    fn plan(&self, id: &str, plan: Plan) -> Api<()>;
    fn ban_user(&self, id: &str, ban: bool) -> Api<Vec<String>>;
    fn issue_reset_code(&self, admin: &str, user: &str) -> Api<Value>;
    fn list_devices(&self, filter: &Filter) -> Api<Vec<Value>>;
    fn ban_device(&self, id: &str, ban: bool) -> Api<Option<String>>;
    fn invites(&self) -> Api<Vec<Value>>;
    fn invite(&self, admin: &str, invite: Invite) -> Api<Value>;
    fn remove_invite(&self, code: &str) -> Api<()>;
    fn configure(&self, patch: &Value) -> Api<()>;
    fn audit(&self, admin: &str, action: &str, target: &str, detail: &Value) -> Api<()>;
    fn logs(&self, offset: usize, limit: usize) -> Api<Vec<Value>>;
    fn log_count(&self) -> Api<i64>;
}

impl Governance for Connection {
    fn create_admin(&self, username: &str, password: &str, secret: Option<&str>) -> Api<()> {
        let insert_admin =
            "INSERT INTO ops_admins(id, username, password_hash, totp_secret, created_at)
             VALUES(?1,?2,?3,?4, unixepoch())
             ON CONFLICT(username) DO NOTHING";
        let log_creation = "INSERT INTO audit_logs(actor_kind, actor_id, action, target_id, detail_json, created_at)
             VALUES('cli','local','admin.init',?1,'{}', unixepoch())";
        let id = token()?;
        if self.execute(insert_admin, params![id, username, password, secret])? == 0 {
            return Err(Fault::conflict("admin_exists"));
        }
        self.execute(log_creation, [id])?;
        Ok(())
    }

    fn admin_login(&self, name: &str) -> Api<Option<AdminLogin>> {
        Ok(self
            .query_row(
                "SELECT id,password_hash,totp_secret FROM ops_admins WHERE username=?1",
                [name],
                login_row,
            )
            .optional()?)
    }

    fn admin_secret(&self, id: &str) -> Api<AdminLogin> {
        self.query_row(
            "SELECT id,password_hash,totp_secret FROM ops_admins WHERE id=?1",
            [id],
            login_row,
        )
        .optional()?
        .ok_or_else(Fault::unauthorized)
    }

    fn admin_challenge_create(&self, login: &AdminLogin, digest: &str) -> Api<()> {
        self.execute(
            "DELETE FROM ops_login_challenges WHERE expires_at<=unixepoch()",
            [],
        )?;
        let created = self.execute(
            "INSERT INTO ops_login_challenges(token_hash,admin_id,password_hash,attempts,expires_at)
             SELECT ?1,id,password_hash,0,unixepoch()+300 FROM ops_admins
             WHERE id=?2 AND password_hash=?3 AND totp_secret=?4 AND role='superadmin'",
            params![digest, login.id, login.hash, login.secret],
        )?;
        if created == 0 {
            return Err(Fault::unauthorized());
        }
        Ok(())
    }

    fn admin_challenge_lookup(&self, digest: &str) -> Api<Option<AdminChallenge>> {
        Ok(self.query_row(
            "SELECT a.id,a.username,a.password_hash,a.totp_secret,c.attempts,a.last_totp_step
             FROM ops_login_challenges c JOIN ops_admins a ON c.admin_id=a.id
             WHERE c.token_hash=?1 AND c.expires_at>unixepoch() AND c.attempts<5
             AND c.password_hash=a.password_hash AND a.totp_secret IS NOT NULL AND a.role='superadmin'",
            [digest],
            |r| Ok(AdminChallenge {
                admin_id: r.get(0)?,
                username: r.get(1)?,
                password_hash: r.get(2)?,
                totp_secret: r.get(3)?,
                attempts: r.get(4)?,
                last_step: r.get(5)?,
            }),
        ).optional()?)
    }

    fn admin_challenge_fail(&self, digest: &str) -> Api<bool> {
        let attempts: Option<u32> = self
            .query_row(
                "UPDATE ops_login_challenges SET attempts=attempts+1
             WHERE token_hash=?1 AND expires_at>unixepoch() RETURNING attempts",
                [digest],
                |r| r.get(0),
            )
            .optional()?;
        if attempts.is_some_and(|n| n < 5) {
            return Ok(false);
        }
        self.execute(
            "DELETE FROM ops_login_challenges WHERE token_hash=?1",
            [digest],
        )?;
        Ok(true)
    }

    fn admin_challenge_consume(
        &self,
        challenge_digest: &str,
        login: &AdminLogin,
        step: u64,
        session_digest: &str,
    ) -> Api<Admin> {
        if login.secret.is_none()
            || self.execute(
                "DELETE FROM ops_login_challenges WHERE token_hash=?1 AND admin_id=?2
             AND password_hash=?3 AND expires_at>unixepoch() AND attempts<5",
                params![challenge_digest, login.id, login.hash],
            )? == 0
        {
            return Err(Fault::unauthorized());
        }
        // Called inside Registry::run(Write) with the same transaction as admin_issue.
        self.admin_issue(login, Some(step), session_digest)
    }

    fn change_admin_password(
        &self,
        id: &str,
        expected_hash: &str,
        new_hash: &str,
        keep_session_digest: &str,
    ) -> Api<()> {
        if self.execute(
            "UPDATE ops_admins SET password_hash=?3 WHERE id=?1 AND password_hash=?2",
            params![id, expected_hash, new_hash],
        )? == 0
        {
            return Err(Fault::unauthorized_with("invalid_password"));
        }
        self.execute(
            "DELETE FROM ops_sessions WHERE admin_id=?1 AND token_hash<>?2",
            [id, keep_session_digest],
        )?;
        clear_challenges(self, id)?;
        self.audit(id, "admin.password", id, &json!({}))
    }

    fn enable_admin_totp(
        &self,
        id: &str,
        expected_hash: &str,
        secret: &str,
        step: u64,
    ) -> Api<Admin> {
        let admin = self
            .query_row(
                "UPDATE ops_admins SET totp_secret=?3,last_totp_step=?4
             WHERE id=?1 AND password_hash=?2 AND totp_secret IS NULL
             RETURNING id,username,role,totp_secret IS NOT NULL",
                params![id, expected_hash, secret, step],
                admin_row,
            )
            .optional()?;
        let Some(admin) = admin else {
            if self.admin_secret(id)?.secret.is_some() {
                return Err(Fault::conflict("totp_already_enabled"));
            }
            return Err(Fault::unauthorized_with("invalid_password"));
        };
        clear_challenges(self, id)?;
        self.audit(id, "admin.totp.enable", id, &json!({}))?;
        Ok(admin)
    }

    fn disable_admin_totp(
        &self,
        id: &str,
        expected_hash: &str,
        expected_secret: &str,
        step: u64,
    ) -> Api<()> {
        if self.execute(
            "UPDATE ops_admins SET totp_secret=NULL,last_totp_step=NULL
             WHERE id=?1 AND password_hash=?2 AND totp_secret=?3 AND COALESCE(last_totp_step,-1)<?4",
            params![id, expected_hash, expected_secret, step],
        )? == 0 {
            return Err(Fault::unauthorized_with("invalid_totp"));
        }
        clear_challenges(self, id)?;
        self.audit(id, "admin.totp.disable", id, &json!({}))
    }

    fn list_admins(&self) -> Api<Vec<Value>> {
        rows(
            self,
            "SELECT id,username,role,totp_secret IS NOT NULL,created_at
             FROM ops_admins ORDER BY created_at ASC,id ASC",
            [],
            admin_summary,
        )
    }

    fn create_ops_admin(&self, actor_id: &str, username: &str, password_hash: &str) -> Api<Value> {
        let id = token()?;
        let admin = self
            .query_row(
                "INSERT INTO ops_admins(id,username,role,password_hash,created_at)
             VALUES(?1,?2,'superadmin',?3,unixepoch()) ON CONFLICT(username) DO NOTHING
             RETURNING id,username,role,totp_secret IS NOT NULL,created_at",
                params![id, username, password_hash],
                admin_summary,
            )
            .optional()?
            .ok_or_else(|| Fault::conflict("admin_exists"))?;
        self.audit(
            actor_id,
            "admin.create",
            &id,
            &json!({"username":username,"role":"superadmin"}),
        )?;
        Ok(admin)
    }

    fn reset_admin_password(&self, actor_id: &str, target_id: &str, new_hash: &str) -> Api<()> {
        if actor_id == target_id {
            return Err(Fault::invalid());
        }
        if self.execute(
            "UPDATE ops_admins SET password_hash=?2 WHERE id=?1",
            [target_id, new_hash],
        )? == 0
        {
            return Err(Fault::missing());
        }
        self.execute("DELETE FROM ops_sessions WHERE admin_id=?1", [target_id])?;
        clear_challenges(self, target_id)?;
        self.audit(actor_id, "admin.password.reset", target_id, &json!({}))
    }

    fn reset_admin_totp(&self, actor_id: &str, target_id: &str) -> Api<()> {
        if actor_id == target_id {
            return Err(Fault::invalid());
        }
        if self.execute(
            "UPDATE ops_admins SET totp_secret=NULL,last_totp_step=NULL
            WHERE id=?1 AND totp_secret IS NOT NULL",
            [target_id],
        )? == 0
        {
            admin_name(self, target_id)?;
            return Err(Fault::conflict("totp_not_enabled"));
        }
        clear_challenges(self, target_id)?;
        self.audit(actor_id, "admin.totp.reset", target_id, &json!({}))
    }

    fn delete_admin(&self, actor_id: &str, target_id: &str) -> Api<()> {
        if actor_id == target_id {
            return Err(Fault::conflict("cannot_delete_self"));
        }
        let username = admin_name(self, target_id)?;
        let count: i64 = self.query_row(
            "SELECT count(*) FROM ops_admins WHERE role='superadmin'",
            [],
            |r| r.get(0),
        )?;
        if count <= 1 {
            return Err(Fault::conflict("last_admin"));
        }
        self.execute("DELETE FROM ops_admins WHERE id=?1", [target_id])?;
        self.audit(
            actor_id,
            "admin.delete",
            target_id,
            &json!({"username":username}),
        )
    }

    fn admin_issue(&self, login: &AdminLogin, step: Option<u64>, digest: &str) -> Api<Admin> {
        let verify_step = "UPDATE ops_admins
             SET last_totp_step=?4
             WHERE id=?1 AND password_hash=?2 AND totp_secret IS ?3 AND ((totp_secret IS NULL AND ?4
                 IS NULL) OR (?4 IS NOT NULL AND COALESCE(last_totp_step,-1)<?4))";
        let create_session = "INSERT INTO ops_sessions(token_hash, admin_id, expires_at)
             VALUES(?1,?2, unixepoch()+3600)";
        if self.execute(
            verify_step,
            params![login.id, login.hash, login.secret, step],
        )? == 0
        {
            return Err(Fault::unauthorized());
        }
        self.execute("DELETE FROM ops_sessions WHERE expires_at<=unixepoch()", [])?;
        self.execute(create_session, [digest, &login.id])?;
        self.audit(&login.id, "admin.login", &login.id, &json!({}))?;
        self.admin(digest)
    }

    fn admin(&self, digest: &str) -> Api<Admin> {
        let lookup_admin = "SELECT a.id, a.username, a.role, a.totp_secret IS NOT NULL
             FROM ops_admins a JOIN ops_sessions s ON s.admin_id=a.id
             WHERE token_hash=?1 AND s.expires_at>unixepoch() AND role='superadmin'";
        self.query_row(lookup_admin, [digest], admin_row)
            .optional()?
            .ok_or_else(Fault::unauthorized)
    }

    fn admin_logout(&self, digest: &str) -> Api<()> {
        self.execute("DELETE FROM ops_sessions WHERE token_hash=?1", [digest])?;
        Ok(())
    }

    fn overview(&self) -> Api<Value> {
        let counts =
            "SELECT count(*), coalesce(sum(created_at>=unixepoch('now','start of day')), 0),
                 coalesce(sum(plan_tier<>'free'), 0),(SELECT count(*)
             FROM device)
             FROM users";
        let mut summary = self.query_row(counts, [], |r| {
            Ok(json!({
                "total_users": r.get::<_, i64>(0)?,
                "new_users_today": r.get::<_, i64>(1)?,
                "paid_users": r.get::<_, i64>(2)?,
                "total_devices": r.get::<_, i64>(3)?,
            }))
        })?;
        summary["os_distribution"] = json!(rows(
            self,
            "SELECT os_family,count(*) FROM device GROUP BY os_family ORDER BY count(*) DESC",
            [],
            |r| Ok(json!({"os_family":r.get::<_,String>(0)?,"count":r.get::<_,i64>(1)?}))
        )?);
        summary["recent_audit"] = json!(self.logs(0, 20)?);
        Ok(summary)
    }

    fn list_users(&self, f: Filter) -> Api<(Vec<Value>, i64)> {
        let filtered = "FROM users
             WHERE (?1 IS NULL OR instr(lower(email), lower(?1)) OR instr(lower(display_name),
                 lower(?1)) OR id=?1) AND (?2 IS NULL OR plan_tier=?2) AND (?3 IS NULL OR status=?3)";
        let total = self.query_row(
            &format!("SELECT COUNT(*) {filtered}"),
            params![f.q, f.tier, f.status],
            |r| r.get(0),
        )?;
        let list_users = format!(
            "SELECT id, email, display_name, plan_tier, max_devices, relay_bw_mbps, ai_enabled,
                 status, created_at, last_login_at, (SELECT COUNT(*)
             FROM user_device_bindings
             WHERE user_id=users.id)
             {filtered}
             ORDER BY created_at DESC, id LIMIT ?4 OFFSET ?5"
        );
        let (start, limit) = f.window();
        let users = rows(
            self,
            &list_users,
            params![f.q, f.tier, f.status, limit, start],
            user_summary,
        )?;
        Ok((users, total))
    }

    fn plan(&self, id: &str, plan: Plan) -> Api<()> {
        let update_plan = "UPDATE users
             SET plan_tier=coalesce(?2, plan_tier), max_devices=coalesce(?3, max_devices),
                 relay_bw_mbps=coalesce(?4, relay_bw_mbps), ai_enabled=coalesce(?5, ai_enabled)
             WHERE id=?1";
        let defaults = plan.plan_tier.as_deref().map(quotas).transpose()?;
        if self.execute(
            update_plan,
            params![
                id,
                plan.plan_tier,
                plan.max_devices.or(defaults.map(|v| v.0)),
                plan.relay_bw_mbps.or(defaults.map(|v| v.1)),
                plan.ai_enabled.or(defaults.map(|v| v.2))
            ],
        )? == 0
        {
            return Err(Fault::missing());
        }
        Ok(())
    }

    fn ban_user(&self, id: &str, ban: bool) -> Api<Vec<String>> {
        if self.execute(
            "UPDATE users SET status=?2 WHERE id=?1",
            [id, if ban { "banned" } else { "active" }],
        )? == 0
        {
            return Err(Fault::missing());
        }
        if !ban {
            return Ok(Vec::new());
        }
        invalidate(self, id, None)?;
        Ok(self
            .prepare("SELECT device_id FROM user_device_bindings WHERE user_id=?1")?
            .query_map([id], |r| r.get(0))?
            .collect::<rusqlite::Result<_>>()?)
    }

    fn issue_reset_code(&self, admin: &str, user: &str) -> Api<Value> {
        let code = crate::random::<24>().map_err(|_| Fault::busy())?;
        self.execute(
            "DELETE FROM password_reset_codes
             WHERE user_id=?1 AND (used_at IS NULL OR expires_at<=unixepoch())",
            [user],
        )?;
        let expires = self.query_row(
            "INSERT INTO password_reset_codes(code_hash,user_id,expires_at,created_by,created_at)
             SELECT ?1,id,unixepoch()+86400,?2,unixepoch() FROM users WHERE id=?3
             RETURNING expires_at",
            params![hash(&code), admin, user],
            |r| r.get::<_, i64>(0),
        ).optional()?.ok_or_else(Fault::missing)?;
        self.audit(
            admin,
            "user.reset_code",
            user,
            &json!({"expires_at":expires}),
        )?;
        Ok(json!({"reset_code":code,"expires_at":expires}))
    }

    fn list_devices(&self, f: &Filter) -> Api<Vec<Value>> {
        let list_devices = "SELECT d.id, d.hostname, d.os_family, d.os_version, d.app_version, d.relay_node,
                 d.last_seen_at, d.revoked, u.id, u.email, d.created_at, u.status
             FROM device d
             LEFT JOIN user_device_bindings b ON b.device_id=d.id
             LEFT JOIN users u ON u.id=b.user_id
             WHERE (?1 IS NULL OR instr(d.id,?1) OR instr(lower(d.hostname), lower(?1)) OR
                 instr(lower(u.email), lower(?1))) AND (?2 IS NULL OR d.os_family=?2) AND (?3 IS NULL
                 OR (b.user_id IS NOT NULL)=?3)
             ORDER BY d.last_seen_at DESC, d.id";
        let bound = match f.owner_filter.as_deref().unwrap_or("all") {
            "all" => None,
            "bound" => Some(true),
            "guest" => Some(false),
            _ => return Err(Fault::invalid()),
        };
        rows(self, list_devices, params![f.q, f.os, bound], |r| {
            let hostname = r.get::<_, String>(1)?;
            let owner = r.get::<_, Option<String>>(8)?;
            let email = r
                .get::<_, Option<String>>(9)?
                .and_then(|s| s.split_once('@').map(|(_, domain)| format!("***@{domain}")));
            let owner_summary = owner.map(|id| json!({ "id": id, "email": email }));
            Ok(json!({
                "device_id": r.get::<_, String>(0)?,
                "hostname": hostname.chars().filter(|c| !c.is_control()).collect::<String>(),
                "os_family": r.get::<_, String>(2)?,
                "os_version": r.get::<_, String>(3)?,
                "app_version": r.get::<_, String>(4)?,
                "relay_node": r.get::<_, String>(5)?,
                "last_seen_at": r.get::<_, Option<i64>>(6)?,
                "revoked": r.get::<_, bool>(7)?,
                "owner": owner_summary,
                "created_at": r.get::<_, Option<i64>>(10)?,
                "owner_banned": r.get::<_, Option<String>>(11)?.as_deref() == Some("banned"),
            }))
        })
    }

    fn ban_device(&self, id: &str, ban: bool) -> Api<Option<String>> {
        let update_device = "UPDATE device
             SET revoked=?2, revoked_at=CASE WHEN ?2 THEN coalesce(revoked_at, unixepoch()) ELSE NULL
                 END
             WHERE id=?1";
        if self.execute(update_device, params![id, ban])? == 0 {
            return Err(Fault::missing());
        }
        if ban {
            self.execute("DELETE FROM bind_challenges WHERE device_id=?1", [id])?;
        }
        Ok(self
            .query_row(
                "SELECT user_id FROM user_device_bindings WHERE device_id=?1",
                [id],
                |r| r.get(0),
            )
            .optional()?)
    }

    fn invites(&self) -> Api<Vec<Value>> {
        let list_invites =
            "SELECT code, default_tier, max_uses, used_count, expires_at, created_by, created_at
             FROM invite_codes
             ORDER BY created_at DESC";
        rows(self, list_invites, [], |r| {
            Ok(json!({
                "code": r.get::<_, String>(0)?,
                "default_tier": r.get::<_, String>(1)?,
                "max_uses": r.get::<_, u32>(2)?,
                "used_count": r.get::<_, u32>(3)?,
                "expires_at": r.get::<_, Option<i64>>(4)?,
                "created_by": r.get::<_, String>(5)?,
                "created_at": r.get::<_, i64>(6)?,
            }))
        })
    }

    fn invite(&self, admin: &str, invite: Invite) -> Api<Value> {
        let create_invite =
            "INSERT INTO invite_codes(code, default_tier, max_uses, expires_at, created_by,
                 created_at)
             VALUES(?1,?2,?3, unixepoch()+?4*86400,?5, unixepoch())
             RETURNING expires_at";
        let code = crate::random::<18>().map_err(|_| Fault::busy())?;
        let tier = invite.default_tier.as_deref().unwrap_or("free");
        quotas(tier)?;
        let uses = invite.max_uses.unwrap_or(1);
        if uses == 0 || invite.expires_in_days == Some(0) {
            return Err(Fault::invalid());
        }
        let expires = self.query_row(
            create_invite,
            params![code, tier, uses, invite.expires_in_days, admin],
            |r| r.get::<_, Option<i64>>(0),
        )?;
        self.audit(
            admin,
            "invite.create",
            &hash(&code),
            &json!({"tier":tier,"max_uses":uses,"expires_at":expires}),
        )?;
        Ok(json!({"code":code,"default_tier":tier,"max_uses":uses,"expires_at":expires}))
    }

    fn remove_invite(&self, code: &str) -> Api<()> {
        if self.execute("DELETE FROM invite_codes WHERE code=?1", [code])? == 0 {
            return Err(Fault::missing());
        }
        Ok(())
    }

    fn configure(&self, patch: &Value) -> Api<()> {
        let settings = patch
            .as_object()
            .filter(|m| !m.is_empty())
            .ok_or_else(Fault::invalid)?;
        for (key, value) in settings {
            let value = value.as_str().ok_or_else(Fault::invalid)?;
            text(value, 64)?;
            let valid = match key.as_str() {
                "registration_mode" => matches!(value, "closed" | "open" | "invite"),
                "guest_turn_policy" => matches!(value, "deny" | "limited" | "allow"),
                "latest_client_ver" | "min_client_ver" => value
                    .bytes()
                    .all(|c| c.is_ascii_alphanumeric() || b".+-".contains(&c)),
                _ => false,
            };
            if !valid {
                return Err(Fault::invalid());
            }
            self.execute(
                "UPDATE platform_settings SET value=?2,updated_at=unixepoch() WHERE key=?1",
                [key, value],
            )?;
        }
        Ok(())
    }

    fn audit(&self, admin: &str, action: &str, target: &str, detail: &Value) -> Api<()> {
        let log_action = "INSERT INTO audit_logs(actor_kind, actor_id, action, target_id, detail_json, created_at)
             VALUES('ops',?1,?2,?3,?4, unixepoch())";
        self.execute(
            log_action,
            params![admin, action, target, detail.to_string()],
        )?;
        Ok(())
    }

    fn logs(&self, offset: usize, limit: usize) -> Api<Vec<Value>> {
        let list_logs =
            "SELECT id, actor_kind, actor_id, action, target_id, detail_json, created_at
             FROM audit_logs
             ORDER BY id DESC LIMIT ?1 OFFSET ?2";
        rows(self, list_logs, params![limit, offset], |r| {
            Ok(json!({
                "id": r.get::<_, i64>(0)?,
                "actor_kind": r.get::<_, String>(1)?,
                "actor_id": r.get::<_, String>(2)?,
                "action": r.get::<_, String>(3)?,
                "target_id": r.get::<_, String>(4)?,
                "detail_json": r.get::<_, String>(5)?,
                "created_at": r.get::<_, i64>(6)?,
            }))
        })
    }

    fn log_count(&self) -> Api<i64> {
        Ok(self.query_row("SELECT COUNT(*) FROM audit_logs", [], |r| r.get(0))?)
    }
}
