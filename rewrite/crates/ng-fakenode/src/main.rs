//! A node with no machine under it, for tests of the control plane. Never in the bundle. B1 fills it.
#![forbid(unsafe_code)]

// Linked before anything here names them, so that the gate reads this program's real tree.
use ng_crypto as _;
use ng_model as _;
use ng_nodeproto as _;

fn main() -> std::process::ExitCode {
    eprintln!("ng-fakenode: declared, not built (P0525)");
    std::process::ExitCode::FAILURE
}
