//! What a person reads: views, explain, problems, what-if. A reason becomes words here and nowhere
//! else (ADR 0017).
//!
//! Each function takes the caller's token and the request's query, and gives a reply with what this
//! caller may see. All but [`Views::controllers`] answer "declared, not built" (P0525) until B7.
#![forbid(unsafe_code)]

use ng_apitypes::{ControllerNow, Controllers, Index, Stopped};
use ng_authz::{Reads, Reply, refusal};
use ng_control::{Control, Standing};
use ng_kinds::Runs;
use std::collections::HashMap;

type Query = HashMap<String, String>;

fn not_built() -> Reply {
    refusal(501, "P0525", "declared, not built: this release has the route and no answer for it")
}

/// What the runtime holds in memory, for the answers that rest on it. Cheap to clone.
#[derive(Clone)]
pub struct Views(Control);

impl Views {
    pub fn new(control: Control) -> Views {
        Views(control)
    }

    /// The controllers and what each has done. The caller is known to be a root admin.
    pub async fn controllers(&self) -> Reply {
        let one = |s: Standing| ControllerNow {
            name: s.name,
            runs: match s.runs {
                Runs::Runtime => "runtime",
                Runs::Timed => "timed",
                Runs::Session => "session",
            }
            .to_owned(),
            built: s.built,
            asked: s.asked,
            written: s.written,
            refused: s.refused,
            missed: s.missed,
            waiting: s.waiting,
            held: s.held,
        };
        let answer = match self.0.standing().await {
            Ok(s) => {
                let index = |n: u64| Index { generation: s.generation.0, n };
                let stopped = s.stopped.as_ref().map(|x| Stopped { at: x.at.map(|at| index(at.0)), for_ms: x.for_ms, error: x.error.clone() });
                let (index, controllers) = (index(s.index.0), s.controllers.into_iter().map(one).collect());
                serde_json::to_value(Controllers { index, controllers, left_out: s.left_out, audits: s.audits, stopped })
            }
            Err(e) => return refusal(500, "S0500", &e),
        };
        answer.map_or_else(|e| refusal(500, "S0500", &e.to_string()), |json| (200, json))
    }
}

/// One object: what became of it, what of it runs, and what each controller says of it now.
#[expect(clippy::unused_async, reason = "it reads the store once it is built")]
pub async fn explain(_reads: &Reads, _token: &str, _query: &Query) -> Reply {
    not_built()
}

/// Every open diagnosis of a tenant and of those below it, each with what it comes from.
#[expect(clippy::unused_async, reason = "it reads the store once it is built")]
pub async fn problems(_reads: &Reads, _token: &str, _query: &Query) -> Reply {
    not_built()
}

/// What would come of a node's loss. Nothing is written.
#[expect(clippy::unused_async, reason = "it reads the store once it is built")]
pub async fn what_if(_reads: &Reads, _token: &str, _query: &Query) -> Reply {
    not_built()
}

/// A workload's whole state on one page.
#[expect(clippy::unused_async, reason = "it reads the store once it is built")]
pub async fn view(_reads: &Reads, _token: &str, _query: &Query) -> Reply {
    not_built()
}
