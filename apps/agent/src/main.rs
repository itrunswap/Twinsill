#![deny(unsafe_code)]

mod collaboration;
mod desktop_host;
mod desktop_session;
mod directory_host;
mod file_service;
mod privacy;
mod quick_files;
mod receivers;
mod resolution;
mod server;
mod shell;

use std::{
    env,
    io::{self, BufRead},
    net::SocketAddr,
    path::PathBuf,
    process::ExitCode,
    time::{Duration, Instant},
};

use nexdesk_core::{DEFAULT_LAN_PORT, LanEndpoint, local_listener_ip};
use nexdesk_media::{CaptureKind, CaptureTarget, Codec, MediaConfig, capture_sources};
use nexdesk_session::{
    connect,
    pairing::{AccessCode, HostIdentity},
};

const USAGE: &str = "Twinsill agent

  twinsill-agent serve [--listen IP:PORT] [--codec h264|vp8|hevc|av1] [--fps 1..60]
                      [--screen ID | --window ID | --picker] [--browser] [--tone]
                      [--mf-h264 (Windows only)]
  twinsill-agent sources screen|window
  twinsill-agent permissions status|recording|accessibility (macOS only)
  twinsill-agent probe IP PORT [--pin HOST_IDENTITY]
  twinsill-agent host --listen IP:PORT [--screen ID | --window ID | --picker]
                     [--share-root ABSOLUTE_DIRECTORY] [--directory HTTPS_ORIGIN] [--allow-shell]

The server defaults to a synthetic test source on loopback. A screen, window
or system picker must be selected explicitly for live capture.
The probe reads one six-character code from stdin.
";

#[cfg(any(target_os = "macos", test))]
fn needs_appkit(mut args: impl Iterator<Item = std::ffi::OsString>) -> bool {
    use std::ffi::OsStr;

    match args.next().as_deref().and_then(OsStr::to_str) {
        // The desktop polls status with a fresh process. Creating an
        // NSApplication here would briefly register each probe in the Dock.
        Some("permissions") => matches!(
            args.next().as_deref().and_then(OsStr::to_str),
            None | Some("recording" | "accessibility")
        ),
        Some("sources") => true,
        Some("host" | "serve") => args.any(|arg| {
            matches!(
                arg.to_str(),
                Some("--managed" | "--screen" | "--window" | "--picker")
            )
        }),
        _ => false,
    }
}

#[cfg(target_os = "macos")]
fn main() -> ExitCode {
    if !needs_appkit(env::args_os().skip(1)) {
        return run_cli();
    }
    // Establish the helper's AppKit identity on the main thread before Tokio
    // or capture discovery can touch AppKit.
    nexdesk_platform::prepare_agent_app();
    let worker = std::thread::spawn(|| {
        let result = std::panic::catch_unwind(run_cli).unwrap_or(ExitCode::FAILURE);
        nexdesk_platform::stop_agent_loop();
        result
    });
    nexdesk_platform::run_agent_loop();
    worker.join().unwrap_or(ExitCode::FAILURE)
}

#[cfg(not(target_os = "macos"))]
fn main() -> ExitCode {
    run_cli()
}

#[tokio::main]
async fn run_cli() -> ExitCode {
    nexdesk_session::NativeIceLog::install_if_unset();
    let args = env::args().skip(1).collect::<Vec<_>>();
    if args.as_slice() == ["privacy-audio"] {
        return if nexdesk_platform::run_mute_helper() {
            ExitCode::SUCCESS
        } else {
            ExitCode::FAILURE
        };
    }
    if args.as_slice() == ["--version"] {
        println!("Twinsill agent {}", env!("CARGO_PKG_VERSION"));
        return ExitCode::SUCCESS;
    }
    if let Err(error) = run(&args).await {
        if matches!(args.as_slice(), [command, options @ ..] if command == "host" && options.iter().any(|arg| arg == "--managed"))
        {
            use nexdesk_store::StoreError;
            let code = match error.downcast_ref::<StoreError>() {
                Some(StoreError::Credentials(_)) => "credential_store",
                Some(StoreError::CredentialLock(_)) => "credential_lock",
                Some(StoreError::DataDirectory | StoreError::Database(_)) => "storage",
                Some(StoreError::Invalid | StoreError::Pairing(_)) => "credential_data",
                _ => "receiver_start",
            };
            desktop_host::report(serde_json::json!({"event":"receiver_error", "code":code}));
        } else {
            eprintln!("Twinsill agent: {error}");
        }
        desktop_host::events::drain().await;
        return ExitCode::FAILURE;
    }
    desktop_host::events::drain().await;
    ExitCode::SUCCESS
}

// Keep passive inspection independent from both interactive prompts. Use
// these same checks inside the running receiver, whose TCC state may differ
// from that of a helper launched after a grant.
#[cfg(target_os = "macos")]
fn mac_permission_status() -> serde_json::Value {
    let recording = nexdesk_platform::screen_recording_allowed();
    let accessibility = nexdesk_platform::accessibility_allowed();
    serde_json::json!({
        "recording": recording,
        "accessibility": accessibility,
        "available": recording && accessibility,
    })
}

