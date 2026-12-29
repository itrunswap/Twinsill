#![forbid(unsafe_code)]

use account::Account;
use nexdesk_core::{DeviceId, TransportPreference};
use nexdesk_directory::{ServerOrigin, account::AccountError};
use nexdesk_session::{
    DesktopRequest,
    collaboration::Capabilities,
    connect_routed_with_fallback,
    pairing::{ConnectionSecret, HostIdentity},
};
use nexdesk_store::Store;
use serde_json::json;
use std::io::{self, BufRead, IsTerminal, Write};
use zeroize::Zeroizing;

mod account;
mod args;
mod bridge;
mod browser;
mod desktop;
mod files;
mod input;
mod probe;
mod render;
mod shell;
mod terminal;

type Result<T> = std::result::Result<T, Box<dyn std::error::Error>>;

pub fn renderer() -> &'static str {
    render::Backend::detect().name()
}

pub fn terminal_report() -> io::Result<String> {
    if !io::stdin().is_terminal() || !io::stdout().is_terminal() {
        return Err(invalid("an interactive terminal is required (use ssh -t)"));
    }
    let _terminal = terminal::Terminal::open()?;
    let size = crossterm::terminal::size()?;
    Ok(probe::Display::detect(None, size)?.report(size))
}

fn engine(value: &str) -> io::Result<Option<TransportPreference>> {
    match value {
        "auto" => Ok(None),
        "native" if TransportPreference::NATIVE_SUPPORTED => {
            Ok(Some(TransportPreference::NativeUdp))
        }
        "native" => Err(invalid("native transport is unavailable on this platform")),
        "webrtc" if cfg!(feature = "webrtc") => Ok(Some(TransportPreference::WebRtc)),
        "webrtc" => Err(invalid("this build does not include WebRTC")),
        _ => Err(invalid("expected --engine auto|native|webrtc")),
    }
}

struct Target<'s> {
    store: &'s Store,
    engine: Option<TransportPreference>,
    origin: ServerOrigin,
    device: DeviceId,
    pin: Option<HostIdentity>,
    account: Option<Account<'s>>,
    vault_fingerprint: Option<String>,
    capabilities: Capabilities,
    input: bool,
    start_chroma_444: bool,
    video_enabled: bool,
}

impl Target<'_> {
    async fn vault_secret(&mut self) -> Result<Zeroizing<ConnectionSecret>> {
        let Some(fingerprint) = self.vault_fingerprint.as_deref() else {
            return Err(invalid("no active vault item for this device").into());
        };
        let fingerprint = fingerprint.parse::<HostIdentity>()?;
        if self.pin.is_some_and(|pin| pin != fingerprint) {
            return Err(invalid("vault device fingerprint differs from the local pin").into());
        }
        self.account
            .as_mut()
            .ok_or_else(|| invalid("vault access requires an account"))?
            .secret(&self.device, fingerprint)
            .await
    }

    async fn connect(
        self,
        code: Zeroizing<ConnectionSecret>,
        confirm: impl AsyncFnOnce(HostIdentity) -> bool,
        waiting: impl FnOnce(),
    ) -> Result<nexdesk_session::ConnectedDesktop> {
        let pin = self.pin;
        let cloud = self
            .vault_fingerprint
            .as_deref()
            .map(str::parse::<HostIdentity>)
            .transpose()?;
        drop(self.account);
        // Both variants of the owned pairing credential zeroize their own storage.
        let secret = (*code).clone();
        drop(code);
        let desktop = connect_routed_with_fallback(
            (self.origin.clone(), self.device.clone()),
            secret,
            pin,
            DesktopRequest {
                file_parent: None,
                input: self.input,
                resume: None,
                capabilities: Some(self.capabilities),
                controller: None,
                force_relay: false,
                system_cursor: false,
                transport_engine: self.engine.unwrap_or_default(),
                prefer_hardware_decode: true,
                start_chroma_444: self.start_chroma_444,
                native_diagnostics: None,
                file_transfer_peer: None,
                delivery: &[],
                video_enabled: self.video_enabled,
            },
            self.engine.is_none(),
            async move |identity| {
                // A directory fingerprint may veto a connection, never approve one.
                if cloud.is_some_and(|expected| expected != identity) {
                    return false;
                }
                pin.is_some() || confirm(identity).await
            },
            waiting,
        )
        .await?;
        self.store.directory_connected(
            &self.origin,
            &self.device,
            desktop.connection.identity,
            None,
        )?;
        Ok(desktop)
    }
}

