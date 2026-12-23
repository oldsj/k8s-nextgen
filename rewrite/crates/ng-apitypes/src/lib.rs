//! The API's requests and answers, as the command line, the scripts' tools and `ng-api` write
//! them. No I/O.
//!
//! A request is strict: a field the control plane does not know is refused, since it would have
//! been ignored. An answer lets unknown fields through, so a command line one release behind
//! can read it. `ng-server`'s test `answers` holds these types to what `ngd` answers today.
//!
//! A value that can be missing is left out of the JSON and not `null`, except where a comment
//! says so.
#![forbid(unsafe_code)]

mod text;

pub use serde_json::{Map, Value as Json};
pub use text::{Digest, Id, Index, Rev, SecretValue};

use ng_model::Hash;
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;

/// The paths of the API, with the types here that each takes and gives.
pub mod path {
    /// `ChangesetRequest` or `ApprovedRequest` to `Applied`.
    pub const APPLY: &str = "/v1/apply";
    /// `PlanRequest` to `Plan`.
    pub const PLAN: &str = "/v1/plan";
    /// `ApproveRequest` to `Approved`.
    pub const APPROVE: &str = "/v1/approve";
    /// `?tenant&kind&name` or `?id`, and `at`: to `Object`.
    pub const OBJECT: &str = "/v1/object";
    /// `?tenant&kind`, and `at`: to a list of `Object`.
    pub const OBJECTS: &str = "/v1/objects";
    /// As `OBJECT`: to a list of `Object`, newest first.
    pub const HISTORY: &str = "/v1/history";
    /// As `OBJECT`, and `limit`, `after`: to `Referrers`.
    pub const REFERRERS: &str = "/v1/referrers";
    /// `?tenant`: to `Kinds`.
    pub const KINDS: &str = "/v1/kinds";
    /// `?tenant`: to a list of `Changeset`, oldest first.
    pub const CHANGESETS: &str = "/v1/changesets";
    /// `?tenant`, and `from`: to `Decisions`.
    pub const DECISIONS: &str = "/v1/decisions";
    /// `?tenant&from`, and `to`: to `Diff`.
    pub const DIFF: &str = "/v1/diff";
    /// `?tenant`: to `Usage`.
    pub const USAGE: &str = "/v1/usage";
    /// `?tenant`: to `Files`.
    pub const FILES: &str = "/v1/files";
    /// `?tenant`: to a list of `Secret`.
    pub const SECRETS: &str = "/v1/secret/list";
    /// To a list of `Figure`. A root token's.
    pub const STATUS: &str = "/v1/status";
    /// `?changeset`, and `wait_ms`: to `Outcomes`. Declared, not built (P0525).
    pub const OUTCOMES: &str = "/v1/outcomes";
    /// `NodeAdd` to `NodeAdded`. A root admin's.
    pub const NODE_ADD: &str = "/v1/node/add";

    /// `SecretChange` to `SecretChanged`, and nothing is written.
    pub const SECRET_PLAN: &str = "/v1/secret/plan";
    /// `SecretChange` to `SecretChanged`.
    pub const SECRET_APPLY: &str = "/v1/secret/apply";

    // Each of these is declared, not built (P0525).

    /// As `OBJECT`: to `Explained`.
    pub const EXPLAIN: &str = "/v1/explain";
    /// `?tenant`: to `Problems`, of the tenant and those below it.
    pub const PROBLEMS: &str = "/v1/problems";
    /// `?node&form`, a `NodeForm`: to `WhatIf`.
    pub const WHAT_IF: &str = "/v1/what-if";
    /// `?tenant&name`, a workload's whole state on one page.
    pub const VIEW: &str = "/v1/view";
    /// `?tenant&name`, and `from`, `most`: to one line of JSON, `LogsHead`, and then the bytes.
    pub const LOGS: &str = "/v1/logs";
    /// To `Controllers`. A root admin's.
    pub const CONTROLLERS: &str = "/v1/controllers";
    /// What taking over the secrets of a first build's store would do. A root admin's.
    pub const SECRET_ADOPT_PLAN: &str = "/v1/secret/adopt/plan";
    /// Takes them over. A root admin's.
    pub const SECRET_ADOPT_APPLY: &str = "/v1/secret/adopt/apply";
}