async fn run(args: &[String]) -> Result<(), Box<dyn std::error::Error>> {
    #[cfg(windows)]
    if matches!(args, [command, ..] if command == "host" || command == "serve")
        && !shell::user_session()
    {
        return Err(invalid("receiver requires a signed-in user session").into());
    }
    nexdesk_platform::initialize();
    match args {
        [command, options @ ..] if command == "serve" => {
            let options = serve_options(options, false)?;
            server::run(options).await?;
        }
        [command, options @ ..] if command == "host" => {
            let options = serve_options(options, true)?;
            tokio::task::spawn_blocking(nexdesk_files::cleanup_stale_transfers);
            #[cfg(target_os = "windows")]
            if options.managed {
                nexdesk_platform::prepare_managed_receiver();
            }
            server::run(options).await?;
        }
        [command, kind] if command == "sources" => {
            let kind = match kind.as_str() {
                "screen" => CaptureKind::Screen,
                "window" => CaptureKind::Window,
                _ => return Err(invalid("expected screen or window").into()),
            };
            // A known recording denial is an authoritative empty list. Keep
            // discovery errors distinguishable so a slow probe is not treated
            // as a revoked grant by the desktop.
            #[cfg(target_os = "macos")]
            if kind == CaptureKind::Screen && !nexdesk_platform::screen_recording_allowed() {
                // Preserve the CLI's JSON list on stdout for older clients.
                eprintln!("screen_recording_denied");
                println!("[]");
                return Ok(());
            }
            let sources = tokio::task::spawn_blocking(move || capture_sources(kind)).await??;
            println!("{}", serde_json::to_string(&sources)?);
        }
        #[cfg(target_os = "macos")]
        [command, action] if command == "permissions" => {
            match action.as_str() {
                "status" => {}
                "recording" => {
                    nexdesk_platform::request_screen_recording();
                }
                "accessibility" => {
                    nexdesk_platform::request_accessibility();
                }
                _ => return Err(invalid("expected status, recording or accessibility").into()),
            }
            println!("{}", mac_permission_status());
        }
        [command] if command == "permissions" => {
            println!(
                "{}",
                serde_json::json!({"available": nexdesk_platform::request_permissions()})
            );
        }
        [command, ip, port, options @ ..] if command == "probe" => {
            let target = LanEndpoint::parse(ip, port)?;
            let pin = match options {
                [] => None,
                [flag, pin] if flag == "--pin" => Some(pin.parse::<HostIdentity>()?),
                _ => return Err(invalid("expected --pin HOST_IDENTITY").into()),
            };
            let code = tokio::task::spawn_blocking(read_probe_code)
                .await
                .map_err(|_| invalid("could not read the pairing code"))??;
            run_probe(target.socket_addr(), code, pin).await?;
        }
        [] => print!("{USAGE}"),
        [help] if help == "--help" || help == "-h" => print!("{USAGE}"),
        _ => return Err(invalid(USAGE).into()),
    }
    Ok(())
}

fn read_probe_code() -> Result<AccessCode, io::Error> {
    let mut line = [0; 8];
    let mut stdin = io::stdin().lock();
    let mut length = 0;
    while length < line.len() {
        let input = stdin.fill_buf()?;
        if input.is_empty() {
            break;
        }
        let byte = input[0];
        stdin.consume(1);
        if byte == b'\n' {
            break;
        }
        line[length] = byte;
        length += 1;
    }
    let code = line[..length]
        .strip_suffix(b"\r")
        .unwrap_or(&line[..length]);
    AccessCode::parse(code).map_err(|_| invalid("enter a six-character pairing code"))
}

async fn run_probe(
    address: SocketAddr,
    code: AccessCode,
    pin: Option<HostIdentity>,
) -> Result<(), Box<dyn std::error::Error>> {
    let started = Instant::now();
    let mut connection = connect(address, code, pin).await?;
    let mut frames = 0;
    let mut first_frame_ms = None;
    let mut size = None;
    let deadline = tokio::time::Instant::now() + Duration::from_secs(12);
    while frames < 45 {
        match tokio::time::timeout_at(deadline, connection.view.next_frame()).await {
            Ok(Ok(Some(frame))) => {
                first_frame_ms.get_or_insert_with(|| started.elapsed().as_millis());
                size = Some((frame.width, frame.height));
                frames += 1;
            }
            Ok(Err(error)) => return Err(error.into()),
            _ => break,
        }
    }
    if frames < 45 {
        return Err(
            invalid("the probe did not receive 45 video frames before the deadline").into(),
        );
    }
    let stats = connection.view.stats().await?;
    println!(
        "{}",
        serde_json::json!({
            "identity": connection.identity.to_string(),
            "frames": frames,
            "size": size,
            "first_frame_ms": first_frame_ms,
            "elapsed_ms": started.elapsed().as_millis(),
            "media": stats,
        })
    );
    Ok(())
}

