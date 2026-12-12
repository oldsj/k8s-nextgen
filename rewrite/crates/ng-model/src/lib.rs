//! Plain data both sides share: identities, indexes, the proposal, row operations, references,
//! verdicts. No I/O, no traits.
//!
//! Typed in by slice 0 from PLAN.md, "The contract between the store and the core". The store
//! never decodes a field value and knows no kind: a kind is an object like any other (ADR 0001).
//! Every type derives `Clone`, `Debug`, `PartialEq`, `Eq`, `Serialize` and `Deserialize`
//! (`deny_unknown_fields`). The identities and indexes also derive `Copy`, `Hash` and `Ord`,
//! and the enums with no data `Copy`.
#![forbid(unsafe_code)]

use serde::{Deserialize, Serialize};

/// An identity, in the UUIDv7 layout, made by the leader's admission.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, PartialOrd, Ord, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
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

/// One encoded field value, made by ng-kinds, opaque to the store.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Raw(pub Vec<u8>);

/// A SHA-256.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, PartialOrd, Ord, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Hash(pub [u8; 32]);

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

/// A waiting reference resolved to its target.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Resolve {
    pub from: Id,
    pub field: FieldId,
    pub pos: u32,
    pub target: Id,
}

/// A request ID with its content and reply, stored by the applier in the entry's transaction.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Request {
    pub actor: Id,
    pub id: Id,
    pub content: Hash,
    pub reply: Vec<u8>,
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
    pub resolves: Vec<Resolve>,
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
    /// The last entry Applied.
    pub change: Index,
    pub time: i64,
    pub running: i64,
}

/// A page to read.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Page {
    /// An opaque position on name and identity.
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
