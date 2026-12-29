//! The CLI and the desktop share one encrypted account session per origin.
use std::{
    io::{self, Write},
    time::Duration,
};

use nexdesk_core::DeviceId;
use nexdesk_directory::{
    AccountClient, ServerOrigin,
    account::{AccountError, AuthReply, Device, FlowPoll, Login, User},
    vault_crypto::{Avk, create_ephemeral_key, decrypt_device_password, unseal_avk, unwrap_avk},
};
use nexdesk_session::pairing::{ConnectionSecret, HostIdentity};
use nexdesk_store::{AccountSession, Store};
use serde_json::json;
use tokio::time::{sleep, timeout};
use zeroize::Zeroizing;

use crate::{Result, invalid, parse_password};

const GUEST: AccountError = AccountError("not_logged_in");
const INVALID_SESSION: AccountError = AccountError("unauthorized");
pub const AI_REQUIRED: &str = "ai_entitlement_required";

pub fn origin(store: &Store, server: Option<&str>) -> Result<ServerOrigin> {
    if let Some(server) = server {
        return Ok(server.parse()?);
    }
    if let Some(origin) = store.cli_directory()? {
        return Ok(origin);
    }
    let preferences = store.desktop_preferences()?;
    if preferences.use_self_hosted && !preferences.directory.is_empty() {
        return Ok(preferences.directory.parse()?);
    }
    Ok(option_env!("NEXDESK_DEFAULT_DIRECTORY")
        .unwrap_or("https://desk.zoukaixin.cn")
        .parse()?)
}

pub fn printable(text: &str) -> String {
    text.chars()
        .filter(|ch| {
            !ch.is_control() && !matches!(ch, '\u{202a}'..='\u{202e}' | '\u{2066}'..='\u{2069}')
        })
        .collect()
}

fn label() -> String {
    let name = nexdesk_platform::host_name().unwrap_or(std::env::consts::OS);
    let name = printable(name);
    let limit = name.floor_char_boundary(128 - "Twinsill CLI ()".len());
    format!("Twinsill CLI ({})", &name[..limit])
}

async fn device_login(client: &AccountClient, out: &mut dyn Write) -> Result<(AuthReply, Avk)> {
    let pair = create_ephemeral_key()?;
    let flow = client
        .device_flow_start("cli_device", &label(), &pair.ephemeral_pubkey)
        .await?;
    let code = &flow.user_code;
    if code.len() != 9
        || !code.bytes().enumerate().all(|(i, c)| {
            if i == 4 {
                c == b'-'
            } else {
                b"ABCDEFGHJKMNPQRSTUVWXYZ23456789".contains(&c)
            }
        })
    {
        return Err(AccountError("invalid_response").into());
    }
    writeln!(out, "Authorization code  {code}")?;
    writeln!(out, "{}/approve?user_code={code}", client.origin())?;
    writeln!(out, "Approve in your signed-in Web, desktop or mobile app.")?;
    out.flush()?;
    let poll = async {
        let mut interval = Duration::from_secs(5);
        loop {
            sleep(interval).await;
            match client.device_flow_poll(&flow.code_id).await {
                Ok(FlowPoll::Pending) => {}
                Err(AccountError("rate_limited" | "network")) => interval += Duration::from_secs(5),
                Err(err) => return Err(err),
                Ok(FlowPoll::Expired) => return Err(AccountError("device_code_expired")),
                Ok(FlowPoll::Approved {
                    session,
                    sealed_avk,
                }) => return Ok((session, sealed_avk)),
            }
        }
    };
    let (session, sealed) = timeout(Duration::from_secs(flow.expires_in.min(3600)), poll)
        .await
        .map_err(|_| AccountError("device_code_expired"))??;
    let key = sealed
        .as_deref()
        .ok_or(AccountError("missing_sealed_avk"))
        .and_then(|sealed| {
            unseal_avk(pair, sealed).map_err(|_| AccountError("invalid_sealed_avk"))
        });
    match key {
        Ok(key) => Ok((*session, key)),
        Err(err) => {
            let _ = client.logout(&session.access_token).await;
            Err(err.into())
        }
    }
}

