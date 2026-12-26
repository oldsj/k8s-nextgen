//! Plain data both sides share: identities, indexes, the proposal, row operations, references,
//! verdicts. No I/O, no traits.
//!
//! Typed in by slice 0 from FOUNDATION.md, "The contract between the store and the core". The store
//! never decodes a field value and knows no kind: a kind is an object like any other (ADR 0001).
//! Every type derives `Clone`, `Debug`, `PartialEq`, `Eq`, `Serialize` and `Deserialize`
//! (`deny_unknown_fields`), but for the three byte types `Id`, `Hash` and `Raw`: they serialise
//! as lowercase hex strings and deserialise only from that form, by hand below. So do three byte
//! strings that keep the type `Vec<u8>`: `Request.reply`, `Committed.reply` and `Page.after`,
//! through the `with` modules below. The identities
//! and indexes also derive `Copy`, `Hash` and `Ord`, and the enums with no data `Copy`. [`Zone`] is
//! no part of that contract and is written nowhere. Nor is [`raise`].
#![forbid(unsafe_code)]

mod address;
pub mod raise;

pub use address::{Home, Zone, zone, zone_from};

use serde::de::{self, Unexpected, Visitor};
use serde::{Deserialize, Deserializer, Serialize, Serializer};
use std::fmt;

/// An identity, in the UUIDv7 layout, made by the leader's admission. 32 lowercase hex digits
/// in serde's forms.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, PartialOrd, Ord)]
pub struct Id(pub [u8; 16]);

/// A log index.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, PartialOrd, Ord, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Index(pub u64);

/// The recovery generation: 1 until a restore exists.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, PartialOrd, Ord, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Gen(pub u32);

/// A field's identity within its kind, never reused.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, PartialOrd, Ord, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct FieldId(pub u32);

/// One encoded field value, made by ng-kinds, opaque to the store. Lowercase hex in serde's
/// forms, two digits a byte.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Raw(pub Vec<u8>);

/// A SHA-256. 64 lowercase hex digits in serde's forms.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, PartialOrd, Ord)]
pub struct Hash(pub [u8; 32]);

/// The code by which a person lets a browser in (ADR 0025), which a gateway makes and admission is
/// given: 8 letters of these 31, 39.6 bits. No 0, O, 1, I or L to misread.
pub const CODE_LETTERS: &[u8; 31] = b"ABCDEFGHJKMNPQRSTUVWXYZ23456789";
pub const CODE_LEN: usize = 8;

/// A code as a person types it: in either case, with spaces or hyphens between its letters.
pub fn typed_code(typed: &str) -> Option<String> {
    let code: String = typed.chars().filter(|c| !matches!(c, ' ' | '-')).take(CODE_LEN + 1).map(|c| c.to_ascii_uppercase()).collect();
    (code.len() == CODE_LEN && code.bytes().all(|b| CODE_LETTERS.contains(&b))).then_some(code)
}

/// Where a browser comes back to from an identity provider, on a gateway's sign-in host: the gateway
/// answers there, the control plane names it in the exchange, and a person registers it.
pub const CALLBACK: &str = "/.nextgen/sign-in/callback";

/// Whom an identity provider says has signed in, once its word was checked: what admission makes a
/// sign-in of.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Vouch {
    /// The object that declares the provider, and the issuer that its word was checked against.
    pub provider: Id,
    pub issuer: String,
    /// The provider's own name for them, which is unique at that issuer alone.
    pub subject: String,
    /// The name to show.
    pub name: String,
    pub groups: Vec<String>,
}

/// Lowercase hex, two digits a byte.
fn to_hex(b: &[u8]) -> String {
    const DIGITS: &[u8; 16] = b"0123456789abcdef";
    let mut s = String::with_capacity(b.len() * 2);
    for x in b {
        s.push(char::from(DIGITS[usize::from(x >> 4)]));
        s.push(char::from(DIGITS[usize::from(x & 15)]));
    }
    s
}

fn hex_digit(c: u8) -> Option<u8> {
    match c {
        b'0'..=b'9' => Some(c - b'0'),
        b'a'..=b'f' => Some(c - b'a' + 10),
        _ => None,
    }
}

/// Decodes lowercase hex of an even length; `None` for any other form.
fn from_hex(s: &str) -> Option<Vec<u8>> {
    let (pairs, rest) = s.as_bytes().as_chunks::<2>();
    if !rest.is_empty() {
        return None;
    }
    pairs.iter().map(|[hi, lo]| Some((hex_digit(*hi)? << 4) | hex_digit(*lo)?)).collect()
}

/// Reads a hex string of `len` bytes, or of any length when `len` is `None`.
struct HexVisitor {
    len: Option<usize>,
}

