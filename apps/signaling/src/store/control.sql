CREATE TABLE IF NOT EXISTS users (
    id TEXT PRIMARY KEY,
    email TEXT NOT NULL UNIQUE,
    display_name TEXT NOT NULL,
    password_hash TEXT NOT NULL,
    plan_tier TEXT NOT NULL DEFAULT 'free' CHECK(plan_tier IN ('free','pro','unlimited')),
    max_devices INTEGER NOT NULL DEFAULT 5,
    relay_bw_mbps INTEGER NOT NULL DEFAULT 12,
    ai_enabled INTEGER NOT NULL DEFAULT 0,
    status TEXT NOT NULL DEFAULT 'active' CHECK(status IN ('active','flagged','banned')),
    vault_salt TEXT NOT NULL,
    vault_kdf_ver INTEGER NOT NULL DEFAULT 1,
    wrapped_avk BLOB NOT NULL,
    wrapped_avk_iv BLOB NOT NULL,
    created_at INTEGER NOT NULL,
    last_login_at INTEGER
);
CREATE INDEX IF NOT EXISTS idx_users_created ON users(created_at);
CREATE TABLE IF NOT EXISTS password_reset_codes (
    code_hash TEXT PRIMARY KEY,
    user_id TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    expires_at INTEGER NOT NULL,
    used_at INTEGER,
    created_by TEXT NOT NULL,
    created_at INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_reset_user ON password_reset_codes(user_id);
CREATE TABLE IF NOT EXISTS user_sessions (
    id TEXT PRIMARY KEY,
    user_id TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    refresh_hash TEXT NOT NULL UNIQUE,
    access_hash TEXT NOT NULL UNIQUE,
    access_expires_at INTEGER NOT NULL,
    client_kind TEXT NOT NULL,
    client_label TEXT NOT NULL,
    ip_masked TEXT NOT NULL,
    expires_at INTEGER NOT NULL,
    revoked_at INTEGER,
    created_at INTEGER NOT NULL,
    last_used_at INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_sessions_user ON user_sessions(user_id);
CREATE INDEX IF NOT EXISTS idx_sessions_expiry ON user_sessions(expires_at);
CREATE TABLE IF NOT EXISTS user_device_bindings (
    device_id TEXT PRIMARY KEY REFERENCES device(id) ON DELETE CASCADE,
    user_id TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    alias TEXT NOT NULL DEFAULT '',
    group_name TEXT NOT NULL DEFAULT '默认分组',
    unattended INTEGER NOT NULL DEFAULT 1,
    bound_at INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_bindings_user ON user_device_bindings(user_id);
CREATE TABLE IF NOT EXISTS user_vault_items (
    user_id TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    device_id TEXT NOT NULL,
    fingerprint TEXT NOT NULL,
    ciphertext BLOB NOT NULL,
    nonce BLOB NOT NULL,
    revision INTEGER NOT NULL DEFAULT 1,
    updated_at INTEGER NOT NULL,
    PRIMARY KEY (user_id, device_id)
);
CREATE TRIGGER IF NOT EXISTS clear_binding_vault AFTER DELETE ON user_device_bindings
BEGIN
    DELETE FROM user_vault_items WHERE user_id=OLD.user_id AND device_id=OLD.device_id;
END;
CREATE TABLE IF NOT EXISTS bind_challenges (
    user_id TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    device_id TEXT NOT NULL REFERENCES device(id) ON DELETE CASCADE,
    nonce TEXT NOT NULL, expires_at INTEGER NOT NULL,
    PRIMARY KEY (user_id, device_id)
);
CREATE INDEX IF NOT EXISTS idx_bind_expiry ON bind_challenges(expires_at);
CREATE TABLE IF NOT EXISTS auth_challenges (
    code_id TEXT PRIMARY KEY,
    user_code TEXT NOT NULL UNIQUE,
    kind TEXT NOT NULL CHECK(kind IN ('web_qr','cli_device')),
    client_label TEXT NOT NULL,
    ephemeral_pubkey TEXT,
    sealed_avk BLOB,
    status TEXT NOT NULL DEFAULT 'pending' CHECK(status IN ('pending','approved','consumed','expired')),
    approved_user TEXT REFERENCES users(id),
    expires_at INTEGER NOT NULL,
    created_at INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_challenges_expiry ON auth_challenges(expires_at);
CREATE INDEX IF NOT EXISTS idx_challenges_user ON auth_challenges(approved_user);
CREATE TABLE IF NOT EXISTS invite_codes (
    code TEXT PRIMARY KEY,
    default_tier TEXT NOT NULL DEFAULT 'free' CHECK(default_tier IN ('free','pro','unlimited')),
    max_uses INTEGER NOT NULL DEFAULT 1,
    used_count INTEGER NOT NULL DEFAULT 0,
    expires_at INTEGER,
    created_by TEXT NOT NULL,
    created_at INTEGER NOT NULL
);
CREATE TABLE IF NOT EXISTS platform_settings (
    key TEXT PRIMARY KEY, value TEXT NOT NULL, updated_at INTEGER NOT NULL
);
INSERT OR IGNORE INTO platform_settings(key,value,updated_at) VALUES
    ('registration_mode','invite',unixepoch()),
    ('guest_turn_policy','limited',unixepoch()),
    ('latest_client_ver','1.0.1',unixepoch()),
    ('min_client_ver','1.0.0',unixepoch());
CREATE TABLE IF NOT EXISTS ops_admins (
    id TEXT PRIMARY KEY,
    username TEXT NOT NULL UNIQUE,
    password_hash TEXT NOT NULL,
    totp_secret TEXT,
    last_totp_step INTEGER,
    role TEXT NOT NULL DEFAULT 'superadmin',
    created_at INTEGER NOT NULL
);
CREATE TABLE IF NOT EXISTS ops_sessions (
    token_hash TEXT PRIMARY KEY,
    admin_id TEXT NOT NULL REFERENCES ops_admins(id) ON DELETE CASCADE,
    expires_at INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_ops_expiry ON ops_sessions(expires_at);
CREATE TABLE IF NOT EXISTS audit_logs (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    actor_kind TEXT NOT NULL, actor_id TEXT NOT NULL, action TEXT NOT NULL,
    target_id TEXT NOT NULL, detail_json TEXT NOT NULL, created_at INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_audit_time ON audit_logs(created_at);
CREATE TABLE IF NOT EXISTS ops_login_challenges (
    token_hash TEXT PRIMARY KEY,
    admin_id TEXT NOT NULL REFERENCES ops_admins(id) ON DELETE CASCADE,
    password_hash TEXT NOT NULL,
    attempts INTEGER NOT NULL DEFAULT 0,
    expires_at INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_ops_challenges_expiry ON ops_login_challenges(expires_at);