async fn login(
    store: &Store,
    client: AccountClient,
    email: Option<&str>,
    out: &mut dyn Write,
) -> Result<()> {
    let (reply, avk) = if let Some(email) = email {
        let password = Zeroizing::new(rpassword::prompt_password("Account password: ")?);
        let reply = client
            .login(Login {
                email,
                password: &password,
                client_kind: "cli",
                client_label: &label(),
            })
            .await?;
        let Some(key) = reply
            .vault
            .as_ref()
            .and_then(|v| unwrap_avk(v, &password).ok())
        else {
            let _ = client.logout(&reply.access_token).await;
            return Err(invalid("could not unlock the account vault").into());
        };
        (reply, key)
    } else {
        device_login(&client, out).await?
    };
    let session = AccountSession {
        user_id: reply.user.id,
        email: reply.user.email,
        access_token: reply.access_token,
        refresh_token: reply.refresh_token,
        avk,
    };
    let origin = client.origin();
    if let Err(err) = store.write_account_session(origin, &session) {
        let _ = client.logout(&session.access_token).await;
        return Err(err.into());
    }
    store.save_cli_directory(origin)?;
    writeln!(
        out,
        "Signed in as {} at {origin}",
        printable(&session.email)
    )?;
    Ok(())
}

pub struct Account<'s> {
    store: &'s Store,
    client: AccountClient,
    session: AccountSession,
}

impl<'s> Account<'s> {
    pub fn load(store: &'s Store, origin: &ServerOrigin) -> Result<Option<Self>> {
        let Some(session) = store.read_account_session(origin)? else {
            return Ok(None);
        };
        Ok(Some(Self {
            store,
            client: AccountClient::new(origin.clone())?,
            session,
        }))
    }

    fn clear_current(&self) -> Result<()> {
        self.store.update_account_session_if_current(
            self.client.origin(),
            &self.session.refresh_token,
            None,
        )?;
        Ok(())
    }

    async fn rotate(&mut self) -> Result<()> {
        let origin = self.client.origin();
        let current = self
            .store
            .read_account_session(origin)?
            .ok_or(INVALID_SESSION)?;
        if current.user_id != self.session.user_id {
            return Err(INVALID_SESSION.into());
        }
        // The desktop or another CLI invocation may already have rotated the pair.
        if current.refresh_token != self.session.refresh_token {
            self.session = current;
            return Ok(());
        }
        let reply = match self.client.refresh(&self.session.refresh_token).await {
            Ok(reply) if reply.user.id == self.session.user_id && reply.user.status != "banned" => {
                reply
            }
            Ok(_) | Err(AccountError("unauthorized" | "banned")) => {
                self.clear_current()?;
                return Err(INVALID_SESSION.into());
            }
            Err(err) => return Err(err.into()),
        };
        self.session.access_token = reply.access_token;
        self.session.refresh_token = reply.refresh_token;
        self.session.email = reply.user.email;
        if !self.store.update_account_session_if_current(
            origin,
            &current.refresh_token,
            Some(&self.session),
        )? {
            return Err(INVALID_SESSION.into());
        }
        Ok(())
    }

    async fn request<T>(
        &mut self,
        operation: impl AsyncFn(&AccountClient, &str) -> std::result::Result<T, AccountError>,
    ) -> Result<T> {
        let mut response = operation(&self.client, &self.session.access_token).await;
        if matches!(response, Err(AccountError("unauthorized"))) {
            self.rotate().await?;
            response = operation(&self.client, &self.session.access_token).await;
        }
        if matches!(response, Err(AccountError("unauthorized" | "banned"))) {
            self.clear_current()?;
        }
        Ok(response?)
    }

    async fn me(&mut self) -> Result<User> {
        let user = self.request(AccountClient::me).await?;
        if user.status == "banned" || user.id != self.session.user_id {
            self.clear_current()?;
            return Err(INVALID_SESSION.into());
        }
        Ok(user)
    }

    pub async fn devices(&mut self) -> Result<Vec<Device>> {
        self.request(AccountClient::devices).await
    }

    pub async fn secret(
        &mut self,
        device: &DeviceId,
        expected: HostIdentity,
    ) -> Result<Zeroizing<ConnectionSecret>> {
        let item = self
            .request(async |client, access| client.get_vault(access, device).await)
            .await?;
        if item.fingerprint != expected.to_string() {
            return Err(invalid("vault fingerprint differs from the device fingerprint").into());
        }
        let clear = decrypt_device_password(&self.session.avk, &item.device_id, &item.item)?;
        Ok(Zeroizing::new(parse_password(&clear)?))
    }
}

