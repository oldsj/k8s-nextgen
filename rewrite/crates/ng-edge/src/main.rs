//! The program `ng-edge`: `gateway` serves routes on sockets it is given, `resolve` answers
//! instances' lookups. Neither has a privilege; the agent gives them state as `local::ToEdge`.
//!
//! ```text
//! ng-edge gateway --socket PATH     PATH: the agent's Unix socket, which it dials
//! ```
//!
//! B6 fills the resolver.
#![forbid(unsafe_code)]

mod confine;
mod gateway;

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
        ["gateway", "--socket", path] => gateway::run(Path::new(path)),
        ["resolve", ..] => Err("resolve: declared, not built (P0525)".into()),
        _ => Err("usage: ng-edge gateway --socket PATH".into()),
    };
    match ended {
        Ok(()) => ExitCode::SUCCESS,
        Err(e) => {
            eprintln!("ng-edge: {e}");
            ExitCode::FAILURE
        }
    }
}
