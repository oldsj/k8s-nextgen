//! The program `ng-agent`, a node's agent (ADR 0032): makes the node match its assignment set. It
//! runs as root, listens on no network port, and has no async runtime: one thread owns the link,
//! one worker each instance, and `poll` watches file descriptors. B1 fills it.
#![forbid(unsafe_code)]

// Linked before anything here names them, so that the gate reads this program's real tree.
use ng_crypto as _;
use ng_model as _;
use ng_nodenet as _;
use ng_nodeproto as _;
use ng_sandbox as _;
use ng_volume as _;
use rustix as _;

fn main() -> std::process::ExitCode {
    eprintln!("ng-agent: declared, not built (P0525)");
    std::process::ExitCode::FAILURE
}
