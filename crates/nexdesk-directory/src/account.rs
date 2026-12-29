//! Bearer-only control plane client. No cookies, implicit proxies or redirects.
use std::{sync::Arc, time::Duration};

use futures_util::{SinkExt, StreamExt};
use nexdesk_core::DeviceId;
use reqwest::{Client, Method, RequestBuilder};
use serde::{Deserialize, Deserializer, Serialize, de::DeserializeOwned};
use serde_json::json;
use tokio::{
    net::TcpStream,
    time::{sleep, timeout},
};
use tokio_tungstenite::{
    MaybeTlsStream, WebSocketStream, client_async_tls_with_config, connect_async_with_config,
    tungstenite::{
        Error as WsError, Message, client::IntoClientRequest, protocol::WebSocketConfig,
    },
};
use zeroize::Zeroizing;

use crate::{
    DirectoryClient, DirectoryProxy, ServerOrigin,
    vault_crypto::{EncryptedPassword, WrappedVault},
};

#[derive(Debug, thiserror::Error)]
#[error("{0}")]
pub struct AccountError(pub &'static str);
type Result<T> = std::result::Result<T, AccountError>;
const INVALID: AccountError = AccountError("invalid_response");
const NETWORK: AccountError = AccountError("network");
const UNAUTHORIZED: AccountError = AccountError("unauthorized");

#[derive(Deserialize, Serialize)]
pub struct AuthConfig {
    pub auth_mode: String,
    pub registration_mode: String,
}

#[derive(Deserialize, Serialize)]
pub struct User {
    pub id: String,
    pub email: String,
    pub display_name: String,
    pub plan_tier: String,
    pub max_devices: u32,
    pub bound_devices: u32,
    pub relay_bw_mbps: u32,
    pub ai_enabled: bool,
    pub status: String,
}

fn secret<'de, D: Deserializer<'de>>(input: D) -> std::result::Result<Zeroizing<String>, D::Error> {
    String::deserialize(input).map(Zeroizing::new)
}

#[derive(Deserialize)]
pub struct AuthReply {
    pub user: User,
    #[serde(deserialize_with = "secret")]
    pub access_token: Zeroizing<String>,
    #[serde(deserialize_with = "secret")]
    pub refresh_token: Zeroizing<String>,
    pub expires_in: u64,
    pub vault: Option<WrappedVault>,
}

#[derive(Deserialize, Serialize)]
pub struct Device {
    pub device_id: String,
    pub alias: String,
    pub group_name: String,
    pub hostname: String,
    pub os_family: String,
    pub os_version: String,
    pub app_version: String,
    pub relay_node: String,
    pub fingerprint: String,
    pub online: bool,
    pub unattended: bool,
    pub revoked: bool,
    pub has_vault: bool,
    pub revision: Option<u64>,
    pub bound_at: i64,
    pub last_seen_at: Option<i64>,
}

#[derive(Serialize, Default)]
pub struct Binding<'a> {
    pub alias: Option<&'a str>,
    pub group_name: Option<&'a str>,
    pub unattended: Option<bool>,
}

#[derive(Deserialize)]
pub struct VaultItem {
    pub device_id: String,
    pub fingerprint: String,
    pub revision: u64,
    #[serde(flatten)]
    pub item: EncryptedPassword,
}

#[derive(Deserialize, Serialize)]
pub struct FlowStart {
    pub code_id: String,
    pub user_code: String,
    pub expires_in: u64,
}

#[derive(Deserialize, Serialize)]
pub struct Challenge {
    pub code_id: String,
    pub user_code: String,
    pub kind: String,
    pub client_label: String,
    pub ephemeral_pubkey: Option<String>,
    pub expires_at: i64,
}

pub enum Lookup<'a> {
    CodeId(&'a str),
    UserCode(&'a str),
}

#[derive(Deserialize)]
#[serde(tag = "status", rename_all = "snake_case")]
pub enum FlowPoll {
    Pending,
    Expired,
    Approved {
        sealed_avk: Option<String>,
        #[serde(flatten)]
        session: Box<AuthReply>,
    },
}

#[derive(Serialize)]
pub struct Login<'a> {
    pub email: &'a str,
    pub password: &'a str,
    pub client_kind: &'a str,
    pub client_label: &'a str,
}

#[derive(Clone)]
pub struct AccountClient {
    origin: ServerOrigin,
    http: Client,
    proxy: Option<Arc<DirectoryProxy>>,
}

