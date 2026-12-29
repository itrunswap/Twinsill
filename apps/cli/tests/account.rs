#![forbid(unsafe_code)]
//! The shipped signaling server, CLI command dispatcher and isolated Store.
//! No host keychain or logged-in user's desktop profile is needed on CI.
use std::{
    io::{self, BufRead, BufReader, Write},
    process::{Child, Command, Stdio},
    time::Duration,
};

use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD as B64};
use futures_util::{SinkExt, StreamExt};
use nexdesk_cli::run;
use nexdesk_core::{PAIRING_HEADER, SCOPED_PAIRING_VERSION};
use nexdesk_directory::{
    AccountClient, FromHost, PROTOCOL_VERSION, Registration, ToHost,
    account::{AuthReply, Binding, Login, Lookup},
    registration_message,
    vault_crypto::{create_vault, encrypt_device_password, seal_avk},
};
use nexdesk_store::{AccountSession, Store, directory_key};
use reqwest::Client;
use ring::signature::KeyPair;
use serde_json::{Value, json};
use tokio::{net::TcpStream, sync::oneshot, time::timeout};
use tokio_tungstenite::{
    MaybeTlsStream, WebSocketStream, connect_async,
    tungstenite::{Message, client::IntoClientRequest},
};

type Result<T> = std::result::Result<T, Box<dyn std::error::Error>>;
type Socket = WebSocketStream<MaybeTlsStream<TcpStream>>;

struct Server(Child);

