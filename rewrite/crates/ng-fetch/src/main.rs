//! The program `ng-fetch`, everything that reads a registry's or an image author's bytes: `pull` has
//! the network and writes blobs, `build` has none and makes one image file. It has no privilege,
//! takes one `local::ToFetch` and answers one `local::FromFetch`. B2 fills it.
#![forbid(unsafe_code)]

// Linked before anything here names them, so that the gate reads this program's real tree.
use ng_crypto as _;
use ng_model as _;
use ng_nodeproto as _;

fn main() -> std::process::ExitCode {
    eprintln!("ng-fetch: declared, not built (P0525)");
    std::process::ExitCode::FAILURE
}
