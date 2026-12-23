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
pub use text::{Digest, Id, Index, Rev};

use ng_model::Hash;
use serde::{Deserialize, Serialize};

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
    /// `NodeAdd` to `NodeAdded`. A root admin's. Declared, not built (P0525).
    pub const NODE_ADD: &str = "/v1/node/add";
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
