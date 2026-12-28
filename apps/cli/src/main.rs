#![forbid(unsafe_code)]

use std::env;
use std::fmt::Display;
use std::io::{self, IsTerminal};
use std::process::ExitCode;

use nexdesk_core::{DeviceId, LanEndpoint, TargetError, TransportPreference};
use nexdesk_directory::ServerOrigin;
use nexdesk_session::{
    DesktopRequest,
    collaboration::Capabilities,
    connect_routed_with_fallback,
    pairing::{ConnectionSecret, HostIdentity},
};
use zeroize::Zeroizing;

mod bridge;
mod desktop;
mod input;
mod render;
mod shell;
mod terminal;

type Result<T> = std::result::Result<T, Box<dyn std::error::Error>>;

const USAGE: &str = "Twinsill CLI

Usage:
  twinsill-cli doctor
  twinsill-cli check-id DEVICE_ID
  twinsill-cli check-lan IP PORT
  twinsill-cli view DIRECTORY DEVICE_ID [--control] [--audio]
                  [--render auto|ansi|kitty|sixel] [--pin FINGERPRINT]
                  [--engine auto|native|webrtc]
  twinsill-cli shell DIRECTORY DEVICE_ID [--pin FINGERPRINT] [--engine auto|native|webrtc]
  twinsill-cli bridge DIRECTORY DEVICE_ID [--control] [--engine auto|native|webrtc]

The password prompt has no echo. Desktop viewing starts muted.
Use Ctrl+G to enter the local command prompt and Ctrl+Q to disconnect.
";

#[tokio::main(worker_threads = 2)]
async fn main() -> ExitCode {
    nexdesk_session::NativeIceLog::install_if_unset();
    let args: Vec<_> = env::args().skip(1).collect();
    match args.as_slice() {
        [] => show_help(),
        [help] if help == "--help" || help == "-h" => show_help(),
        [doctor] if doctor == "doctor" => {
            println!(
                "Twinsill CLI {} ({}-{})",
                env!("CARGO_PKG_VERSION"),
                env::consts::OS,
                env::consts::ARCH,
            );
            println!("Renderer: {}", render::Backend::detect().name());
            println!("Terminal input: {}", io::stdin().is_terminal());
            ExitCode::SUCCESS
        }
        [command, id] if command == "check-id" => report(id.parse::<DeviceId>()),
        [command, ip, port] if command == "check-lan" => report(LanEndpoint::parse(ip, port)),
        [command, server, device, flags @ ..]
            if matches!(command.as_str(), "view" | "shell" | "bridge") =>
        {
            match run(command, server, device, flags).await {
                Ok(()) => ExitCode::SUCCESS,
                Err(error) => {
                    eprintln!("Twinsill CLI: {error}");
                    ExitCode::FAILURE
                }
            }
        }
        _ => {
            eprintln!("{USAGE}");
            ExitCode::from(2)
        }
    }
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

struct Target {
    engine: Option<TransportPreference>,
    origin: ServerOrigin,
    device: DeviceId,
    pin: Option<HostIdentity>,
    capabilities: Capabilities,
    input: bool,
    start_chroma_444: bool,
}

impl Target {
    async fn connect(
        self,
        code: ConnectionSecret,
        confirm: impl AsyncFnOnce(HostIdentity) -> bool,
        waiting: impl FnOnce(),
    ) -> Result<nexdesk_session::ConnectedDesktop> {
        let pin = self.pin;
        let desktop = connect_routed_with_fallback(
            (self.origin, self.device),
            code,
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
                video_enabled: true,
            },
            self.engine.is_none(),
            async move |identity| pin.is_some() || confirm(identity).await,
            waiting,
        )
        .await?;
        Ok(desktop)
    }
}

async fn run(command: &str, server: &str, device: &str, flags: &[String]) -> Result<()> {
    let mut target = Target {
        engine: None,
        origin: server.parse()?,
        device: device.parse()?,
        pin: None,
        capabilities: if command == "shell" {
            Capabilities::SHELL
        } else {
            Capabilities::default()
        },
        input: false,
        start_chroma_444: false,
    };
    let mut engine_set = false;
    let mut backend = None;
    let mut flags = flags.iter().map(String::as_str);
    while let Some(flag) = flags.next() {
        match flag {
            "--engine" if !engine_set => {
                target.engine = engine(
                    flags
                        .next()
                        .ok_or_else(|| invalid("missing transport engine"))?,
                )?;
                engine_set = true;
            }
            "--pin" if target.pin.is_none() && command != "bridge" => {
                target.pin = Some(
                    flags
                        .next()
                        .ok_or_else(|| invalid("missing fingerprint"))?
                        .parse()?,
                );
            }
            "--control" if command != "shell" => target.input = true,
            "--audio" if command == "view" => {
                target.capabilities = target.capabilities.with(Capabilities::AUDIO)
            }
            "--render" if command == "view" && backend.is_none() => {
                backend = Some(
                    flags
                        .next()
                        .ok_or_else(|| invalid("missing renderer"))?
                        .parse()?,
                );
            }
            _ => return Err(invalid("unsupported option").into()),
        }
    }
    nexdesk_platform::initialize();
    if command == "bridge" {
        return bridge::run(target).await;
    }
    if !io::stdin().is_terminal() || !io::stdout().is_terminal() {
        return Err(invalid("an interactive terminal is required").into());
    }
    let backend = backend.unwrap_or_else(render::Backend::detect);
    target.start_chroma_444 = command == "view" && backend != render::Backend::Ansi;
    let code = tokio::task::spawn_blocking(|| {
        let input = Zeroizing::new(rpassword::prompt_password("Connection password: ")?);
        parse_password(&input)
    })
    .await??;
    let connected = target
        .connect(
            code,
            async |identity| {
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
    if command == "shell" {
        shell::run(connected).await
    } else {
        desktop::run(connected, backend).await
    }
}

fn parse_password(input: &str) -> io::Result<ConnectionSecret> {
    ConnectionSecret::entered(input.as_bytes())
        .map_err(|_| invalid("enter 6 to 24 printable ASCII characters without spaces"))
}

fn invalid(message: &'static str) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidInput, message)
}

fn show_help() -> ExitCode {
    print!("{USAGE}");
    ExitCode::SUCCESS
}

fn report<T: Display>(result: std::result::Result<T, TargetError>) -> ExitCode {
    match result {
        Ok(target) => {
            println!("{target}");
            ExitCode::SUCCESS
        }
        Err(error) => {
            eprintln!("{error}");
            ExitCode::from(2)
        }
    }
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
                let issue = run(command, "http://127.0.0.1:18080", "123456789", &flags)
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
