//! The program `ng-edge`: `gateway` serves routes on sockets it is given, `resolve` answers
//! instances' lookups. Neither has a privilege; the agent gives them state as `local::ToEdge`,
//! `local::ToRelay` and `local::ToResolver`.
//!
//! ```text
//! ng-edge gateway --socket PATH [--relay PATH]     PATH: the agent's Unix socket, which it dials
//! ng-edge resolve --socket PATH
//! ```
#![forbid(unsafe_code)]

mod agent;
mod confine;
mod gateway;
mod resolve;

use std::path::Path;
use std::process::ExitCode;

/// A minute after 10,000 connections closed, the C library's allocator still held all they took,
/// 298 MiB. This one held 39 MiB, and took a quarter less for each while they were open.
#[global_allocator]
static MEMORY: tikv_jemallocator::Jemalloc = tikv_jemallocator::Jemalloc;

fn main() -> ExitCode {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let args: Vec<&str> = args.iter().map(String::as_str).collect();
    let ended = match args[..] {
        ["gateway", "--socket", path] => gateway::run(Path::new(path), None),
        // The relay too, on a connection of its own, until it is a process of its own.
        ["gateway", "--socket", path, "--relay", relay] => gateway::run(Path::new(path), Some(Path::new(relay))),
        ["resolve", "--socket", path] => resolve::run(Path::new(path)),
        _ => Err("usage: ng-edge gateway --socket PATH [--relay PATH], or ng-edge resolve --socket PATH".into()),
    };
    match ended {
        Ok(()) => ExitCode::SUCCESS,
        Err(e) => {
            eprintln!("ng-edge: {e}");
            ExitCode::FAILURE
        }
    }
}