fn flow_path(id: &str, action: &str) -> Result<String> {
    if id.is_empty()
        || id.len() > 128
        || !id
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
    {
        return Err(AccountError("invalid_request"));
    }
    Ok(format!("auth/device/{id}/{action}"))
}

async fn send<T: DeserializeOwned>(request: RequestBuilder) -> Result<T> {
    let mut response = request
        .timeout(Duration::from_secs(20))
        .send()
        .await
        .map_err(|_| NETWORK)?;
    let status = response.status();
    let mut data = Zeroizing::new(Vec::new());
    while let Some(chunk) = response.chunk().await.map_err(|_| NETWORK)? {
        if data.len() + chunk.len() > 1024 * 1024 {
            return Err(INVALID);
        }
        data.extend_from_slice(&chunk);
    }
    if status.is_success() {
        return serde_json::from_slice(&data).map_err(|_| INVALID);
    }
    #[derive(Deserialize)]
    struct Failure {
        code: String,
    }
    let failure = serde_json::from_slice::<Failure>(&data).ok();
    let code = failure.as_ref().map(|f| f.code.as_str());
    // Never forward arbitrary server text (which could contain credentials).
    const KNOWN: &[&str] = &[
        "invalid_request",
        "invalid_invite",
        "invite_required",
        "registration_closed",
        "email_taken",
        "already_bound",
        "quota_exceeded",
        "invalid_proof",
        "revision_conflict",
        "not_found",
        "rate_limited",
        "banned",
        "unavailable",
    ];
    Err(match status.as_u16() {
        401 => UNAUTHORIZED,
        429 => AccountError("rate_limited"),
        _ => AccountError(
            KNOWN
                .iter()
                .copied()
                .find(|c| Some(*c) == code)
                .unwrap_or("unavailable"),
        ),
    })
}

async fn ok(request: RequestBuilder) -> Result<()> {
    #[derive(Deserialize)]
    struct Reply {
        ok: bool,
    }
    if send::<Reply>(request).await?.ok {
        Ok(())
    } else {
        Err(INVALID)
    }
}

impl AccountClient {
    pub fn new(origin: ServerOrigin) -> Result<Self> {
        Self::with_proxy(origin, None)
    }

    pub fn with_proxy(origin: ServerOrigin, proxy: Option<DirectoryProxy>) -> Result<Self> {
        let client = DirectoryClient::with_proxy(origin, proxy.as_ref())
            .map_err(|_| AccountError("proxy"))?;
        Ok(Self {
            origin: client.origin,
            http: client.http,
            proxy: proxy.map(Arc::new),
        })
    }

    pub fn origin(&self) -> &ServerOrigin {
        &self.origin
    }

    fn request(&self, method: Method, path: &str) -> RequestBuilder {
        self.http
            .request(method, format!("{}/api/v1/{path}", self.origin))
    }

    fn auth(&self, method: Method, path: &str, access: &str) -> RequestBuilder {
        self.request(method, path).bearer_auth(access)
    }

    pub async fn auth_config(&self) -> Result<AuthConfig> {
        send(self.request(Method::GET, "auth/config")).await
    }

