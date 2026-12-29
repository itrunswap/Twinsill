use rusqlite::{Connection, TransactionBehavior};

pub(super) fn apply(database: &mut Connection) -> rusqlite::Result<()> {
    database.execute_batch("PRAGMA journal_mode=WAL; PRAGMA foreign_keys=ON;")?;
    let tx = database.transaction_with_behavior(TransactionBehavior::Immediate)?;
    tx.execute_batch(
        "CREATE TABLE IF NOT EXISTS schema_migrations(
            version INTEGER PRIMARY KEY, applied_at INTEGER NOT NULL
         );
         CREATE TABLE IF NOT EXISTS device(
            id TEXT PRIMARY KEY, registration_key TEXT NOT NULL UNIQUE,
            fingerprint TEXT NOT NULL, revoked INTEGER NOT NULL DEFAULT 0
         );
         CREATE TABLE IF NOT EXISTS enrollment_log(source TEXT NOT NULL, created_at INTEGER NOT NULL);
         CREATE INDEX IF NOT EXISTS enrollment_source ON enrollment_log(source, created_at);
         CREATE INDEX IF NOT EXISTS enrollment_time ON enrollment_log(created_at);"
    )?;
    for (name, definition) in [
        ("revoked_at", "INTEGER"),
        ("hostname", "TEXT NOT NULL DEFAULT ''"),
        ("os_family", "TEXT NOT NULL DEFAULT ''"),
        ("os_version", "TEXT NOT NULL DEFAULT ''"),
        ("app_version", "TEXT NOT NULL DEFAULT ''"),
        ("relay_node", "TEXT NOT NULL DEFAULT 'default'"),
        ("last_seen_at", "INTEGER"),
        ("created_at", "INTEGER"),
    ] {
        if !tx.column_exists(None, "device", name)? {
            tx.execute_batch(&format!(
                "ALTER TABLE device ADD COLUMN {name} {definition}"
            ))?;
            if name == "revoked_at" {
                // Legacy revocations have no reliable date. Start retention now.
                tx.execute_batch("UPDATE device SET revoked_at=unixepoch() WHERE revoked<>0")?;
            }
        }
    }
    tx.execute_batch(include_str!("control.sql"))?;
    tx.execute(
        "INSERT OR IGNORE INTO schema_migrations VALUES(1,unixepoch())",
        [],
    )?;
    tx.commit()
}
