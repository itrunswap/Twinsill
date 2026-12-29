#![forbid(unsafe_code)]

use std::env;
use std::fmt::Display;
use std::io::{self, IsTerminal};
use std::process::ExitCode;

use nexdesk_cli::{renderer, run};
use nexdesk_core::{DeviceId, LanEndpoint, TargetError};
use nexdesk_store::Store;

const USAGE: &str = "Twinsill CLI

Usage:
  twinsill-cli doctor [--terminal]
  twinsill-cli check-id DEVICE_ID
  twinsill-cli check-lan IP PORT
  twinsill-cli login [DIRECTORY] [--email EMAIL]
  twinsill-cli whoami [--server DIRECTORY] [--json]
  twinsill-cli devices [--server DIRECTORY] [--json]
  twinsill-cli logout [--server DIRECTORY]
  twinsill-cli view [DIRECTORY] TARGET [--server DIRECTORY] [--control] [--audio]
                  [--render auto|ansi|kitty|sixel] [--pin FINGERPRINT]
                  [--engine auto|native|webrtc]
  twinsill-cli view [DIRECTORY] TARGET --browser [--control] [--server DIRECTORY]
                  [--browser-port PORT] [--ssh [USER@]HOST] [--pin FINGERPRINT]
                  [--engine auto|native|webrtc]
  twinsill-cli shell [DIRECTORY] TARGET [--server DIRECTORY] [--pin FINGERPRINT] [--engine auto|native|webrtc]
  twinsill-cli bridge [DIRECTORY] TARGET [--server DIRECTORY] [--control]
                  [--engine auto|native|webrtc] [--account] [--require-ai]
  twinsill-cli push LOCAL_FILE TARGET:REMOTE_DIR [--server DIRECTORY]
                  [--pin FINGERPRINT] [--engine auto|native|webrtc]
  twinsill-cli pull TARGET:REMOTE_PATH LOCAL_DIR [--server DIRECTORY]
                  [--pin FINGERPRINT] [--engine auto|native|webrtc]

TARGET accepts a 9-digit device ID or an exact account alias or host name.
Choose either a positional DIRECTORY or --server. Login remembers the server.

The password prompt has no echo. Desktop viewing starts muted.
Use Ctrl+G to enter the local command prompt and Ctrl+Q to disconnect.
Type control after approval to send keyboard and mouse input.
Use doctor --terminal in the viewing window to check graphics support.
Unconfirmed graphics modes fall back to an ANSI preview.
--browser accepts one viewer on 127.0.0.1:54110. Open the link within 120s. No audio.
On a local computer, --ssh runs the remote CLI and opens an SSH tunnel and browser.
For an existing SSH tunnel, forward the same port and open the printed URL.
Close the tab or press Ctrl+C to disconnect. Keep the one-time URL private.
";

#[tokio::main(worker_threads = 2)]
async fn main() -> ExitCode {
    nexdesk_session::NativeIceLog::install_if_unset();
    let args: Vec<_> = env::args().skip(1).collect();
    match args.as_slice() {
        [] => show_help(),
        [help] if help == "--help" || help == "-h" => show_help(),
        [doctor, flag] if doctor == "doctor" && flag == "--terminal" => {
            match nexdesk_cli::terminal_report() {
                Ok(report) => {
                    println!("{report}");
                    ExitCode::SUCCESS
                }
                Err(error) => {
                    eprintln!("Twinsill CLI: {error}");
                    ExitCode::FAILURE
                }
            }
        }
        [doctor] if doctor == "doctor" => {
            println!(
                "Twinsill CLI {} ({}-{})",
                env!("CARGO_PKG_VERSION"),
                env::consts::OS,
                env::consts::ARCH,
            );
            println!("Renderer: {}", renderer());
            println!("Terminal input: {}", io::stdin().is_terminal());
            ExitCode::SUCCESS
        }
        [command, id] if command == "check-id" => report(id.parse::<DeviceId>()),
        [command, ip, port] if command == "check-lan" => report(LanEndpoint::parse(ip, port)),
        [command, flags @ ..]
            if matches!(
                command.as_str(),
                "view"
                    | "shell"
                    | "bridge"
                    | "login"
                    | "whoami"
                    | "logout"
                    | "devices"
                    | "push"
                    | "pull"
            ) =>
        {
            let result = match Store::open() {
                Ok(store) => {
                    run(
                        &store,
                        command,
                        flags,
                        io::BufReader::new(io::stdin()),
                        &mut io::stdout(),
                    )
                    .await
                }
                Err(error) => Err(error.into()),
            };
            match result {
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