    pub async fn register(
        &self,
        login: Login<'_>,
        display_name: &str,
        invite_code: Option<&str>,
        vault: &WrappedVault,
    ) -> Result<AuthReply> {
        #[derive(Serialize)]
        struct Registration<'a> {
            #[serde(flatten)]
            login: Login<'a>,
            display_name: &'a str,
            invite_code: Option<&'a str>,
            #[serde(flatten)]
            vault: &'a WrappedVault,
        }
        send(
            self.request(Method::POST, "auth/register")
                .json(&Registration {
                    login,
                    display_name,
                    invite_code,
                    vault,
                }),
        )
        .await
    }

    pub async fn login(&self, login: Login<'_>) -> Result<AuthReply> {
        send(self.request(Method::POST, "auth/login").json(&login)).await
    }

    pub async fn refresh(&self, refresh_token: &str) -> Result<AuthReply> {
        #[derive(Serialize)]
        struct Refresh<'a> {
            refresh_token: &'a str,
        }
        send(
            self.request(Method::POST, "auth/refresh")
                .json(&Refresh { refresh_token }),
        )
        .await
    }

    pub async fn logout(&self, access: &str) -> Result<()> {
        ok(self.auth(Method::POST, "auth/logout", access)).await
    }

    pub async fn change_password(
        &self,
        access: &str,
        old_password: &str,
        new_password: &str,
        revoke_other_sessions: bool,
        vault: &WrappedVault,
    ) -> Result<()> {
        #[derive(Serialize)]
        struct Change<'a> {
            old_password: &'a str,
            new_password: &'a str,
            revoke_other_sessions: bool,
            #[serde(flatten)]
            vault: &'a WrappedVault,
        }
        ok(self
            .auth(Method::POST, "auth/change-password", access)
            .json(&Change {
                old_password,
                new_password,
                revoke_other_sessions,
                vault,
            }))
        .await
    }

    pub async fn me(&self, access: &str) -> Result<User> {
        send(self.auth(Method::GET, "user/me", access)).await
    }

    pub async fn devices(&self, access: &str) -> Result<Vec<Device>> {
        #[derive(Deserialize)]
        struct List {
            devices: Vec<Device>,
        }
        let devices = send::<List>(self.auth(Method::GET, "user/devices", access))
            .await?
            .devices;
        if devices
            .iter()
            .any(|d| d.device_id.parse::<DeviceId>().is_err())
        {
            return Err(INVALID);
        }
        Ok(devices)
    }

    pub async fn bind_challenge(&self, access: &str, device: &DeviceId) -> Result<String> {
        #[derive(Deserialize)]
        struct Nonce {
            nonce: String,
        }
        Ok(send::<Nonce>(
            self.auth(Method::POST, "user/devices/bind-challenge", access)
                .json(&json!({"device_id":device.to_string()})),
        )
        .await?
        .nonce)
    }

    pub async fn bind(
        &self,
        access: &str,
        device: &DeviceId,
        nonce: &str,
        signature: &str,
        binding: Binding<'_>,
        force_transfer: bool,
    ) -> Result<()> {
        let mut body = serde_json::to_value(binding).map_err(|_| INVALID)?;
        body["device_id"] = device.to_string().into();
        body["nonce"] = nonce.into();
        body["signature"] = signature.into();
        body["force_transfer"] = force_transfer.into();
        ok(self
            .auth(Method::POST, "user/devices/bind", access)
            .json(&body))
        .await
    }

    pub async fn patch_device(
        &self,
        access: &str,
        device: &DeviceId,
        binding: Binding<'_>,
    ) -> Result<()> {
        ok(self
            .auth(Method::PATCH, &format!("user/devices/{device}"), access)
            .json(&binding))
        .await
    }

    pub async fn unbind_device(&self, access: &str, device: &DeviceId) -> Result<()> {
        ok(self.auth(Method::DELETE, &format!("user/devices/{device}"), access)).await
    }

    pub async fn get_vault(&self, access: &str, device: &DeviceId) -> Result<VaultItem> {
        let value: VaultItem =
            send(self.auth(Method::GET, &format!("user/vault/{device}"), access)).await?;
        if value.device_id != device.to_string() {
            return Err(INVALID);
        }
        Ok(value)
    }

    pub async fn put_vault(
        &self,
        access: &str,
        device: &DeviceId,
        fingerprint: &str,
        item: &EncryptedPassword,
        expected_revision: u64,
    ) -> Result<u64> {
        #[derive(Deserialize)]
        struct Revision {
            revision: u64,
        }
        Ok(send::<Revision>(self.auth(Method::PUT,&format!("user/vault/{device}"),access).json(&json!({
            "fingerprint":fingerprint,"nonce":item.nonce,"ciphertext":item.ciphertext,"expected_revision":expected_revision
        }))).await?.revision)
    }

    pub async fn delete_vault(&self, access: &str, device: &DeviceId) -> Result<()> {
        ok(self.auth(Method::DELETE, &format!("user/vault/{device}"), access)).await
    }

    pub async fn device_flow_start(
        &self,
        kind: &str,
        client_label: &str,
        ephemeral_pubkey: &str,
    ) -> Result<FlowStart> {
        send(self.request(Method::POST, "auth/device/start").json(
            &json!({ "kind":kind,"client_label":client_label,"ephemeral_pubkey":ephemeral_pubkey }),
        ))
        .await
    }

    pub async fn device_flow_lookup(&self, access: &str, lookup: Lookup<'_>) -> Result<Challenge> {
        let query = match lookup {
            Lookup::CodeId(id) => ("code_id", id),
            Lookup::UserCode(code) => ("user_code", code),
        };
        send(
            self.auth(Method::GET, "auth/device/lookup", access)
                .query(&[query]),
        )
        .await
    }

    pub async fn device_flow_approve(
        &self,
        access: &str,
        id: &str,
        user_code: &str,
        sealed_avk: &str,
    ) -> Result<()> {
        ok(self
            .auth(Method::POST, &flow_path(id, "approve")?, access)
            .json(&json!({"user_code":user_code,"sealed_avk":sealed_avk})))
        .await
    }

    pub async fn device_flow_poll(&self, id: &str) -> Result<FlowPoll> {
        send(self.request(Method::GET, &flow_path(id, "poll")?)).await
    }

    pub fn subscribe(&self, access: &str) -> AccountEvents {
        AccountEvents {
            client: self.clone(),
            access: Zeroizing::new(access.to_owned()),
            socket: None,
            backoff: 0,
        }
    }
}

