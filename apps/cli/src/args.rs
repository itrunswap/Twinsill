use nexdesk_core::TransportPreference;
use nexdesk_session::pairing::HostIdentity;

use crate::{Result, engine, files::Transfer, invalid, render::Backend};

#[derive(Default)]
pub struct Options<'a> {
    pub server: Option<&'a str>,
    pub target: &'a str,
    pub pin: Option<HostIdentity>,
    pub engine: Option<TransportPreference>,
    pub backend: Option<Backend>,
    pub browser: bool,
    pub browser_port: Option<u16>,
    pub ssh: Option<&'a str>,
    pub input: bool,
    pub audio: bool,
    pub account: bool,
    pub require_ai: bool,
    pub transfer: Option<Transfer>,
}

pub fn parse<'a>(command: &str, args: &'a [String]) -> Result<Options<'a>> {
    let mut options = Options::default();
    let mut engine_set = false;
    let mut render_set = false;
    let mut positional = Vec::new();
    let mut tokens = args.iter().map(String::as_str);
    while let Some(arg) = tokens.next() {
        match arg {
            "--server" if options.server.is_none() => {
                options.server = Some(tokens.next().ok_or_else(|| invalid("missing directory"))?);
            }
            "--engine" if !engine_set => {
                options.engine = engine(
                    tokens
                        .next()
                        .ok_or_else(|| invalid("missing transport engine"))?,
                )?;
                engine_set = true;
            }
            "--pin" if options.pin.is_none() && command != "bridge" => {
                options.pin = Some(
                    tokens
                        .next()
                        .ok_or_else(|| invalid("missing fingerprint"))?
                        .parse()?,
                );
            }
            "--control" if matches!(command, "view" | "bridge") => options.input = true,
            "--audio" if command == "view" => options.audio = true,
            "--browser" if command == "view" && !options.browser => options.browser = true,
            "--browser-port" if command == "view" && options.browser_port.is_none() => {
                options.browser_port = Some(
                    tokens
                        .next()
                        .and_then(|s| s.parse::<u16>().ok())
                        .filter(|p| *p >= 1024)
                        .ok_or_else(|| invalid("expected --browser-port 1024..65535"))?,
                );
            }
            "--ssh" if command == "view" && options.ssh.is_none() => {
                options.ssh = Some(
                    tokens
                        .next()
                        .filter(|host| {
                            !host.is_empty()
                                && !host.starts_with('-')
                                && host
                                    .bytes()
                                    .all(|c| c.is_ascii_alphanumeric() || b"@_.:-".contains(&c))
                        })
                        .ok_or_else(|| {
                            invalid("expected --ssh [user@]host or an SSH config alias")
                        })?,
                );
            }
            "--render" if command == "view" && !render_set => {
                let value = tokens.next().ok_or_else(|| invalid("missing renderer"))?;
                // Auto needs the actual TTY replies, including over SSH.
                options.backend = (value != "auto").then(|| value.parse()).transpose()?;
                render_set = true;
            }
            "--account" if command == "bridge" => options.account = true,
            "--require-ai" if command == "bridge" => options.require_ai = true,
            "--" => {
                positional.extend(tokens);
                break;
            }
            s if !s.starts_with('-') => positional.push(s),
            _ => return Err(invalid("unsupported option").into()),
        }
    }
    options.target = match (command, positional.as_slice()) {
        ("push" | "pull", [left, right]) => {
            let (target, transfer) = Transfer::parse(command, left, right)?;
            options.transfer = Some(transfer);
            target
        }
        ("push" | "pull", _) => {
            return Err(invalid("supply a local path and TARGET:REMOTE_PATH").into());
        }
        (_, [target]) => target,
        (_, [server, target]) if options.server.is_none() => {
            options.server = Some(server);
            target
        }
        _ => {
            return Err(
                invalid("expected DIRECTORY DEVICE_ID or TARGET [--server DIRECTORY]").into(),
            );
        }
    };
    if options.browser && (render_set || options.audio) {
        return Err(invalid("--browser cannot be combined with --render or --audio").into());
    }
    if !options.browser && (options.ssh.is_some() || options.browser_port.is_some()) {
        return Err(invalid("--ssh and --browser-port require view --browser").into());
    }
    if options.target.trim().is_empty() {
        return Err(invalid("missing device ID or name").into());
    }
    Ok(options)
}
