#![forbid(unsafe_code)]

use std::process::ExitCode;

fn main() -> ExitCode {
    let args = std::env::args_os().skip(1).collect::<Vec<_>>();
    if args.len() == 1 && args[0] == "--version" {
        println!("Twinsill service diagnostics {}", env!("CARGO_PKG_VERSION"));
        return ExitCode::SUCCESS;
    }
    if !cfg!(windows) {
        eprintln!("Windows service status is not supported on this platform.");
        return ExitCode::FAILURE;
    }
    if args.len() != 1 || args[0] != "status" {
        eprintln!("Usage: twinsill-service status (read-only)");
        return ExitCode::FAILURE;
    }
    let status = nexdesk_service::status();
    println!("{}", status.as_str());
    match status {
        nexdesk_service::Status::Denied | nexdesk_service::Status::Unavailable => ExitCode::FAILURE,
        _ => ExitCode::SUCCESS,
    }
}
