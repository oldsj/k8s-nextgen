//! What a person reads: views, explain, problems, what-if. A reason becomes words here and nowhere
//! else (ADR 0017).
//!
//! Each function takes the caller's token and the request's query, and gives a reply with what this
//! caller may see. This is the seam: each answers "declared, not built" (P0525) until B7.
#![forbid(unsafe_code)]

use ng_authz::{Reads, Reply, refusal};
use std::collections::HashMap;

type Query = HashMap<String, String>;

fn not_built() -> Reply {
    refusal(501, "P0525", "declared, not built: this release has the route and no answer for it")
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
