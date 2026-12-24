//! Actors, tokens, grants, and every read a request may make of a tenant.
//!
//! A request reaches the store's reads only through this crate. `Reads` is made from a store and
//! the server's credentials by its one generic constructor. A route gives it the request's
//! bearer token and names the read; the token is checked against those credentials, never an
//! actor the caller made, and each read takes a `ReadProof`, made here from the actor the token
//! is after testing its reach at the read point. The proof is private to this crate, so no
//! route holds one, keeps one or makes one. No public item returns a reader. A read the actor
//! may not make gets the same reply as a read of something that does not exist, made in one
//! place, `hidden`.
//!
//! What a person asks of the controllers (`ng-view`) is judged here too (`Reads::ask`): the answer
//! is made elsewhere, from what `Asker` says of who asks, and in the turn that it holds.
//!
//! The catalog (tenant paths, kinds up the tenant tree, an object as the API shows it) is here
//! too, because both the reads and admission need it; admission calls it with its own reader,
//! and asks `Sight` before it names another tenant's object in an answer.
#![forbid(unsafe_code)]

mod answer;
mod catalog;
mod creds;
mod erase;
mod fair;
mod proof;
mod reads;
mod time;

pub use answer::{Answer, Cut, Pieces};
pub use catalog::{Catalog, MAX_TENANT_DEPTH, ended, ix, parse_index, rev_text};
pub use creds::{Agent, Auth, Line, Standing, USUAL_END, add_token, list_tokens, remove_hash, remove_token};
pub use fair::{Figures, OverShare, Place, Queue, Turn};
pub use proof::{Actor, Sight, grant_name, may_approve, no_write};
pub use reads::{About, Asker, ENDS_SIGN_IN, Of, Read, Reads, SIGNS_IN, fault_to_root, written};
pub use time::{time, time_ms};

use ng_model::Id;
use serde_json::{Value as Json, json};

/// A role a token gives on a tenant and every tenant below it.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Role {
    Admin,
    Reader,
}

impl Role {
    pub fn parse(s: &str) -> Option<Role> {
        match s {
            "admin" => Some(Role::Admin),
            "reader" => Some(Role::Reader),
            _ => None,
        }
    }

    pub fn name(self) -> &'static str {
        match self {
            Role::Admin => "admin",
            Role::Reader => "reader",
        }
    }
}

/// A reply: an HTTP status and a JSON body. What a read finds is an [`Answer`].
pub type Reply = (u16, Json);

/// The one reply for an object or tenant that does not exist at the read point, or that the
/// caller may not read: the two cannot be told apart.
pub fn hidden() -> Reply {
    (404, json!({"error": "error[H0101] not found: there is no such object at this read point, or this token may not read it", "code": "H0101"}))
}

/// A refusal outside admission's rejections: a status, a code and a sentence.
pub fn refusal(status: u16, code: &str, msg: &str) -> Reply {
    (status, json!({"error": format!("error[{code}] {msg}"), "code": code}))
}

/// The answer to a fault of the control plane, whoever asked. What it says may name what is not
/// theirs, so it is in the log and not in the answer. A read that the store ended is no fault.
pub fn fault(said: &str) -> Reply {
    if ended(said) {
        return reads::fail_reply(reads::Fail::Ended);
    }
    eprintln!("ngd: an answer failed: {said}");
    refusal(500, "S0500", "the control plane came to a fault, and its log says why")
}

/// A refusal for now. When to come again is in its words, and as `retry_ms` for a program: the
/// server's `Retry-After` is made from that.
pub fn come_again(code: &str, msg: &str, retry_ms: u64) -> Reply {
    (429, json!({"error": format!("error[{code}] {msg}; try again in {retry_ms} ms"), "code": code, "retry_ms": retry_ms}))
}

/// An identity as text: 8-4-4-4-12 lowercase hexadecimal.
pub fn id_text(id: Id) -> String {
    let h: String = id.0.iter().map(|b| format!("{b:02x}")).collect();
    format!("{}-{}-{}-{}-{}", &h[0..8], &h[8..12], &h[12..16], &h[16..20], &h[20..32])
}

/// An identity from its text, with or without the hyphens.
pub fn parse_id(s: &str) -> Option<Id> {
    let hex: String = s.chars().filter(|c| *c != '-').collect();
    if hex.len() != 32 || s.len() != 32 && s.len() != 36 {
        return None;
    }
    let mut b = [0u8; 16];
    for (i, out) in b.iter_mut().enumerate() {
        *out = u8::from_str_radix(hex.get(2 * i..2 * i + 2)?, 16).ok()?;
    }
    Some(Id(b))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ids_round_trip() {
        let id = Id([0xab; 16]);
        let t = id_text(id);
        assert_eq!(t.len(), 36);
        assert_eq!(parse_id(&t), Some(id));
        assert_eq!(parse_id("nope"), None);
    }
}