pub async fn require_ai(account: Option<&mut Account<'_>>) -> Result<()> {
    if let Some(account) = account {
        match account.me().await {
            Ok(user) if user.ai_enabled => return Ok(()),
            Ok(_) => {}
            Err(error)
                if matches!(
                    error.downcast_ref::<AccountError>(),
                    Some(AccountError("unauthorized" | "banned"))
                ) => {}
            Err(error) => return Err(error),
        }
    }
    Err(AccountError(AI_REQUIRED).into())
}

pub fn resolve(target: &str, devices: &[Device]) -> Result<DeviceId> {
    if let Ok(device) = target.parse() {
        return Ok(device);
    }
    let name = target.trim().to_lowercase();
    let mut matches = devices.iter().filter(|d| {
        !name.is_empty() && (d.alias.to_lowercase() == name || d.hostname.to_lowercase() == name)
    });
    let device = matches
        .next()
        .ok_or_else(|| invalid("no matching device, sign in or use a 9-digit device ID"))?;
    if matches.next().is_some() {
        return Err(invalid("ambiguous device name, use the 9-digit device ID").into());
    }
    Ok(device.device_id.parse()?)
}

pub async fn command(
    store: &Store,
    command: &str,
    args: &[String],
    out: &mut dyn Write,
) -> Result<()> {
    let mut server = None;
    let mut email = None;
    let mut json = false;
    let mut args = args.iter().map(String::as_str);
    while let Some(arg) = args.next() {
        match arg {
            "--email" if command == "login" && email.is_none() => {
                email = Some(
                    args.next()
                        .filter(|s| !s.starts_with("--") && !s.is_empty())
                        .ok_or_else(|| invalid("missing email"))?,
                )
            }
            "--json" if matches!(command, "whoami" | "devices") && !json => json = true,
            "--server" if command != "login" && server.is_none() => {
                server = Some(args.next().ok_or_else(|| invalid("missing directory"))?)
            }
            s if command == "login" && server.is_none() && !s.starts_with('-') => server = Some(s),
            _ => return Err(invalid("unsupported option").into()),
        }
    }
    let origin = origin(store, server)?;
    if command == "login" {
        return login(store, AccountClient::new(origin)?, email, out).await;
    }
    let mut account = Account::load(store, &origin)?.ok_or(GUEST)?;
    match command {
        "logout" => {
            let result = account.request(AccountClient::logout).await;
            account.clear_current()?;
            writeln!(out, "Signed out locally from {origin}")?;
            result?;
        }
        "whoami" => {
            let user = account.me().await?;
            if json {
                let mut summary = serde_json::to_value(user)?;
                summary["origin"] = json!(origin.as_str());
                writeln!(out, "{summary}")?;
            } else {
                writeln!(
                    out,
                    "{} ({}) at {origin}",
                    printable(&user.email),
                    printable(&user.display_name)
                )?;
                writeln!(
                    out,
                    "Plan  {}   Devices  {} / {}   AI enabled  {}   Status  {}",
                    printable(&user.plan_tier),
                    user.bound_devices,
                    user.max_devices,
                    user.ai_enabled,
                    printable(&user.status)
                )?;
            }
        }
        "devices" => {
            let devices = account.devices().await?;
            if json {
                writeln!(
                    out,
                    "{}",
                    json!({"origin":origin.as_str(),"devices":devices})
                )?;
            } else {
                writeln!(
                    out,
                    "DEVICE ID  ONLINE  REVOKED  VAULT  OS          ALIAS / HOST                 GROUP"
                )?;
                for d in devices {
                    let name = if d.alias.is_empty() {
                        d.hostname
                    } else {
                        d.alias
                    };
                    writeln!(
                        out,
                        "{}  {:<6}  {:<7}  {:<5}  {:<10}  {:<27}  {}",
                        d.device_id,
                        d.online,
                        d.revoked,
                        d.has_vault,
                        printable(&d.os_family),
                        printable(&name),
                        printable(&d.group_name)
                    )?;
                }
            }
        }
        _ => return Err(io::Error::other("unknown command").into()),
    }
    Ok(())
}