#[derive(Deserialize, Serialize, Debug)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum AccountEvent {
    #[serde(skip_deserializing)]
    Connected,
    #[serde(skip_deserializing)]
    Disconnected,
    DevicePresence {
        device_id: String,
        online: bool,
        last_seen_at: i64,
    },
    DeviceBindingChanged {
        device_id: String,
        action: String,
    },
    AccountUpdated {
        plan_tier: String,
        max_devices: u32,
        relay_bw_mbps: u32,
        ai_enabled: bool,
        status: String,
    },
}

type Socket = WebSocketStream<MaybeTlsStream<TcpStream>>;

pub struct AccountEvents {
    client: AccountClient,
    access: Zeroizing<String>,
    socket: Option<Socket>,
    backoff: u64,
}

impl AccountEvents {
    async fn connect(&self) -> Result<Socket> {
        let origin = &self.client.origin;
        let mut request = format!(
            "{}/api/v1/ws/user",
            origin.as_str().replacen("http", "ws", 1)
        )
        .into_client_request()
        .map_err(|_| INVALID)?;
        let mut bearer =
            reqwest::header::HeaderValue::from_str(&format!("Bearer {}", self.access.as_str()))
                .map_err(|_| INVALID)?;
        bearer.set_sensitive(true);
        request.headers_mut().insert("authorization", bearer);
        let config = WebSocketConfig::default()
            .max_message_size(Some(16384))
            .max_frame_size(Some(16384));
        let result = if let Some(proxy) = &self.client.proxy {
            let stream = proxy.tunnel(origin).await.map_err(|_| NETWORK)?;
            client_async_tls_with_config(request, stream, Some(config), None).await
        } else {
            connect_async_with_config(request, Some(config), true).await
        };
        match result {
            Ok((socket, _)) => Ok(socket),
            Err(WsError::Http(r)) if r.status() == 401 => Err(UNAUTHORIZED),
            Err(_) => Err(NETWORK),
        }
    }

    /// Reconnect after network failures. On 401 the session owner must rotate
    /// its refresh token once, persist both tokens and subscribe again.
    pub async fn next_event(&mut self) -> Result<AccountEvent> {
        loop {
            if let Some(socket) = &mut self.socket {
                match timeout(Duration::from_secs(65), socket.next()).await {
                    Ok(Some(Ok(Message::Text(s)))) => {
                        if let Ok(event) = serde_json::from_str(&s) {
                            return Ok(event);
                        }
                        continue;
                    }
                    Ok(Some(Ok(Message::Ping(_)))) => {
                        if matches!(
                            timeout(Duration::from_secs(5), socket.flush()).await,
                            Ok(Ok(()))
                        ) {
                            continue;
                        }
                    }
                    Ok(Some(Ok(Message::Pong(_)))) => continue,
                    _ => {}
                }
                self.socket = None;
            } else {
                if self.backoff != 0 {
                    sleep(Duration::from_secs(self.backoff)).await;
                }
                match timeout(Duration::from_secs(10), self.connect()).await {
                    Ok(Ok(socket)) => {
                        self.socket = Some(socket);
                        self.backoff = 0;
                        return Ok(AccountEvent::Connected);
                    }
                    Ok(Err(AccountError("unauthorized"))) => return Err(UNAUTHORIZED),
                    _ => {}
                }
            }
            self.backoff = (self.backoff * 2).clamp(1, 30);
            return Ok(AccountEvent::Disconnected);
        }
    }
}
