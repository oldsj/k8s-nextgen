//! The program `ng-edge`: `gateway` serves routes on sockets it is given, `resolve` answers
//! instances' lookups. Neither has a privilege; the agent gives them state as `local::ToEdge`.
//! B4 fills the gateway, B6 the resolver.
#![forbid(unsafe_code)]

// Linked before anything here names them, so that the gate reads this program's real tree.
use ng_crypto as _;
use ng_model as _;
use ng_nodeproto as _;

fn main() -> std::process::ExitCode {
    eprintln!("ng-edge: declared, not built (P0525)");
    std::process::ExitCode::FAILURE
}
