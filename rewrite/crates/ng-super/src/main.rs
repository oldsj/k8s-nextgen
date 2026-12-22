//! The program `ng-super`: starts one execution, keeps its output and writes how it ended. It runs
//! as root, one an execution, outlives the agent, and reads nothing an instance wrote but its
//! output's bytes. B1 fills it.
#![forbid(unsafe_code)]

// Linked before anything here names them, so that the gate reads this program's real tree.
use rustix as _;

fn main() -> std::process::ExitCode {
    eprintln!("ng-super: declared, not built (P0525)");
    std::process::ExitCode::FAILURE
}