impl Visitor<'_> for HexVisitor {
    type Value = Vec<u8>;

    fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self.len {
            Some(n) => write!(f, "a string of {} lowercase hex digits", n * 2),
            None => write!(f, "a string of lowercase hex digits, two a byte"),
        }
    }

    fn visit_str<E: de::Error>(self, s: &str) -> Result<Vec<u8>, E> {
        let b = from_hex(s).ok_or_else(|| E::invalid_value(Unexpected::Str(s), &self))?;
        match self.len {
            Some(n) if b.len() != n => Err(E::invalid_length(b.len(), &self)),
            Some(_) | None => Ok(b),
        }
    }
}

fn de_hex<'de, D: Deserializer<'de>, const N: usize>(d: D) -> Result<[u8; N], D::Error> {
    let v = d.deserialize_str(HexVisitor { len: Some(N) })?;
    v.try_into().map_err(|v: Vec<u8>| de::Error::invalid_length(v.len(), &HexVisitor { len: Some(N) }))
}

impl Serialize for Id {
    fn serialize<S: Serializer>(&self, s: S) -> Result<S::Ok, S::Error> {
        s.serialize_str(&to_hex(&self.0))
    }
}

impl<'de> Deserialize<'de> for Id {
    fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Id, D::Error> {
        de_hex::<D, 16>(d).map(Id)
    }
}

impl Serialize for Hash {
    fn serialize<S: Serializer>(&self, s: S) -> Result<S::Ok, S::Error> {
        s.serialize_str(&to_hex(&self.0))
    }
}

impl<'de> Deserialize<'de> for Hash {
    fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Hash, D::Error> {
        de_hex::<D, 32>(d).map(Hash)
    }
}

impl Serialize for Raw {
    fn serialize<S: Serializer>(&self, s: S) -> Result<S::Ok, S::Error> {
        s.serialize_str(&to_hex(&self.0))
    }
}

impl<'de> Deserialize<'de> for Raw {
    fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Raw, D::Error> {
        d.deserialize_str(HexVisitor { len: None }).map(Raw)
    }
}

/// A byte string held as `Vec<u8>` in serde's forms: lowercase hex, two digits a byte, read back
/// only in that form. For `#[serde(with = "hex_bytes")]`.
mod hex_bytes {
    use super::{HexVisitor, to_hex};
    use serde::{Deserializer, Serializer};

    pub(crate) fn serialize<S: Serializer>(v: &[u8], s: S) -> Result<S::Ok, S::Error> {
        s.serialize_str(&to_hex(v))
    }

    pub(crate) fn deserialize<'de, D: Deserializer<'de>>(d: D) -> Result<Vec<u8>, D::Error> {
        d.deserialize_str(HexVisitor { len: None })
    }
}

/// The same for `Option<Vec<u8>>`: a hex string or null. A missing field is None only with
/// `#[serde(default)]` beside it.
mod hex_opt {
    use super::{Raw, to_hex};
    use serde::{Deserialize, Deserializer, Serialize, Serializer};

    // serde's `with` hands the field by reference.
    pub(crate) fn serialize<S: Serializer>(v: &Option<Vec<u8>>, s: S) -> Result<S::Ok, S::Error> {
        v.as_deref().map(to_hex).serialize(s)
    }

    pub(crate) fn deserialize<'de, D: Deserializer<'de>>(d: D) -> Result<Option<Vec<u8>>, D::Error> {
        Option::<Raw>::deserialize(d).map(|o| o.map(|r| r.0))
    }
}

/// Field values keyed by field identity.
pub type Fields = std::collections::BTreeMap<FieldId, Raw>;

/// The class of an object in the log. Observed objects are never in the log (ADR 0003).
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub enum Class {
    Declared,
    Decision,
}

/// An object's state.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub enum State {
    Live,
    Retiring,
    Retired,
}

/// A row operation's kind.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub enum Op {
    Insert,
    Update,
    Retire,
    Tombstone,
}

/// A reference's obligation (ADR 0008).
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub enum Obligation {
    Dependency,
    BelongsTo,
    Evidence,
}

/// One row operation: the row's new and old values keyed by field identity.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct RowOp {
    pub op: Op,
    pub id: Id,
    pub tenant: Id,
    pub kind: Id,
    pub kind_rev: u64,
    pub class: Class,
    pub name: String,
    pub rev: u64,
    /// The revision replaced; 0 for an insert.
    pub prev: u64,
    /// The writer's actor identity (ADR 0004).
    pub writer: Id,
    /// The declared object a decision belongs to.
    pub target: Option<Id>,
    /// Insert: every field; update: the changed fields.
    pub set: Fields,
    /// Update: those fields' values before.
    pub old: Fields,
}

/// One reference.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Ref {
    pub pos: u32,
    pub kind: Id,
    pub tenant: Id,
    pub name: String,
    /// None when no live object had the name: the reference waits, and the insert that makes one
    /// resolves it.
    pub target: Option<Id>,
    pub obligation: Obligation,
}

