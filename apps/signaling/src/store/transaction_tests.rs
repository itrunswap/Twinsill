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

#[test]
fn ops_credentials_challenges_and_admin_lifecycle() {
    use super::ops::Governance;
    let registry = Registry::open(Path::new(":memory:")).unwrap();
    let db = registry.database.lock().unwrap();
    db.create_admin("alice", "hash1", None).unwrap();
    let alice = db.admin_login("alice").unwrap().unwrap();
    assert!(!db.admin_issue(&alice, None, "stay").unwrap().totp_enabled);
    db.admin_issue(&alice, None, "end").unwrap();
    assert!(db.delete_admin(&alice.id, &alice.id).is_err());
    assert!(db.delete_admin("other", &alice.id).is_err());
    let secret = crate::credentials::secret().unwrap();
    assert!(
        db.enable_admin_totp(&alice.id, "hash1", &secret, 41)
            .unwrap()
            .totp_enabled
    );
    assert!(
        db.enable_admin_totp(&alice.id, "hash1", &secret, 42)
            .is_err()
    );
    assert!(db.admin_issue(&alice, None, "stale").is_err());
    let login = db.admin_secret(&alice.id).unwrap();
    assert!(db.admin_issue(&login, Some(41), "replayed").is_err());
    db.admin_challenge_create(&login, "expired").unwrap();
    db.execute("UPDATE ops_login_challenges SET expires_at=unixepoch()", [])
        .unwrap();
    assert!(db.admin_challenge_lookup("expired").unwrap().is_none());
    db.admin_challenge_create(&login, "once").unwrap();
    db.admin_challenge_create(&login, "other").unwrap();
    assert_eq!(
        db.admin_challenge_lookup("once").unwrap().unwrap().attempts,
        0
    );
    db.admin_challenge_consume("once", &login, 42, "third")
        .unwrap();
    assert!(
        db.admin_challenge_consume("once", &login, 43, "twice")
            .is_err()
    );
    assert!(db.admin_issue(&login, Some(42), "repeat").is_err());
    assert!(
        db.disable_admin_totp(&alice.id, "hash1", &secret, 42)
            .is_err()
    );
    assert!(
        db.change_admin_password(&alice.id, "bad", "hash2", "stay")
            .is_err()
    );
    db.change_admin_password(&alice.id, "hash1", "hash2", "stay")
        .unwrap();
    assert!(db.admin("stay").is_ok() && db.admin("end").is_err() && db.admin("third").is_err());
    assert!(db.admin_challenge_lookup("other").unwrap().is_none());
    assert!(db.admin_challenge_create(&login, "stale").is_err());
    db.disable_admin_totp(&alice.id, "hash2", &secret, 43)
        .unwrap();
    assert!(!db.admin("stay").unwrap().totp_enabled);
    assert!(
        db.reset_admin_password(&alice.id, &alice.id, "bad")
            .is_err()
    );
    assert!(db.reset_admin_totp(&alice.id, &alice.id).is_err());

    let bob = db.create_ops_admin(&alice.id, "bob", "hash3").unwrap();
    assert!(db.create_ops_admin(&alice.id, "bob", "hash4").is_err());
    let id = bob["id"].as_str().unwrap();
    assert_eq!(db.list_admins().unwrap().len(), 2);
    assert!(db.reset_admin_totp(&alice.id, id).is_err());
    db.enable_admin_totp(id, "hash3", &secret, 51).unwrap();
    let login = db.admin_secret(id).unwrap();
    db.admin_issue(&login, Some(52), "bob-session").unwrap();
    db.admin_challenge_create(&login, "bob-login").unwrap();
    db.reset_admin_password(&alice.id, id, "hash4").unwrap();
    assert!(db.admin("bob-session").is_err());
    assert!(db.admin_challenge_lookup("bob-login").unwrap().is_none());
    db.admin_challenge_create(&db.admin_secret(id).unwrap(), "pending")
        .unwrap();
    db.reset_admin_totp(&alice.id, id).unwrap();
    db.admin_issue(&db.admin_secret(id).unwrap(), None, "bob-new")
        .unwrap();
    db.enable_admin_totp(id, "hash4", &secret, 53).unwrap();
    assert!(db.admin_challenge_lookup("pending").unwrap().is_none());
    db.admin_challenge_create(&db.admin_secret(id).unwrap(), "cascade")
        .unwrap();
    db.delete_admin(&alice.id, id).unwrap();
    assert!(db.admin("bob-new").is_err());
    assert_eq!(
        db.query_row("SELECT count(*) FROM ops_login_challenges", [], |r| r
            .get::<_, i64>(0))
            .unwrap(),
        0
    );
    assert_eq!(db.list_admins().unwrap().len(), 1);
    for view in [db.list_admins().unwrap(), db.logs(0, 100).unwrap()] {
        let text = json!(view).to_string();
        assert!(!text.contains(&secret) && !text.contains("hash1") && !text.contains("hash3"));
    }
}

#[tokio::test]
async fn challenge_and_session_commit_together_and_only_one_login_wins() {
    use super::ops::Governance;
    let registry = Arc::new(Registry::open(Path::new(":memory:")).unwrap());
    {
        let db = registry.database.lock().unwrap();
        db.create_admin("alice", "hash", Some("seed")).unwrap();
        let a = db.admin_login("alice").unwrap().unwrap();
        db.admin_issue(&a, Some(1), "existing").unwrap();
        db.admin_challenge_create(&a, "single").unwrap();
    }
    let consume = |session: &'static str| {
        registry.run(Operation::Write, move |db| {
            let a = db.admin_login("alice")?.unwrap();
            db.admin_challenge_consume("single", &a, 2, session)
        })
    };
    // Force a session insert failure after DELETE and the step update.
    assert!(consume("existing").await.is_err());
    let (first, second) = tokio::join!(consume("left"), consume("right"));
    assert_ne!(first.is_ok(), second.is_ok());
    let db = registry.database.lock().unwrap();
    assert!(db.admin_challenge_lookup("single").unwrap().is_none());
    assert_eq!(
        db.logs(0, 100)
            .unwrap()
            .iter()
            .filter(|l| l["action"] == "admin.login")
            .count(),
        2
    );
}
