//! How a command ends when it does not end well: the words for a person, the same as data, and
//! the exit code.

use ng_apitypes::{Json, Map, Refused, Rejection};
use ng_author::{Position, Refusal, printable};
use ng_install::Stopped;
use serde_json::json;
use std::fmt;

pub const ERROR: u8 = 1;
pub const REFUSED: u8 = 2;
pub const OVER_SHARE: u8 = 3;
pub const NO_CONNECTION: u8 = 4;
/// An outcome failed or was superseded, a diagnosis is open, or a check did not hold.
pub const NOT_CONVERGED: u8 = 5;
/// The wait ended before every outcome was decided.
pub const UNDECIDED: u8 = 6;

/// A rejection with the places in the person's file that it is about.
#[derive(Debug)]
pub struct Placed {
    pub rejection: Rejection,
    pub at: Option<Position>,
    /// The declaring call, when `at` is an override.
    pub declared: Option<Position>,
}

#[derive(Debug)]
pub enum Fail {
    /// The command as typed, or something on this machine.
    Local(String),
    /// The tool refused the source file.
    Source(Vec<Refusal>),
    /// The control plane refused, with one error.
    Server {
        status: u16,
        refused: Refused,
    },
    /// The control plane refused objects.
    Rejected(Vec<Placed>),
    Connection(String),
    /// An install, a join or a removal of this machine.
    Stopped(Stopped),
}

impl Fail {
    pub fn usage(message: impl fmt::Display) -> Fail {
        Fail::Local(format!("nextgen: {message}"))
    }

    pub fn code(&self) -> u8 {
        match self {
            Fail::Local(_) => ERROR,
            Fail::Source(_) | Fail::Rejected(_) | Fail::Stopped(Stopped::Missing(_)) => REFUSED,
            Fail::Stopped(Stopped::Failed { .. }) => ERROR,
            Fail::Server { status: 429, .. } => OVER_SHARE,
            Fail::Server {
                status: 401 | 403 | 409 | 422,
                ..
            } => REFUSED,
            Fail::Server { .. } => ERROR,
            Fail::Connection(_) => NO_CONNECTION,
        }
    }

    /// Whether the same request may be answered in a while.
    pub fn is_for_now(&self) -> bool {
        match self {
            Fail::Connection(_) => true,
            Fail::Server { status, .. } => matches!(status, 429 | 503),
            Fail::Local(_) | Fail::Source(_) | Fail::Rejected(_) | Fail::Stopped(_) => false,
        }
    }

    pub fn json(&self) -> Map<String, Json> {
        let document = match self {
            Fail::Local(e) | Fail::Connection(e) => json!({ "error": e }),
            Fail::Stopped(Stopped::Missing(all)) => {
                let one = |m: &ng_install::Missing| json!({ "what": m.what, "fix": m.fix });
                json!({ "error": "the machine is not ready", "missing": all.iter().map(one).collect::<Vec<_>>() })
            }
            Fail::Stopped(Stopped::Failed { step, why, again }) => {
                json!({ "error": why, "step": step, "again": again })
            }
            Fail::Source(refusals) => {
                json!({ "error": "the source file is refused", "refusals": refusals })
            }
            Fail::Server { refused, .. } => json!({ "error": refused.error, "code": refused.code }),
            Fail::Rejected(all) => {
                let one = |p: &Placed| {
                    let mut rejection = json!(p.rejection);
                    rejection["at"] = json!(p.at);
                    rejection["declared"] = json!(p.declared);
                    rejection
                };
                json!({ "error": "the control plane refused the changeset", "rejections": all.iter().map(one).collect::<Vec<_>>() })
            }
        };
        match document {
            Json::Object(map) => map,
            Json::Null | Json::Bool(_) | Json::Number(_) | Json::String(_) | Json::Array(_) => {
                Map::new()
            }
        }
    }
}

impl fmt::Display for Fail {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Fail::Local(e) | Fail::Connection(e) => f.write_str(e),
            Fail::Stopped(Stopped::Missing(all)) => {
                for m in all {
                    writeln!(f, "missing: {}\n  next: {}", m.what, m.fix)?;
                }
                f.write_str("refused: nothing was changed")
            }
            Fail::Stopped(Stopped::Failed { step, why, again }) => {
                write!(f, "nextgen: {step}: {why}")?;
                if *again {
                    f.write_str("\nnext: the same command goes on from there")?;
                }
                Ok(())
            }
            Fail::Source(refusals) => {
                refusals.iter().try_for_each(|r| writeln!(f, "{r}"))?;
                f.write_str("refused: nothing was sent")
            }
            Fail::Server { refused, .. } => {
                // The server's text may have lines of its own.
                let lines: Vec<String> = refused.error.lines().map(printable).collect();
                f.write_str(&lines.join("\n"))
            }
            Fail::Rejected(all) => {
                for Placed {
                    rejection: r,
                    at,
                    declared,
                } in all
                {
                    let mut message = r.message.lines().map(printable);
                    let first = message.next().unwrap_or_default();
                    // Its words begin with the code and the object, but for a few that do not.
                    if first.starts_with("error[") {
                        writeln!(f, "{first}")?;
                    } else {
                        writeln!(
                            f,
                            "error[{}] {}: {first}",
                            printable(&r.code),
                            printable(&format!("{} {}", r.kind, r.object))
                        )?;
                    }
                    if let Some(at) = at {
                        writeln!(f, "{}", at.pointer())?;
                    }
                    if let Some(at) = declared {
                        writeln!(f, "  declared at {at}")?;
                    }
                    message.try_for_each(|line| writeln!(f, "  {line}"))?;
                }
                let n = all.len();
                write!(
                    f,
                    "refused: {n} problem{}; nothing was written",
                    if n == 1 { "" } else { "s" }
                )
            }
        }
    }
}