fn serve_options(args: &[String], desktop: bool) -> Result<server::Options, io::Error> {
    let mut options = server::Options {
        listen: SocketAddr::from(([127, 0, 0, 1], DEFAULT_LAN_PORT)),
        browser: false,
        desktop,
        volatile: false,
        managed: false,
        share_root: None,
        directory: None,
        allow_shell: false,
        media: MediaConfig {
            capture: CaptureTarget::Pattern,
            codec: Codec::H264,
            fps: 30,
            audio_probe: false,
            #[cfg(target_os = "windows")]
            prefer_mf_h264: false,
        },
    };
    let mut args = args.iter().map(String::as_str);
    while let Some(flag) = args.next() {
        match flag {
            "--listen" => {
                options.listen = args
                    .next()
                    .and_then(|address| address.parse().ok())
                    .ok_or_else(|| invalid("enter a literal IP and port after --listen"))?;
            }
            "--browser" => options.browser = true,
            "--volatile" if desktop => options.volatile = true,
            "--managed" if desktop => options.managed = true,
            "--service" => return Err(invalid("system service hosting is unsupported")),
            "--allow-shell" if desktop => options.allow_shell = true,
            "--directory" if desktop => {
                options.directory = Some(
                    args.next()
                        .and_then(|value| value.parse().ok())
                        .ok_or_else(|| invalid("enter an HTTPS directory origin"))?,
                );
            }
            "--share-root" if desktop => {
                let path = PathBuf::from(
                    args.next()
                        .ok_or_else(|| invalid("choose a local shared directory"))?,
                );
                if !path.is_absolute() {
                    return Err(invalid("the shared directory must be absolute"));
                }
                options.share_root = Some(path);
            }
            "--tone" => options.media.audio_probe = true,
            #[cfg(target_os = "windows")]
            "--mf-h264" => options.media.prefer_mf_h264 = true,
            "--codec" => {
                options.media.codec = match args.next() {
                    Some("h264") => Codec::H264,
                    Some("vp8") => Codec::Vp8,
                    Some("hevc") => Codec::Hevc,
                    Some("av1") => Codec::Av1,
                    _ => return Err(invalid("choose h264, vp8, hevc or av1")),
                };
            }
            "--fps" => {
                options.media.fps = args
                    .next()
                    .and_then(|value| value.parse().ok())
                    .filter(|fps| (1..=60).contains(fps))
                    .ok_or_else(|| invalid("choose a frame rate from 1 to 60"))?;
            }
            "--screen" | "--window" => {
                let id = args
                    .next()
                    .and_then(|value| value.parse().ok())
                    .ok_or_else(|| invalid("choose a capture source ID"))?;
                let kind = if flag == "--screen" {
                    CaptureKind::Screen
                } else {
                    CaptureKind::Window
                };
                set_capture(&mut options.media, CaptureTarget::Source { kind, id })?;
            }
            #[cfg(any(target_os = "macos", target_os = "linux"))]
            "--picker" => set_capture(&mut options.media, CaptureTarget::SystemPicker)?,
            _ => return Err(invalid("unrecognized serve option")),
        }
    }
    if desktop && options.browser {
        return Err(invalid(
            "the desktop host requires native consent on each connection",
        ));
    }
    if options.allow_shell && options.directory.is_none() {
        return Err(invalid(
            "--allow-shell requires an explicit device directory",
        ));
    }
    #[cfg(target_os = "windows")]
    if options.media.prefer_mf_h264 && options.media.codec != Codec::H264 {
        return Err(invalid("--mf-h264 requires the H.264 codec"));
    }
    let ip = options.listen.ip().to_canonical();
    if !local_listener_ip(ip) || (options.browser && !ip.is_loopback()) {
        return Err(invalid(
            "M1 accepts loopback or private LAN listeners; the browser preview requires loopback",
        ));
    }
    Ok(options)
}

fn set_capture(config: &mut MediaConfig, capture: CaptureTarget) -> Result<(), io::Error> {
    if config.capture != CaptureTarget::Pattern {
        return Err(invalid("choose one capture source"));
    }
    config.capture = capture;
    Ok(())
}

fn invalid(message: &str) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidInput, message)
}

#[cfg(test)]
mod tests {
    #[test]
    fn service_hosting_cannot_fall_back_to_the_user_profile() {
        for args in [
            vec!["--service".into()],
            vec!["--managed".into(), "--service".into()],
        ] {
            assert!(super::serve_options(&args, true).is_err());
        }
        assert!(super::serve_options(&["--managed".into()], true).is_ok());
    }

    #[test]
    fn macos_appkit_is_reserved_for_prompts_and_capture() {
        for (command, expected) in [
            ("permissions status", false),
            ("--version", false),
            ("--help", false),
            ("probe 127.0.0.1 53980", false),
            ("serve --tone", false),
            ("permissions", true),
            ("permissions recording", true),
            ("permissions accessibility", true),
            ("sources screen", true),
            ("sources window", true),
            ("host --managed", true),
            ("host --screen 1", true),
            ("serve --window 1", true),
            ("host --picker", true),
        ] {
            let args = command.split_whitespace().map(std::ffi::OsString::from);
            assert_eq!(super::needs_appkit(args), expected, "{command}");
        }
    }
}
