//! Actors, tokens, grants, and every read a request may make of a tenant.
//!
//! A request reaches the store's reads only through this crate: `Reads` is made from a store
//! by its one generic constructor, and every method takes the caller and answers a reply, never
//! a reader. A read the caller may not make gets the same reply as a read of something that
//! does not exist, and that reply is made in one place, `hidden`.
//!
//! The catalog (tenant paths, kinds up the tenant tree, an object as the API shows it) is here
//! too, because both the reads and admission need it; admission calls it with its own reader.
#![forbid(unsafe_code)]

mod catalog;
mod creds;
mod erase;
mod reads;

pub use catalog::{Catalog, ix, parse_index, rev_text};
pub use creds::{Auth, Credential, add_token, remove_token};
pub use reads::Reads;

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

/// Who a request is: the person its token names, the role and the tenant path it holds.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Caller {
    pub person: String,
    pub role: Role,
    pub tenant: String,
}

fn under(path: &str, top: &str) -> bool {
    path == top || path.strip_prefix(top).is_some_and(|rest| rest.starts_with('/'))
}

impl Caller {
    /// Whether the caller may read the tenant at this path.
    pub fn may_read(&self, path: &str) -> bool {
        under(path, &self.tenant)
    }

    /// Whether the caller may write the tenant at this path.
    pub fn may_write(&self, path: &str) -> bool {
        self.role == Role::Admin && under(path, &self.tenant)
    }
}

/// A reply: an HTTP status and a JSON body.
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

    #[test]
    fn grants_cover_the_tree_below() {
        let c = Caller { person: "p".into(), role: Role::Reader, tenant: "root/a".into() };
        assert!(c.may_read("root/a/b"));
        assert!(!c.may_read("root/ab"));
        assert!(!c.may_write("root/a"));
    }
}