/// A field's references. Replaces the field's whole set.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct RefSet {
    pub from: Id,
    pub field: FieldId,
    pub refs: Vec<Ref>,
}

/// A request ID with its content and reply, stored by the applier in the entry's transaction.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Request {
    pub actor: Id,
    pub id: Id,
    pub content: Hash,
    /// Lowercase hex in serde's forms.
    #[serde(with = "hex_bytes")]
    pub reply: Vec<u8>,
}

/// One object a decision was decided from, at the revision read; 0 for an object that was not
/// there. Admission refuses the decision when it is at another by then (D0101).
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Read {
    pub id: Id,
    pub rev: u64,
}

/// An entry's body: a changeset's identity and canonical diff hash, a decision's target and
/// reason, the bootstrap, or a finalize.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub enum Body {
    Bootstrap {
        cluster_version: u32,
    },
    Changeset {
        id: Id,
        agent: Option<Id>,
        diff: Hash,
        changes: u32,
    },
    Decision {
        id: Id,
        target: Option<Id>,
        reason: String,
        read_at: Index,
        /// What a controller decided it from. Empty for an approval and for enrolment.
        reads: Vec<Read>,
        /// The revision of the controller's declaration it ran under (ADR 0030); 0 for none.
        declared: u64,
    },
    Finalize {
        from: u32,
        to: u32,
    },
}

/// What the leader evaluated, for the store to log, replicate and apply.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Proposal {
    /// The read point's `change` it was evaluated at; None only for the bootstrap and the
    /// store's tools.
    pub base: Option<Index>,
    /// The recovery generation.
    pub generation: Gen,
    /// The tenant charged.
    pub tenant: Id,
    pub actor: Id,
    pub body: Body,
    pub request: Option<Request>,
    pub rows: Vec<RowOp>,
    pub refs: Vec<RefSet>,
}

/// An entry's verdict, the same on every member.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub enum Verdict {
    Applied,
    Replayed,
    FailedStale,
    FailedRequest,
    FailedPrev,
    FailedIdentity,
    FailedName,
    FailedHeld,
}

/// The answer to a commit, given after the apply.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Committed {
    pub index: Index,
    pub time: i64,
    pub running: i64,
    pub verdict: Verdict,
    /// Lowercase hex in serde's forms.
    #[serde(default, with = "hex_opt")]
    pub reply: Option<Vec<u8>>,
}

/// The current revision of an object.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Row {
    pub id: Id,
    pub tenant: Id,
    pub kind: Id,
    pub kind_rev: u64,
    pub class: Class,
    pub state: State,
    pub name: String,
    pub rev: u64,
    pub index: Index,
    pub writer: Id,
    pub target: Option<Id>,
    pub fields: Fields,
}

/// A stored reference, with the index it holds since.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct RefRow {
    pub from: Id,
    pub field: FieldId,
    pub r: Ref,
    pub since: Index,
}

/// A stored request: content hash, index, reply.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct RequestRow {
    pub content: Hash,
    pub index: Index,
    pub reply: Vec<u8>,
}

/// One normal entry as stored.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct EntryRow {
    pub index: Index,
    pub time: i64,
    pub running: i64,
    pub tenant: Id,
    pub actor: Id,
    /// The proposal's request ID, when it carried one: a changeset's list shows it.
    pub request: Option<Id>,
    pub body: Body,
    pub verdict: Verdict,
    pub bytes: u32,
}

/// A read point.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Point {
    pub index: Index,
    /// The store's recovery generation.
    pub generation: Gen,
    /// The last entry Applied.
    pub change: Index,
    pub time: i64,
    pub running: i64,
    /// The cluster version the store was at when it was opened to read, at an earlier index too
    /// (ADR 0020): what the bootstrap entry gave, or the last finalize. 0 in an empty store.
    pub cluster_version: u32,
}

/// A page to read.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Page {
    /// An opaque position on name and identity. Lowercase hex in serde's forms.
    #[serde(default, with = "hex_opt")]
    pub after: Option<Vec<u8>>,
    pub limit: u32,
}

/// One page of results, and the position of the next.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Paged<T> {
    pub items: Vec<T>,
    pub next: Option<Vec<u8>>,
}

/// One change in commit order, from the change feed.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Change {
    pub index: Index,
    pub op: Op,
    pub id: Id,
    pub tenant: Id,
    pub kind: Id,
    pub fields: Vec<FieldId>,
}

/// What changed after an index, in commit order. A part has another name than the whole, so that
/// no caller takes one for the other.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Changes {
    /// Every change up to the reader's point.
    All(Vec<Change>),
    /// The first of them, up to the end of an entry. What follows is asked for from the last one's
    /// index.
    Part(Vec<Change>),
}

/// Whose share of the readers a read draws on.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub enum Caller {
    System,
    Tenant(Id),
}

/// A read's budget: whose share it draws on, and for how long.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Budget {
    pub caller: Caller,
    pub millis: u32,
}
