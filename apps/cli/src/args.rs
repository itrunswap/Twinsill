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
    pub input: bool,
    pub audio: bool,
    pub account: bool,
    pub require_ai: bool,
    pub transfer: Option<Transfer>,
}

pub fn parse<'a>(command: &str, args: &'a [String]) -> Result<Options<'a>> {
    let mut options = Options::default();
    let mut engine_set = false;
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
            "--render" if command == "view" && options.backend.is_none() => {
                options.backend = Some(
                    tokens
                        .next()
                        .ok_or_else(|| invalid("missing renderer"))?
                        .parse()?,
                );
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
    if options.target.trim().is_empty() {
        return Err(invalid("missing device ID or name").into());
    }
    Ok(options)
}
