//! The program `nextgen`, the command line. B3 fills it.
#![forbid(unsafe_code)]

// Linked before anything here names them, so that the gate reads this program's real tree.
use ng_apitypes as _;
use ng_author as _;
use ng_crypto as _;
use ng_install as _;

fn main() -> std::process::ExitCode {
    eprintln!("nextgen: declared, not built (P0525)");
    std::process::ExitCode::FAILURE
}