impl Drop for Server {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

fn launch(db: &std::path::Path, password: &str) -> Result<(Server, AccountClient, String)> {
    let path = std::env::current_exe()?;
    let exe = path.parent().unwrap().parent().unwrap().join(format!(
        "twinsill-signaling{}",
        std::env::consts::EXE_SUFFIX
    ));
    if !exe.exists() {
        let mut build = Command::new(env!("CARGO"));
        build.args(["build", "--locked", "-p", "nexdesk-signaling"]);
        if !cfg!(debug_assertions) {
            build.arg("--release");
        }
        assert!(build.status()?.success());
    }
    assert!(
        Command::new(&exe)
            .arg("init-ops-admin")
            .arg(db)
            .arg("root")
            .env("NEXDESK_OPS_ADMIN_TOTP", "0")
            .env("NEXDESK_OPS_ADMIN_PASSWORD", password)
            .output()?
            .status
            .success()
    );
    let mut cmd = Command::new(exe);
    for (key, _) in std::env::vars_os() {
        if key.to_string_lossy().starts_with("NEXDESK_") {
            cmd.env_remove(key);
        }
    }
    let mut server = Server(
        cmd.env("NEXDESK_SIGNAL_DB", db)
            .env("NEXDESK_SIGNAL_LISTEN", "127.0.0.1:0")
            .env("NEXDESK_OPS_LISTEN", "127.0.0.1:0")
            .env("NEXDESK_AUTH_MODE", "saas")
            .env(
                "NEXDESK_OPS_TOKEN_SECRET",
                "isolated-cli-integration-only-secret-123456",
            )
            .stdout(Stdio::piped())
            .spawn()?,
    );
    let mut lines = BufReader::new(server.0.stdout.take().unwrap()).lines();
    let mut read = || -> Result<String> {
        let info: Value = serde_json::from_str(&lines.next().ok_or("service stopped")??)?;
        Ok(format!("http://{}", info["listen"].as_str().unwrap()))
    };
    Ok((server, AccountClient::new(read()?.parse()?)?, read()?))
}

async fn bind(
    client: &AccountClient,
    owner: &AuthReply,
    alias: &str,
    hostname: &str,
) -> Result<(Socket, String, String)> {
    let profile = Store::open_in_memory()?;
    let (_, host) = profile.directory_host()?;
    let pair = directory_key(&host, client.origin())?;
    let mut req = client.origin().websocket().into_client_request()?;
    req.headers_mut()
        .insert(PAIRING_HEADER, SCOPED_PAIRING_VERSION.to_string().parse()?);
    req.headers_mut().insert("x-nexdesk-host-meta",B64.encode(json!({"hostname":hostname,"os_family":"Linux","os_version":"test","app_version":"1.0.0"}).to_string()).parse()?);
    let (mut ws, _) = connect_async(req).await?;
    let ToHost::Challenge { nonce } =
        serde_json::from_slice(&ws.next().await.unwrap()?.into_data())?
    else {
        panic!("challenge")
    };
    let key = B64.encode(pair.public_key().as_ref());
    let identity = host.identity().to_string();
    let msg = registration_message(client.origin(), &nonce, &key, &identity);
    ws.send(Message::Text(
        serde_json::to_string(&FromHost::Register(Registration {
            version: PROTOCOL_VERSION,
            key,
            identity: identity.clone(),
            signature: B64.encode(pair.sign(&msg).as_ref()),
            enrollment: None,
        }))?
        .into(),
    ))
    .await?;
    let ToHost::Registered { device } =
        serde_json::from_slice(&ws.next().await.unwrap()?.into_data())?
    else {
        panic!("registration")
    };
    let id = device.parse()?;
    let nonce = client.bind_challenge(&owner.access_token, &id).await?;
    let proof = profile.sign_device_bind_proof(client.origin(), &owner.user.id, &id, &nonce)?;
    client
        .bind(
            &owner.access_token,
            &id,
            &nonce,
            &proof,
            Binding {
                alias: Some(alias),
                group_name: Some("Lab"),
                ..Binding::default()
            },
            false,
        )
        .await?;
    Ok((ws, device, identity))
}

// Capture the actual approval URL on flush while login polls asynchronously.
struct Terminal(Vec<u8>, Option<oneshot::Sender<String>>);
impl Write for Terminal {
    fn write(&mut self, data: &[u8]) -> io::Result<usize> {
        self.0.write(data)
    }
    fn flush(&mut self) -> io::Result<()> {
        if let Some(tx) = self.1.take() {
            tx.send(String::from_utf8(self.0.clone()).unwrap()).unwrap();
        }
        Ok(())
    }
}

fn argv(args: &[&str]) -> Vec<String> {
    args.iter().map(|s| s.to_string()).collect()
}

async fn command(store: &Store, cmd: &str, args: &[&str], ok: bool) -> Result<Value> {
    let mut out = Vec::new();
    let result = run(store, cmd, &argv(args), io::empty(), &mut out).await;
    if ok {
        result?;
    } else {
        assert!(result.is_err());
    }
    let text = std::str::from_utf8(&out)?;
    assert!(!text.contains("token") && !text.contains("avk") && !text.contains("vault-password"));
    Ok(serde_json::from_slice(&out)?)
}

#[tokio::test]
async fn device_flow_account_vault_alias_live_entitlements_and_logout() -> Result<()> {
    let dir = tempfile::tempdir()?;
    let password = "isolated-cli-ops-password";
    let (_server, client, ops) = launch(&dir.path().join("test.db"), password)?;
    let http = Client::builder()
        .no_proxy()
        .timeout(Duration::from_secs(15))
        .build()?;
    let base = format!("{ops}/ops/api/v1");
    let admin: Value = http
        .post(format!("{base}/auth/login"))
        .header("Origin", &ops)
        .json(&json!({"username":"root","password":password}))
        .send()
        .await?
        .error_for_status()?
        .json()
        .await?;
    let patch = |path: &str, body: Value| {
        http.patch(format!("{base}/{path}"))
            .header("Origin", &ops)
            .bearer_auth(admin["access_token"].as_str().unwrap())
            .json(&body)
            .send()
    };
    patch("settings", json!({"registration_mode":"open"}))
        .await?
        .error_for_status()?;
    let (avk, wrapped) = create_vault("local-account-password")?;
    let owner = client
        .register(
            Login {
                email: "cli@example.test",
                password: "local-account-password",
                client_kind: "web",
                client_label: "approver",
            },
            "Test operator",
            None,
            &wrapped,
        )
        .await?;
    let plan = format!("users/{}", owner.user.id);
    patch(&plan, json!({"max_devices":3,"ai_enabled":true}))
        .await?
        .error_for_status()?;
    let (_host, id, identity) = bind(&client, &owner, "Office", "Alpha").await?;
    let item = encrypt_device_password(&avk, &id, "vault-password")?;
    client
        .put_vault(&owner.access_token, &id.parse()?, &identity, &item, 0)
        .await?;

    let store = Store::open_in_memory()?;
    let origin = client.origin();
    let (tx, rx) = oneshot::channel();
    let mut terminal = Terminal(Vec::new(), Some(tx));
    let args = argv(&[origin.as_str()]);
    let approve = async {
        let text = rx.await?;
        let link = text
            .lines()
            .find(|s| s.starts_with(origin.as_str()))
            .unwrap();
        let code = link
            .strip_prefix(&format!("{origin}/approve?user_code="))
            .unwrap();
        assert_eq!(code.len(), 9);
        assert_eq!(code.as_bytes()[4], b'-');
        let challenge = client
            .device_flow_lookup(&owner.access_token, Lookup::UserCode(code))
            .await?;
        assert_eq!(challenge.kind, "cli_device");
        assert!(challenge.client_label.starts_with("Twinsill CLI ("));
        let sealed = seal_avk(&avk, challenge.ephemeral_pubkey.as_ref().unwrap())?;
        client
            .device_flow_approve(&owner.access_token, &challenge.code_id, code, &sealed)
            .await?;
        Ok::<_, Box<dyn std::error::Error>>(())
    };
    timeout(Duration::from_secs(30), async {
        tokio::try_join!(
            run(&store, "login", &args, io::empty(), &mut terminal),
            approve
        )
    })
    .await??;
    assert_eq!(store.cli_directory()?.as_ref(), Some(origin));
    let mut saved = store.read_account_session(origin)?.unwrap();
    assert!(saved.avk == avk);
    // Force a real 401. Only the access token is stale.
    *saved.access_token = "A".repeat(43);
    store.write_account_session(origin, &saved)?;
    let me = command(&store, "whoami", &["--json"], true).await?;
    assert_eq!(me["email"], "cli@example.test");
    assert_eq!(me["bound_devices"], 1);
    assert_eq!(me["ai_enabled"], true);
    let rotated = store.read_account_session(origin)?.unwrap();
    assert!(
        rotated.refresh_token != saved.refresh_token && rotated.access_token != saved.access_token
    );
    let devices = command(
        &store,
        "devices",
        &["--server", origin.as_str(), "--json"],
        true,
    )
    .await?;
    assert_eq!(devices["devices"][0]["device_id"], id);
    assert_eq!(devices["devices"][0]["has_vault"], true);
    assert_eq!(devices["devices"][0]["group_name"], "Lab");
    let bridge = ["oFFiCe", "--account", "--require-ai"];
    patch(&plan, json!({"ai_enabled":false}))
        .await?
        .error_for_status()?;
    let denied = command(&store, "bridge", &bridge, false).await?;
    assert_eq!(denied["event"], "error");
    assert_eq!(denied["code"], "ai_entitlement_required");
    patch(&plan, json!({"ai_enabled":true}))
        .await?
        .error_for_status()?;
    assert_eq!(
        command(&store, "bridge", &bridge, true).await?["event"],
        "ready"
    );
    assert_eq!(
        command(&store, "bridge", &["ALPHA", "--account"], true).await?["event"],
        "ready"
    );
    let start = b"{\"kind\":\"start\",\"version\":1,\"use_vault\":true,\"cols\":80,\"rows\":24}\n";
    let mut output = Vec::new();
    // EOF cancels before dialing. The Rust side has already opened the vault.
    run(&store, "bridge", &argv(&bridge), &start[..], &mut output).await?;
    assert_eq!(serde_json::from_slice::<Value>(&output)?["event"], "ready");
    assert!(store.directory_pin(origin, &id.parse()?)?.is_none());
    store.directory_connected(
        origin,
        &id.parse()?,
        "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA".parse()?,
        None,
    )?;
    let error = run(
        &store,
        "bridge",
        &argv(&bridge),
        &start[..],
        &mut Vec::new(),
    )
    .await
    .unwrap_err();
    assert!(error.to_string().contains("local pin"));
    let (_other, _, _) = bind(&client, &owner, "Office", "Beta").await?;
    let error = run(
        &store,
        "bridge",
        &argv(&bridge),
        io::empty(),
        &mut Vec::new(),
    )
    .await
    .unwrap_err();
    assert!(error.to_string().contains("9-digit"));
    assert_eq!(
        command(&store, "bridge", &[&id, "--require-ai"], true).await?["event"],
        "ready"
    );

    run(&store, "logout", &[], io::empty(), &mut Vec::new()).await?;
    assert!(store.read_account_session(origin)?.is_none());
    assert!(client.me(&rotated.access_token).await.is_err());
    assert_eq!(
        command(&store, "whoami", &["--json"], false).await?["error"],
        "not_logged_in"
    );
    store.write_account_session(origin, &rotated)?;
    assert_eq!(
        command(&store, "whoami", &["--json"], false).await?["error"],
        "unauthorized"
    );
    assert!(store.read_account_session(origin)?.is_none());
    store.write_account_session(
        origin,
        &AccountSession {
            user_id: owner.user.id,
            email: owner.user.email,
            access_token: owner.access_token,
            refresh_token: owner.refresh_token,
            avk,
        },
    )?;
    http.post(format!("{base}/{plan}/ban"))
        .header("Origin", &ops)
        .bearer_auth(admin["access_token"].as_str().unwrap())
        .json(&json!({}))
        .send()
        .await?
        .error_for_status()?;
    assert_eq!(
        command(&store, "bridge", &[&id, "--require-ai"], false).await?["code"],
        "ai_entitlement_required"
    );
    assert!(store.read_account_session(origin)?.is_none());
    Ok(())
}
