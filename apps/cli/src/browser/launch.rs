use std::{
    env,
    io::{self, Read, Write},
    process::{Command, Stdio},
};

use nexdesk_core::TransportPreference;

use super::PORT;
use crate::{Result, args::Options};

const MARKER: &str = "Open: ";

fn over_ssh() -> bool {
    env::var_os("SSH_CONNECTION").is_some() || env::var_os("SSH_TTY").is_some()
}

fn open_local(url: &str) {
    if over_ssh()
        || (cfg!(target_os = "linux")
            && env::var_os("DISPLAY").is_none()
            && env::var_os("WAYLAND_DISPLAY").is_none())
    {
        return;
    }
    #[cfg(windows)]
    let mut command = {
        let mut command = Command::new("rundll32.exe");
        command.arg("url.dll,FileProtocolHandler");
        command
    };
    #[cfg(target_os = "macos")]
    let mut command = Command::new("open");
    #[cfg(not(any(windows, target_os = "macos")))]
    let mut command = Command::new("xdg-open");
    if let Ok(mut child) = command
        .arg(url)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
    {
        std::thread::spawn(move || {
            let _ = child.wait();
        });
    }
}

pub(super) fn announce(url: &str, host: &str, output: &mut dyn Write) -> io::Result<()> {
    if over_ssh() {
        writeln!(
            output,
            "SSH: forward {host} to {host} on your computer if not already forwarded."
        )?;
    }
    writeln!(
        output,
        "Private single-use link. Open within 120 seconds. Ctrl+C disconnects."
    )?;
    writeln!(output, "{MARKER}{url}")?;
    output.flush()?;
    open_local(url);
    Ok(())
}

// OpenSSH runs its remote command via the remote login shell. Only forward
// parsed view options, quoting even a device alias containing shell syntax.
fn remote_command(options: &Options<'_>, port: u16) -> String {
    let quote = |text: &str| format!("'{}'", text.replace('\'', "'\\''"));
    let mut cmd = format!("twinsill-cli view --browser --browser-port {port}");
    if options.input {
        cmd.push_str(" --control");
    }
    if let Some(origin) = options.server {
        cmd.push_str(&format!(" --server {}", quote(origin)));
    }
    if let Some(pin) = options.pin {
        cmd.push_str(&format!(" --pin {pin}"));
    }
    if let Some(engine) = options.engine {
        cmd.push_str(match engine {
            TransportPreference::WebRtc => " --engine webrtc",
            TransportPreference::NativeUdp => " --engine native",
        });
    }
    format!("{cmd} -- {}", quote(options.target))
}

// Never dispatch an arbitrary URL or shell command supplied by a remote PTY.
fn local_url(line: &[u8], port: u16) -> Option<&str> {
    let url = std::str::from_utf8(line).ok()?.strip_prefix(MARKER)?;
    let token = url.strip_prefix(&format!("http://127.0.0.1:{port}/#"))?;
    (token.len() == 43
        && token
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_'))
    .then_some(url)
}

pub(crate) fn via_ssh(host: &str, options: &Options<'_>, out: &mut dyn Write) -> Result<()> {
    let port = options.browser_port.unwrap_or(PORT);
    let address = format!("127.0.0.1:{port}");
    let mut child = Command::new("ssh")
        .args(["-t", "-o", "ExitOnForwardFailure=yes", "-L"])
        .arg(format!("{address}:{address}"))
        .arg(host)
        .arg(remote_command(options, port))
        .stdout(Stdio::piped())
        .spawn()?;
    let mut stdout = child.stdout.take().expect("piped ssh stdout");
    let mut line = Vec::new();
    let mut opened = false;
    let mut buf = [0; 2048];
    let relay = (|| -> io::Result<()> {
        loop {
            let n = stdout.read(&mut buf)?;
            if n == 0 {
                return Ok(());
            }
            // Prompts may not end in a newline. Leave passwords and trust
            // decisions on the interactive SSH terminal.
            out.write_all(&buf[..n])?;
            out.flush()?;
            if !opened {
                for &byte in &buf[..n] {
                    if matches!(byte, b'\r' | b'\n') {
                        if let Some(url) = local_url(&line, port) {
                            open_local(url);
                            opened = true;
                        }
                        line.clear();
                    } else if line.len() < 256 {
                        line.push(byte);
                    }
                }
            }
        }
    })();
    if relay.is_err() {
        let _ = child.kill();
    }
    let status = child.wait()?;
    relay?;
    if !status.success() {
        return Err(io::Error::other(
            "SSH session failed. Check forwarding, port and remote CLI version.",
        )
        .into());
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::args::parse;

    #[test]
    fn ssh_only_opens_the_expected_loopback_link() {
        let url = format!("http://127.0.0.1:54110/#{}", "a".repeat(43));
        let line = format!("{MARKER}{url}");
        assert_eq!(local_url(line.as_bytes(), PORT), Some(url.as_str()));
        for wrong in [
            line.replace("127.0.0.1", "outside.example"),
            line.replace("54110", "54111"),
            format!("{line}&other"),
            line.replace('#', "?ticket="),
            line.replace("http:", "file:"),
        ] {
            assert_eq!(local_url(wrong.as_bytes(), PORT), None);
        }
    }

    #[test]
    fn remote_command_quotes_aliases_and_never_recurses() {
        let args = [
            "--browser",
            "--ssh",
            "alice@server",
            "--control",
            "--",
            "Jane's PC",
        ]
        .map(String::from);
        let options = parse("view", &args).unwrap();
        assert_eq!(
            remote_command(&options, PORT),
            r"twinsill-cli view --browser --browser-port 54110 --control -- 'Jane'\''s PC'"
        );
    }
}
