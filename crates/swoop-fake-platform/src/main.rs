//! `swoop-replay`: replays synthetic traces against the portable engine and
//! prints each decision. Offline, deterministic and free of native dependencies.
//!
//! Usage: `swoop-replay [--quiet] <trace>...`
// A command-line tool: its output is the report.
#![allow(clippy::print_stdout, clippy::print_stderr)]

use std::process::ExitCode;

fn main() -> ExitCode {
    let mut quiet = false;
    let mut paths = Vec::new();
    for argument in std::env::args().skip(1) {
        match argument.as_str() {
            "--quiet" | "-q" => quiet = true,
            "--help" | "-h" => {
                println!("usage: swoop-replay [--quiet] <trace>...");
                return ExitCode::SUCCESS;
            }
            _ => paths.push(argument),
        }
    }
    if paths.is_empty() {
        eprintln!("usage: swoop-replay [--quiet] <trace>...");
        return ExitCode::from(2);
    }
    let mut failed = false;
    for path in &paths {
        let source = match std::fs::read_to_string(path) {
            Ok(source) => source,
            Err(error) => {
                eprintln!("{path}: {error}");
                failed = true;
                continue;
            }
        };
        match swoop_fake_platform::trace::replay(&source) {
            Ok(report) => {
                if !quiet {
                    println!("== {path}");
                    for line in &report.log {
                        println!("{line}");
                    }
                }
                println!("PASS {path} ({} checks)", report.checks);
            }
            Err(error) => {
                eprintln!("FAIL {path}: {error}");
                failed = true;
            }
        }
    }
    if failed {
        ExitCode::FAILURE
    } else {
        ExitCode::SUCCESS
    }
}