/// The file a person's command line reads: where the control plane is, whom to trust there, and
/// who the person is.
#[derive(Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Credential {
    /// `ADDRESS:PORT`.
    pub server: String,
    /// The pins of the authorities to trust, `sha384:` and hex. At least one.
    pub authority: Vec<String>,
    pub token: String,
    /// The tenant a command is about when it names none.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub tenant: Option<String>,
}

/// The token stays out of a log.
impl std::fmt::Debug for Credential {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "Credential({}, {:?})", self.server, self.authority)
    }
}

// ---- Writes. ----

/// What a person changes, in one tenant, all or nothing.
#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Changes {
    pub changes: Vec<Change>,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields, tag = "op", rename_all = "lowercase")]
pub enum Change {
    /// The object with these fields. A field left out keeps its value or takes its default.
    Put {
        kind: String,
        name: String,
        fields: Map<String, Json>,
    },
    Delete {
        kind: String,
        name: String,
    },
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct PlanRequest {
    pub tenant: String,
    pub changeset: Changes,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ChangesetRequest {
    pub tenant: String,
    /// The same for a request sent again, which is then answered and not done twice.
    pub request_id: Id,
    pub changeset: Changes,
}

/// Applies what was approved, as it was approved.
#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ApprovedRequest {
    pub tenant: String,
    pub request_id: Id,
    pub approval: Id,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ApproveRequest {
    pub tenant: String,
    pub request_id: Id,
    pub changeset: Changes,
    /// The person who alone may apply it.
    #[serde(rename = "for", default, skip_serializing_if = "Option::is_none")]
    pub for_person: Option<String>,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Applied {
    /// None: every object was as asked already, and nothing was written.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub changeset: Option<Id>,
    pub index: Index,
    pub objects: Vec<Written>,
    /// How many outcomes to wait for.
    pub outcomes: u64,
    /// Of the objects, those a changed kind had written again.
    #[serde(default, skip_serializing_if = "is_zero")]
    pub rewritten: u64,
    #[serde(default, skip_serializing_if = "is_false")]
    pub unchanged: bool,
    /// The answer of an earlier request with this ID.
    #[serde(default, skip_serializing_if = "is_false")]
    pub replayed: bool,
    /// What the writer should know and is not refused for: `warning[CODE] ...`.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub warnings: Vec<Rejection>,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Written {
    pub op: WrittenOp,
    pub kind: String,
    pub name: String,
    pub id: Id,
    pub rev: Rev,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum WrittenOp {
    Insert,
    Update,
    /// Gone at the commit.
    Retired,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Approved {
    pub approval: Id,
    pub diff_hash: Digest,
    pub index: Index,
    #[serde(default, skip_serializing_if = "is_false")]
    pub replayed: bool,
    /// What the writer should know and is not refused for: `warning[CODE] ...`.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub warnings: Vec<Rejection>,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Plan {
    pub read_at: Index,
    pub objects: Vec<Changed>,
    pub references: Vec<PlannedRef>,
    /// Why an apply would be refused. Empty: it would not.
    pub rejections: Vec<Rejection>,
    pub diff_hash: Digest,
    /// What the writer should know and is not refused for: `warning[CODE] ...`.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub warnings: Vec<Rejection>,
}

/// One object's change, in a plan or between two points of history.
#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Changed {
    pub op: ChangeOp,
    pub kind: String,
    pub name: String,
    /// None: a plan makes it, and it has no identity yet.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub id: Option<Id>,
    pub fields: Vec<ChangedField>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum ChangeOp {
    Insert,
    Update,
    Retire,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct ChangedField {
    pub id: u32,
    pub name: String,
    /// None: the object is new. `null`: it had no value.
    #[serde(default, skip_serializing_if = "Option::is_none", deserialize_with = "present")]
    pub old: Option<Json>,
    pub new: Json,
    /// `true`: the value is the kind's default and not the writer's. `false`: the value stays, and
    /// was a default until this writer gave it. None: a value the writer gives.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub default: Option<bool>,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct PlannedRef {
    pub object: String,
    pub field: String,
    pub pos: u32,
    pub target: String,
    pub state: RefState,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub id: Option<Id>,
    /// Where the target is, when the reader may not see it.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub tenant: Option<String>,
    #[serde(default, skip_serializing_if = "is_false")]
    pub withheld: bool,
    /// For a person: what a withheld reference comes to.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub message: Option<String>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum RefState {
    /// The same changeset makes it.
    New,
    Resolved,
    /// Not there: the reference waits for it.
    Unresolved,
    /// In a tenant the reader may not see: the same whether the target exists or not.
    Withheld,
}

/// The body of every answer that is not a success.
#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Refused {
    /// For a person: `error[CODE] ...`.
    pub error: String,
    /// None: `rejections` hold the codes.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub code: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub rejections: Vec<Rejection>,
}

/// Why one object is refused, or what its writer is warned of.
#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Rejection {
    pub code: String,
    pub object: String,
    pub kind: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub field: Option<String>,
    pub message: String,
}

// ---- Reads. ----

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum State {
    Live,
    Retiring,
    Retired,
}

/// One object at one revision.
#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Object {
    pub id: Id,
    pub tenant: String,
    pub tenant_id: Id,
    pub kind: String,
    pub kind_id: Id,
    /// The kind's identity and revision, `ID/N`.
    pub kind_rev: String,
    /// The same for the revision whose shape its writer used.
    pub written_in: String,
    pub name: String,
    pub rev: Rev,
    pub index: Index,
    pub writer: String,
    pub writer_id: Id,
    /// None: a decision or the bootstrap wrote it.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub changeset: Option<Id>,
    pub state: State,
    pub fields: Vec<Field>,
    pub refs: Vec<Ref>,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Field {
    pub id: u32,
    pub name: String,
    pub value: Json,
    /// Nobody gave the value: it is a default, kept as it was when the object got it.
    #[serde(default, skip_serializing_if = "is_false")]
    pub default: bool,
    /// The default a new object gets now, where that is another; `null` for none.
    #[serde(default, skip_serializing_if = "Option::is_none", deserialize_with = "present")]
    pub default_today: Option<Json>,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Ref {
    pub field: String,
    pub pos: u32,
    pub name: String,
    pub tenant: String,
    #[serde(flatten)]
    pub to: RefTo,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(untagged)]
pub enum RefTo {
    /// The reader may not see what it leads to.
    Withheld { withheld: bool },
    /// `null`: it waits.
    Target { target: Option<Id> },
}

/// An object by name, where its fields are not the point.
#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Brief {
    pub kind: String,
    pub name: String,
    pub id: Id,
    pub tenant: String,
    pub state: State,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Referrers {
    pub object: Brief,
    pub index: Index,
    pub total: u64,
    pub referrers: Vec<Referrer>,
    pub decisions: Vec<Json>,
    pub truncated: bool,
    /// What `after` takes for the next page.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub next: Option<String>,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Referrer {
    #[serde(flatten)]
    pub object: Brief,
    /// The field that refers.
    pub through: String,
    pub key: String,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Kinds {
    pub tenant: String,
    pub index: Index,
    pub kinds: Vec<Kind>,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Kind {
    /// The kind's identity and revision, `ID/N`.
    pub id: String,
    pub kind_id: Id,
    pub name: String,
    /// The tenant that has it: the reader's, or one above.
    pub tenant: String,
    pub n: u64,
    pub class: String,
    pub converges: String,
    /// As the kind's object holds them.
    pub fields: Vec<Json>,
    pub next_field: u32,
    /// How many incompatible changes back an input's shape may be.
    pub accepts: u32,
    #[serde(default, skip_serializing_if = "is_false")]
    pub root_only: bool,
    /// Of a decision kind: what it copies from its target, such as `workload.image`.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub copies: Vec<String>,
    /// The diagnoses declared on it, each as its kind's object holds it.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub diagnoses: Vec<Json>,
    /// The steps that made this revision from the one before.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub migration: Vec<Json>,
    /// By a field's identity, what it reads in an object that holds no value of it, where that
    /// is not its default now.
    #[serde(default, skip_serializing_if = "Map::is_empty")]
    pub unset: Map<String, Json>,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Changeset {
    pub id: Id,
    pub index: Index,
    pub writer: String,
    pub writer_id: Id,
    /// Who acted: the writer, or an agent `via` them.
    pub actor: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub agent: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub request_id: Option<Id>,
    pub diff_hash: Digest,
    pub changes: u64,
    pub outcomes: u64,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Decisions {
    pub tenant: String,
    pub from: Index,
    pub index: Index,
    pub decisions: Vec<Decision>,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Decision {
    pub id: Id,
    pub reason: String,
    pub read_at: Index,
    pub index: Index,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Diff {
    pub tenant: String,
    pub from: DiffEnd,
    pub to: DiffEnd,
    pub objects: Vec<Changed>,
}

#[derive(Clone, Copy, Debug, Serialize, Deserialize)]
pub struct DiffEnd {
    pub index: Index,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Usage {
    pub tenant: String,
    pub index: Index,
    pub tenants: Vec<TenantUsage>,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct TenantUsage {
    pub tenant: String,
    pub id: Id,
    pub state: State,
    pub shares: Vec<Share>,
}

/// What a tenant wrote to the log.
#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Share {
    pub share: String,
    pub entries: u64,
    pub bytes: u64,
    /// Heaviest first.
    pub heaviest: Vec<Writer>,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Writer {
    pub actor: String,
    pub id: Id,
    pub entries: u64,
    pub bytes: u64,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Files {
    pub tenant: String,
    pub index: Index,
    /// The tenant's own `files` limit, in bytes.
    pub quota: i64,
    pub held: i64,
    pub contents: Vec<FileContent>,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct FileContent {
    pub name: String,
    /// Of its bytes, in hex.
    pub sha256: Hash,
    pub size: i64,
    pub state: State,
    pub workloads: Vec<String>,
    pub files: u64,
}

/// A secret without its values, which no answer holds.
#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Secret {
    pub tenant: String,
    pub name: String,
    pub id: Id,
    pub version: i64,
    /// The names of its fields.
    pub fields: Vec<String>,
}

/// One of the cluster's own figures.
#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Figure {
    pub name: String,
    pub value: String,
}

// ---- Nodes. ----

/// Lets one machine join as this node.
#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct NodeAdd {
    pub name: String,
    pub request_id: Id,
}

#[derive(Clone, Serialize, Deserialize)]
pub struct NodeAdded {
    pub id: Id,
    pub index: Index,
    /// Until when the file works, in milliseconds since 1970, UTC.
    pub until: i64,
    /// The join file as the machine takes it (`ng-nodeproto`'s `Join`). It holds a secret.
    pub join: String,
}

/// The join file stays out of a log.
impl std::fmt::Debug for NodeAdded {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "NodeAdded({}, until {})", self.id, self.until)
    }
}

// ---- What became of a changeset (ADR 0028). ----

/// Every outcome of one changeset. With `wait_ms` the answer comes when none progresses, or
/// when that time has passed.
#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Outcomes {
    pub changeset: Id,
    pub index: Index,
    pub outcomes: Vec<Outcome>,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Outcome {
    pub kind: String,
    pub name: String,
    pub id: Id,
    pub rev: Rev,
    pub state: OutcomeState,
    /// For a person: what decided it, or what it waits for.
    pub why: String,
    /// The code of the diagnosis that is open about this revision, such as `R0101`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub diagnosis: Option<String>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum OutcomeState {
    Progressing,
    Converged,
    Failed,
    /// A later changeset replaced it first.
    Superseded,
}

// ---- What is wrong, and why. Each sentence is for a person, and beside it is the figure a
// script compares. ----

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Problems {
    pub index: Index,
    pub problems: Vec<Problem>,
}

/// A diagnosis that is open.
#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Problem {
    pub tenant: String,
    pub kind: String,
    pub name: String,
    pub id: Id,
    /// Such as `R0101`.
    pub code: String,
    /// Milliseconds since 1970, UTC.
    pub since: i64,
    /// The values its kind declares for this code, by name.
    pub facts: BTreeMap<String, String>,
    pub words: String,
    /// The problem that this one comes from.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cause: Option<Box<Problem>>,
    /// Commands to type next.
    pub next: Vec<String>,
}

/// One object: what became of it, what of it runs, and what each controller says of it now.
#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Explained {
    pub index: Index,
    pub object: Brief,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub outcome: Option<Outcome>,
    pub instances: Vec<InstanceNow>,
    pub problems: Vec<Problem>,
    pub controllers: Vec<Asked>,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct InstanceNow {
    pub name: String,
    pub id: Id,
    pub node: String,
    pub generation: u64,
    /// As the store has it, such as `placed`.
    pub state: String,
    pub node_state: NodeState,
    /// None: it is not ready, or its node does not say.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub ready_for_ms: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_end: Option<LastEnd>,
}

/// Whether the control plane hears a node. `since` is in milliseconds since 1970, UTC.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum NodeState {
    /// Not since the control plane started, which says nothing against the node.
    NotYet,
    Heard { since: i64 },
    Silent { since: i64 },
}

/// How a generation of an instance ended.
#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct LastEnd {
    pub generation: u64,
    pub how: Ended,
    /// By the node's clock, in milliseconds since 1970, UTC.
    pub at: i64,
    pub ran_ms: u64,
    pub was_ready: bool,
    pub out_of_memory: bool,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Ended {
    Code(u8),
    Signal(u8),
    /// The node lost what would have said it, as in a power cut.
    Lost,
}

/// One controller, asked about one object.
#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Asked {
    pub controller: String,
    /// Whether this release has its code. One that has none decides nothing.
    pub built: bool,
    /// What it decided last for the object.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last: Option<Decision>,
    pub now: Says,
}

/// A controller's answer. Asking writes nothing.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Says {
    Nothing { why: String },
    /// The first of `until` that comes ends the wait.
    Waits { why: String, until: Vec<WaitsFor> },
    Decides { reason: String },
    /// It has decided as often as its budget lets it, until this time.
    Held { until: i64 },
    /// It could not be asked, or its answer was not one.
    Failed { why: String },
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum WaitsFor {
    /// In milliseconds on this clock.
    Time { at: i64, clock: Clock },
    /// That the node is heard, falls silent, or has applied what it was sent.
    Node { name: String },
    Row { kind: String, name: String },
    /// That some node has this much memory free.
    Room { bytes: u64 },
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Clock {
    Wall,
    /// The time the control plane has run, which stands while it is stopped.
    Running,
}

/// What would come of a node's loss, with nothing written and nothing done.
#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct WhatIf {
    pub index: Index,
    pub node: String,
    pub form: NodeForm,
    pub instances: Vec<Then>,
    /// The problems that would open, and those that would end.
    pub opens: Vec<Problem>,
    pub ends: Vec<Problem>,
    pub outcomes: Vec<Outcome>,
    /// What this answer leaves out, in words.
    pub limits: Vec<String>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum NodeForm {
    Silent,
    Rebooted,
}

/// What is decided for one instance now, and what would be then.
#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Then {
    pub instance: String,
    pub now: Says,
    pub then: Says,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Controllers {
    pub index: Index,
    pub controllers: Vec<ControllerNow>,
    /// The items of nodes' sets that could not be made, now. Each is told in `ngd`'s log.
    pub left_out: u64,
    /// How often every object was asked about once more, to find what was missed.
    pub audits: u64,
    /// The controllers cannot follow the store's changes, so they decide nothing.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub stopped: Option<Stopped>,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Stopped {
    /// The entry they cannot follow. None: they did not begin.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub at: Option<Index>,
    /// How long it has failed, in milliseconds.
    pub for_ms: u64,
    pub error: String,
}

/// One controller the store declares. The counts are since the control plane started.
#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct ControllerNow {
    pub name: String,
    /// Where it runs, as its declaration has it, such as `runtime`.
    pub runs: String,
    pub built: bool,
    pub asked: u64,
    pub written: u64,
    pub refused: u64,
    /// The decisions that an audit found, each for a cause that had asked nothing. Any is a fault.
    pub missed: u64,
    /// The objects it waits for something about, now.
    pub waiting: u64,
    /// Those of them whose decision its budget holds.
    pub held: u64,
}

/// Goes before the bytes of an execution's output.
#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct LogsHead {
    pub instance: String,
    pub node: String,
    pub generation: u64,
    pub execution: Id,
    /// The position of the first byte that follows, from the execution's first.
    pub from: u64,
    /// The execution has ended, so no more comes after these bytes.
    pub ended: bool,
    /// How many bytes before `from` were asked for and are not kept.
    pub missing: u64,
}

// ---- Secrets. No answer holds a value. ----

/// The next version of a secret: the fields of the one before, with these changes. What reads the
/// secret moves to it. With no field named, no version is made, and it moves to the newest.
#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct SecretChange {
    pub tenant: String,
    pub name: String,
    pub request_id: Id,
    #[serde(default)]
    pub set: BTreeMap<String, SecretValue>,
    #[serde(default)]
    pub unset: Vec<String>,
    /// Fields whose value the control plane makes, and nobody sees.
    #[serde(default)]
    pub generate: Vec<String>,
    /// The values come from another store of secrets, for the record.
    #[serde(default)]
    pub imported: bool,
    /// The version is made, and what runs an older one goes on with it.
    #[serde(default)]
    pub stage: bool,
    /// Asked for alone: this version's value is destroyed, unless something runs it.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub destroy: Option<u64>,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct SecretChanged {
    /// The version it made, moved to or destroyed.
    pub version: u64,
    pub fields: Vec<FieldNote>,
    #[serde(default, skip_serializing_if = "is_false")]
    pub staged: bool,
    /// None: it was a plan.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub index: Option<Index>,
    /// The answer of an earlier request with this ID.
    #[serde(default, skip_serializing_if = "is_false")]
    pub replayed: bool,
    /// What the change does to the store: the secret, and the objects that move to this version.
    pub plan: Plan,
}

/// What became of one field in a version of a secret.
#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct FieldNote {
    pub field: String,
    pub what: FieldChange,
    /// How long the value is, of one that was given. That of a value kept from the version before
    /// is not told.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub bytes: Option<u64>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum FieldChange {
    Set,
    Generated,
    /// As the version before has it.
    Carried,
    Removed,
}

fn is_false(b: &bool) -> bool {
    !*b
}

fn is_zero(n: &u64) -> bool {
    *n == 0
}

/// A field that is there, `null` included. One that is not there takes its default.
fn present<'de, D: serde::Deserializer<'de>>(d: D) -> Result<Option<Json>, D::Error> {
    Json::deserialize(d).map(Some)
}
