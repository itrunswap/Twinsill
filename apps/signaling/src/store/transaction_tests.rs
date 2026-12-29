use super::{Operation, Registry, accounts::Accounts};
use crate::api::Fault;
use serde_json::json;
use std::{
    path::Path,
    sync::{Arc, mpsc},
    time::Duration,
};
use tokio::sync::oneshot;

#[test]
fn device_flow_retries_a_user_code_collision() {
    let registry = Registry::open(Path::new(":memory:")).unwrap();
    let db = registry.database.lock().unwrap();
    // Reserve the first generated code before SQLite checks the unique constraint.
    db.execute_batch(
        "CREATE TEMP TRIGGER reserve_first_code BEFORE INSERT ON auth_challenges
         WHEN NEW.code_id <> 'reserved' AND NOT EXISTS (SELECT 1 FROM auth_challenges)
         BEGIN
             INSERT INTO auth_challenges(code_id, user_code, kind, client_label, expires_at, created_at)
             VALUES('reserved', NEW.user_code, NEW.kind, 'original', NEW.expires_at, NEW.created_at);
         END;",
    )
    .unwrap();
    let started = db.start_flow("cli_device", "new", None).unwrap();
    let original = db.lookup_flow(Some("reserved"), None).unwrap();
    assert_ne!(original["user_code"], started["user_code"]);
    let retried = db.lookup_flow(None, started["user_code"].as_str()).unwrap();
    assert_eq!(retried["code_id"], started["code_id"]);
}

#[tokio::test]
async fn cancelled_waiter_cannot_skip_publication_and_rollback_does_not_publish() {
    let registry = Arc::new(Registry::open(Path::new(":memory:")).unwrap());
    let (started, waiting) = oneshot::channel();
    let (resume, paused) = mpsc::channel();
    let (published, event) = oneshot::channel();
    let request = tokio::spawn({
        let db = registry.clone();
        async move {
            db.run_then(
                Operation::Write,
                move |store| {
                    store.configure(&json!({"registration_mode":"closed"}))?;
                    started.send(()).unwrap();
                    paused.recv_timeout(Duration::from_secs(5)).unwrap();
                    Ok(())
                },
                move |()| published.send(()).unwrap(),
            )
            .await
        }
    });
    waiting.await.unwrap();
    request.abort();
    assert!(request.await.unwrap_err().is_cancelled());
    resume.send(()).unwrap();
    tokio::time::timeout(Duration::from_secs(5), event)
        .await
        .unwrap()
        .unwrap();
    let result = registry
        .run_then(
            Operation::Write,
            |db| {
                db.configure(&json!({"registration_mode":"open"}))?;
                Err::<(), _>(Fault::invalid())
            },
            |_| panic!("rollback must not publish"),
        )
        .await;
    assert!(result.is_err());
    let config = registry
        .run(Operation::Read, |db| db.settings())
        .await
        .unwrap();
    assert_eq!(config["registration_mode"], "closed");
}

#[test]
fn old_registry_upgrades_twice_without_overwriting_settings_or_revocations() {
    let tmp = tempfile::tempdir().unwrap();
    let path = tmp.path().join("legacy.sqlite");
    let db = rusqlite::Connection::open(&path).unwrap();
    db.execute_batch("CREATE TABLE device(id TEXT PRIMARY KEY, registration_key TEXT NOT NULL UNIQUE, fingerprint TEXT NOT NULL, revoked INTEGER NOT NULL DEFAULT 0);
        INSERT INTO device VALUES('123456789','key','fp',1);
        CREATE TABLE enrollment_log(source TEXT NOT NULL,created_at INTEGER NOT NULL);
        INSERT INTO enrollment_log VALUES('127.0.0.1',unixepoch());").unwrap();
    drop(Registry::open(&path).unwrap());
    db.execute(
        "UPDATE platform_settings SET value='closed' WHERE key='registration_mode'",
        [],
    )
    .unwrap();
    let registry = Registry::open(&path).unwrap();
    assert!(!registry.allowed(&"123456789".parse().unwrap()).unwrap());
    let conn = registry.database.lock().unwrap();
    assert!(
        conn.query_row("PRAGMA foreign_keys", [], |r| r.get::<_, bool>(0))
            .unwrap()
    );
    assert!(
        conn.query_row(
            "SELECT (SELECT count(*) FROM schema_migrations)=1
        AND (SELECT count(*) FROM enrollment_log)=1
        AND (SELECT value FROM platform_settings WHERE key='registration_mode')='closed'
        AND EXISTS(SELECT 1 FROM device WHERE id='123456789' AND revoked_at IS NOT NULL
         AND registration_key='key' AND hostname='' AND relay_node='default')",
            [],
            |r| r.get::<_, bool>(0)
        )
        .unwrap()
    );
}
