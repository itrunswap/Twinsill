//! The host uses its production WebSocket handshake against a separate
//! signaling process. The profile and keys never touch a real user keychain.
use std::{
    io::{BufRead, BufReader},
    process::{Child, Command, Stdio},
    sync::Arc,
    time::Duration,
};

use nexdesk_directory::{
    AccountClient,
    account::{AccountEvent, Binding, FlowPoll, Login, Lookup},
    vault_crypto::{
        create_ephemeral_key, create_vault, decrypt_device_password, seal_avk, unseal_avk,
        unwrap_avk, wrap_avk,
    },
};
use nexdesk_session::pairing::{ConnectionSecret, CredentialKind};
use nexdesk_store::{PasswordMode, Store};
use reqwest::Client;
use serde_json::{Value, json};
use tokio::time::{sleep, timeout};

struct Server(Child);
impl Drop for Server {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

#[tokio::test]
async fn live_host_account_bind_vault_flow_and_ban() -> Result<(), Box<dyn std::error::Error>> {
    let root = std::env::current_exe()?;
    let server = root.parent().unwrap().parent().unwrap().join(format!(
        "twinsill-signaling{}",
        std::env::consts::EXE_SUFFIX
    ));
    if !server.exists() {
        // A focused agent-only test may not have built the workspace integration binaries.
        assert!(
            Command::new(env!("CARGO"))
                .args(["build", "--locked", "-p", "nexdesk-signaling"])
                .args(if cfg!(debug_assertions) {
                    vec![]
                } else {
                    vec!["--release"]
                })
                .status()?
                .success()
        );
    }
    let dir = tempfile::tempdir()?;
    let db = dir.path().join("test.db");
    let admin_password = "test-ops-local-password";
    assert!(
        Command::new(&server)
            .arg("init-ops-admin")
            .arg(&db)
            .arg("root")
            .env("NEXDESK_OPS_ADMIN_PASSWORD", admin_password)
            .env("NEXDESK_OPS_ADMIN_TOTP", "0")
            .output()?
            .status
            .success()
    );
    let mut cmd = Command::new(server);
    for (key, _) in std::env::vars_os() {
        if key.to_string_lossy().starts_with("NEXDESK_") {
            cmd.env_remove(key);
        }
    }
    let mut server = Server(
        cmd.env("NEXDESK_SIGNAL_DB", db)
            .env("NEXDESK_SIGNAL_LISTEN", "127.0.0.1:0")
            .env("NEXDESK_OPS_LISTEN", "127.0.0.1:0")
            .env(
                "NEXDESK_OPS_TOKEN_SECRET",
                "local-test-only-for-the-admin-api-123456",
            )
            .env("NEXDESK_AUTH_MODE", "saas")
            .stdout(Stdio::piped())
            .spawn()?,
    );
    let mut lines = BufReader::new(server.0.stdout.take().unwrap()).lines();
    let mut read = || {
        let line: Value = serde_json::from_str(&lines.next().unwrap().unwrap()).unwrap();
        format!("http://{}", line["listen"].as_str().unwrap())
    };
    let origin = read().parse()?;
    let ops = read();
    let base = format!("{ops}/ops/api/v1");
    let http = Client::builder()
        .no_proxy()
        .timeout(Duration::from_secs(15))
        .build()?;
    let admin: Value = http
        .post(format!("{base}/auth/login"))
        .header("Origin", &ops)
        .json(&json!({"username":"root","password":admin_password}))
        .send()
        .await?
        .error_for_status()?
        .json()
        .await?;
    let token = admin["access_token"].as_str().unwrap();
    http.patch(format!("{base}/settings"))
        .header("Origin", &ops)
        .bearer_auth(token)
        .json(&json!({"registration_mode":"open"}))
        .send()
        .await?
        .error_for_status()?;
    let store = Store::open_in_memory()?;
    let (_, pairing) = store.directory_host()?;
    let fingerprint = pairing.identity().to_string();
    let password = ConnectionSecret::parse(b"account-test-pw", CredentialKind::Security)?;
    store.save_host_authentication(true, &pairing, PasswordMode::SecurityOnly, Some(&password))?;
    let host = Arc::new(super::pairing_host(Arc::new(pairing))?);
    let client = AccountClient::new(origin)?;
    let receiver = tokio::spawn(crate::directory_host::test_receiver(
        host,
        client.origin().clone(),
    ));
    let id = timeout(Duration::from_secs(10), async {
        loop {
            let result: Value = http
                .get(format!("{base}/devices?status=online"))
                .bearer_auth(token)
                .send()
                .await
                .unwrap()
                .error_for_status()
                .unwrap()
                .json()
                .await
                .unwrap();
            if let Some(id) = result["devices"][0]["device_id"].as_str() {
                break id.to_owned();
            }
            assert!(
                !receiver.is_finished(),
                "host disconnected before registration"
            );
            sleep(Duration::from_millis(100)).await;
        }
    })
    .await?;
    let device = id.parse()?;
    let config = client.auth_config().await?;
    assert_eq!(config.auth_mode, "saas");
    let login = |password| Login {
        email: "account@example.test",
        password,
        client_kind: "desktop",
        client_label: "integration",
    };
    let (key, wrapped) = create_vault("account-password")?;
    let registered = client
        .register(login("account-password"), "Desk", None, &wrapped)
        .await?;
    let uid = registered.user.id;
    let access = &registered.access_token;
    let nonce = client.bind_challenge(access, &device).await?;
    let proof = store.sign_device_bind_proof(client.origin(), &uid, &device, &nonce)?;
    client
        .bind(
            access,
            &device,
            &nonce,
            &proof,
            Binding {
                alias: Some("Test"),
                ..Binding::default()
            },
            false,
        )
        .await?;
    let (pin, encrypted) = store.encrypt_current_host_password(&device, &key)?.unwrap();
    assert_eq!(pin, fingerprint);
    assert_eq!(
        client
            .put_vault(access, &device, &pin, &encrypted, 0)
            .await?,
        1
    );
    let new = wrap_avk(&key, "changed-password")?;
    client
        .change_password(access, "account-password", "changed-password", false, &new)
        .await?;
    let other = AccountClient::new(client.origin().clone())?;
    let session = other.login(login("changed-password")).await?;
    let avk = unwrap_avk(session.vault.as_ref().unwrap(), "changed-password")?;
    let rotated = other.refresh(&session.refresh_token).await?;
    let access = &rotated.access_token;
    let devices = other.devices(access).await?;
    let host = &devices[0];
    assert!(host.has_vault && host.online);
    assert_eq!(host.device_id, id);
    assert_eq!(host.fingerprint, pin);
    assert_eq!(host.os_family, nexdesk_platform::system_name());
    assert_eq!(host.app_version, env!("CARGO_PKG_VERSION"));
    assert!(!host.os_version.is_empty());
    assert_eq!(
        host.hostname,
        nexdesk_platform::host_name().unwrap_or_default()
    );
    let item = other.get_vault(access, &device).await?;
    assert_eq!(item.fingerprint, pin);
    assert_eq!(
        &*decrypt_device_password(&avk, &id, &item.item)?,
        "account-test-pw"
    );
    let pair = create_ephemeral_key()?;
    let start = client
        .device_flow_start("cli_device", "CLI", &pair.ephemeral_pubkey)
        .await?;
    let challenge = other
        .device_flow_lookup(access, Lookup::UserCode(&start.user_code))
        .await?;
    let sealed = seal_avk(&avk, challenge.ephemeral_pubkey.as_ref().unwrap())?;
    other
        .device_flow_approve(access, &challenge.code_id, &challenge.user_code, &sealed)
        .await?;
    let FlowPoll::Approved {
        session,
        sealed_avk,
    } = client.device_flow_poll(&start.code_id).await?
    else {
        panic!("not approved")
    };
    assert_eq!(unseal_avk(pair, &sealed_avk.unwrap())?, key);
    client.logout(&session.access_token).await?;
    let mut events = other.subscribe(access);
    assert!(matches!(
        events.next_event().await?,
        AccountEvent::Connected
    ));
    http.post(format!("{base}/users/{uid}/ban"))
        .header("Origin", &ops)
        .bearer_auth(token)
        .json(&json!({}))
        .send()
        .await?
        .error_for_status()?;
    assert!(
        matches!(timeout(Duration::from_secs(5),events.next_event()).await??,AccountEvent::AccountUpdated{status,..} if status=="banned")
    );
    receiver.abort();
    Ok(())
}