/// The command boundary accepts a profile and bridge streams so integration
/// tests can exercise the same code with an isolated in-memory credential vault.
pub async fn run(
    store: &Store,
    command: &str,
    args: &[String],
    input: impl BufRead + Send + 'static,
    out: &mut dyn Write,
) -> Result<()> {
    if matches!(command, "login" | "whoami" | "devices" | "logout") {
        let result = account::command(store, command, args, out).await;
        if let Err(err) = &result
            && args.iter().any(|s| s == "--json")
        {
            let code = err
                .downcast_ref::<AccountError>()
                .map_or("account_unavailable", |e| e.0);
            writeln!(out, "{}", json!({"error":code}))?;
        }
        return result;
    }
    let options = args::parse(command, args)?;
    if let Some(host) = options.ssh {
        return browser::via_ssh(host, &options, out);
    }
    let origin = account::origin(store, options.server)?;
    let bridge = command == "bridge";
    let alias = options.target.parse::<DeviceId>().is_err();
    let mut account = if !bridge || alias || options.account || options.require_ai {
        Account::load(store, &origin)?
    } else {
        None
    };
    if options.require_ai
        && let Err(err) = account::require_ai(account.as_mut()).await
    {
        let code = err
            .downcast_ref::<AccountError>()
            .map_or("account_unavailable", |e| e.0);
        let message = if code == account::AI_REQUIRED {
            "当前账号未开通 Pi AI 托管权益，请在平台端升级套餐或开启 AI 权限"
        } else {
            "无法验证账号权限"
        };
        writeln!(
            out,
            "{}",
            json!({"event":"error","code":code,"message":message})
        )?;
        out.flush()?;
        return Err(err);
    }
    let devices = if let Some(account) = &mut account
        && (!bridge || alias || options.account)
    {
        match account.devices().await {
            Ok(devices) => devices,
            Err(error)
                if !bridge
                    && !alias
                    && matches!(
                        error.downcast_ref::<AccountError>(),
                        Some(AccountError("unauthorized"))
                    ) =>
            {
                eprintln!("Your sign-in expired. Continue with the device password.");
                Vec::new()
            }
            Err(error) => return Err(error),
        }
    } else {
        Vec::new()
    };
    let device = account::resolve(options.target, &devices)?;
    let local = store.directory_pin(&origin, &device)?;
    if local.is_some() && options.pin.is_some() && local != options.pin {
        return Err(invalid("specified fingerprint differs from the local pin").into());
    }
    let vault_fingerprint = devices
        .into_iter()
        .find(|d| d.device_id == device.to_string() && d.has_vault && !d.revoked)
        .map(|d| d.fingerprint);
    let mut target = Target {
        store,
        engine: options.engine,
        origin,
        device,
        pin: local.or(options.pin),
        account,
        vault_fingerprint,
        capabilities: match command {
            "shell" => Capabilities::SHELL,
            "push" => Capabilities::FILE_WRITE,
            "pull" => Capabilities::FILE_READ,
            "view" if options.audio => Capabilities::AUDIO,
            _ => Capabilities::default(),
        },
        input: options.input,
        start_chroma_444: command == "view"
            && (options.browser || options.backend != Some(render::Backend::Ansi)),
        video_enabled: options.transfer.is_none(),
    };
    nexdesk_platform::initialize();
    if bridge {
        return bridge::run(target, options.account, input, out).await;
    }
    if options.transfer.is_none() && (!io::stdin().is_terminal() || !io::stdout().is_terminal()) {
        return Err(invalid("an interactive terminal is required").into());
    }
    // Fail before prompting or requesting host approval if the tunnel port is occupied.
    let browser = if options.browser {
        Some(browser::Viewer::bind(options.browser_port).await?)
    } else {
        None
    };
    let code = if target.vault_fingerprint.is_some() {
        target.vault_secret().await?
    } else {
        let input = Zeroizing::new(rpassword::prompt_password("Connection password: ")?);
        Zeroizing::new(parse_password(&input)?)
    };
    let connected = target
        .connect(
            code,
            async |identity| {
                if !io::stdin().is_terminal() {
                    eprintln!("Host fingerprint {identity}. Confirm on an interactive terminal or supply a verified --pin.");
                    return false;
                }
                tokio::task::spawn_blocking(move || {
                    eprintln!("Host fingerprint {identity}");
                    eprintln!("Compare it with the host display and type yes to continue.");
                    let mut reply = String::new();
                    io::stdin().read_line(&mut reply).is_ok() && reply.trim() == "yes"
                })
                .await
                .unwrap_or(false)
            },
            || eprintln!("Waiting for local authorization on the host."),
        )
        .await?;
    if let Some(viewer) = browser {
        viewer.run(connected, options.input, out).await
    } else if let Some(transfer) = options.transfer {
        transfer.run(connected).await
    } else if command == "shell" {
        shell::run(connected).await
    } else {
        desktop::run(connected, options.backend).await
    }
}

fn parse_password(input: &str) -> io::Result<ConnectionSecret> {
    ConnectionSecret::entered(input.as_bytes())
        .map_err(|_| invalid("enter 6 to 24 printable ASCII characters without spaces"))
}

fn invalid(message: &'static str) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidInput, message)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn auto_is_distinct_from_forcing_the_platform_default() {
        assert_eq!(engine("auto").unwrap(), None);
        assert_eq!(
            engine("native").is_ok(),
            TransportPreference::NATIVE_SUPPORTED
        );
        assert_eq!(engine("webrtc").is_ok(), cfg!(feature = "webrtc"));
        assert!(engine("unexpected").is_err());
    }

    #[tokio::test]
    async fn all_clients_reject_duplicate_or_invalid_engines_before_prompting() {
        for command in ["view", "shell", "bridge"] {
            for flags in [
                vec!["--engine"],
                vec!["--engine", "other"],
                vec!["--engine", "auto", "--engine", "auto"],
            ] {
                let flags = flags.into_iter().map(String::from).collect::<Vec<_>>();
                let mut args = vec!["http://127.0.0.1:18080".into(), "123456789".into()];
                args.extend(flags);
                let issue = run(
                    &Store::open_in_memory().unwrap(),
                    command,
                    &args,
                    io::empty(),
                    &mut Vec::new(),
                )
                .await
                .unwrap_err();
                assert!(
                    issue.to_string().contains("engine")
                        || issue.to_string().contains("unsupported option")
                );
            }
        }
    }
}
