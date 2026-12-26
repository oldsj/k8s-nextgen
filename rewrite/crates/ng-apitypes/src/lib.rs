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
    /// To a list of `Figure`. A root token's. The digest of the store is among them with `digest=1`.
    pub const STATUS: &str = "/v1/status";
    /// `?changeset`, and `wait_ms`: to `Outcomes`.
    pub const OUTCOMES: &str = "/v1/outcomes";
    /// `NodeAdd` to `NodeAdded`. A root admin's.
    pub const NODE_ADD: &str = "/v1/node/add";

    /// `SecretChange` to `SecretChanged`, and nothing is written.
    pub const SECRET_PLAN: &str = "/v1/secret/plan";
    /// `SecretChange` to `SecretChanged`.
    pub const SECRET_APPLY: &str = "/v1/secret/apply";

    // What the controllers say, as of now: none of these takes `at`.

    /// As `OBJECT`: to `Explained`.
    pub const EXPLAIN: &str = "/v1/explain";
    /// `?tenant`: to `Problems`, of the tenant and those below it.
    pub const PROBLEMS: &str = "/v1/problems";
    /// `?node&form`, a `NodeForm`: to `WhatIf`. For who reads the root.
    pub const WHAT_IF: &str = "/v1/what-if";
    /// `?tenant&name` or `?id`, a workload: to `Page`.
    pub const VIEW: &str = "/v1/view";
    /// As `VIEW`, and `generation`, `from`, `most`, `wait_ms`: to one line of JSON, `LogsHead`, and
    /// then the bytes.
    pub const LOGS: &str = "/v1/logs";
    /// To `Controllers`. A root admin's.
    pub const CONTROLLERS: &str = "/v1/controllers";

    /// `NodeRemove` to `NodeRemoved`. A root admin's.
    pub const NODE_REMOVE: &str = "/v1/node/remove";

    /// `BackupNow` to `BackupAsked`. For who may write in the tenant.
    pub const BACKUP_NOW: &str = "/v1/backup/now";
    /// `?tenant`, and `volume`: to `Backups`.
    pub const BACKUPS: &str = "/v1/backup/list";
    /// `RestoreAsk` to `Restore`. It writes nothing. For who may write in the tenant.
    pub const RESTORE: &str = "/v1/volume/restore";

    // Each of these is declared, not built (P0525).

    /// What taking over the secrets of a first build's store would do. A root admin's.
    pub const SECRET_ADOPT_PLAN: &str = "/v1/secret/adopt/plan";
    /// Takes them over. A root admin's.
    pub const SECRET_ADOPT_APPLY: &str = "/v1/secret/adopt/apply";
    /// `SignInAdmit` to `SignInAdmitted`: lets in the browser that shows this code, as the caller.
    pub const SIGN_IN_ADMIT: &str = "/v1/sign-in/admit";
    /// `SignInEnd` to `Applied`.
    pub const SIGN_IN_END: &str = "/v1/sign-in/end";
    /// To `SignIns`.
    pub const SIGN_INS: &str = "/v1/sign-ins";
    /// To `Authority`. For whoever has a token.
    pub const AUTHORITY: &str = "/v1/authority";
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
        #[serde(default, skip_serializing_if = "Option::is_none")]
        made_from: Option<MadeFrom>,
    },
    /// Ends the object that was read, and makes another of its kind and name with these fields and an
    /// identity of its own, in one entry. A volume alone is replaced.
    Replace {
        kind: String,
        name: String,
        fields: Map<String, Json>,
        made_from: MadeFrom,
    },
    Delete {
        kind: String,
        name: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        made_from: Option<MadeFrom>,
    },
}

/// The object that a change was made from, as its writer read it. When it is at another revision by
/// the time of the write, or another object has its name, the change is refused (P0529). A change
/// that is the whole of what is wanted, as a file's is, says none.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct MadeFrom {
    pub id: Id,
    pub rev: Rev,
}

impl From<&Object> for MadeFrom {
    fn from(read: &Object) -> MadeFrom {
        MadeFrom { id: read.id, rev: read.rev }
    }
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
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub notes: Vec<Note>,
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
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub notes: Vec<Note>,
}

/// What a person needs to know of a write and that warns of nothing: where a route is served, what
/// its certificate is good for, who is let in today.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Note {
    /// `KIND/NAME`.
    pub object: String,
    pub code: String,
    /// For a person.
    pub words: String,
    /// The same, for a program.
    #[serde(default, skip_serializing_if = "Map::is_empty")]
    pub facts: Map<String, Json>,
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
    /// There may be a value, and it is not for this reader: those given are `null`.
    #[serde(default, skip_serializing_if = "is_false")]
    pub withheld: bool,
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
    /// Of a refusal for now: when to ask again. `Retry-After` has the same in seconds.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub retry_ms: Option<u64>,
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
    /// There may be a value, and it is not for this reader: the one given is `null`.
    #[serde(default, skip_serializing_if = "is_false")]
    pub withheld: bool,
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

/// Ends a node that has joined: its session, its facts and its key (ADR 0014).
#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct NodeRemove {
    pub name: String,
    pub request_id: Id,
    /// Say what it would do, and do nothing.
    #[serde(default, skip_serializing_if = "is_false")]
    pub plan: bool,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct NodeRemoved {
    pub index: Index,
    /// The instances that stop.
    pub stops: Vec<OnNode>,
    /// The volumes whose contents stay on the machine.
    pub volumes: Vec<OnNode>,
    /// The answer of an earlier request with this ID.
    #[serde(default, skip_serializing_if = "is_false")]
    pub replayed: bool,
}

/// What a node has of one workload or volume.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct OnNode {
    pub tenant: String,
    pub name: String,
    pub id: Id,
}

// ---- Sign-in, and the cluster's authority (ADR 0025). ----

/// The code is what a gateway's sign-in page shows.
#[derive(Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct SignInAdmit {
    pub code: String,
    pub request_id: Id,
    /// Say what it would do, and do nothing.
    #[serde(default, skip_serializing_if = "is_false")]
    pub plan: bool,
}

/// The code stays out of a log: until it is used it lets a browser in.
impl std::fmt::Debug for SignInAdmit {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "SignInAdmit({}, plan: {})", self.request_id, self.plan)
    }
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct SignInAdmitted {
    /// None: a plan, which makes none.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub id: Option<Id>,
    pub person: String,
    /// In milliseconds since 1970, UTC.
    pub ends: i64,
    /// How many sign-ins the person has that have not ended, with this one.
    pub live: u32,
    /// An identity provider is declared, and a route for groups takes nobody's word but its.
    #[serde(default, skip_serializing_if = "is_false")]
    pub not_for_groups: bool,
    /// None: a plan.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub index: Option<Index>,
    #[serde(default, skip_serializing_if = "is_false")]
    pub replayed: bool,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct SignInEnd {
    pub id: Id,
    pub request_id: Id,
}

/// The sign-ins that the caller may see. A code is in none of them.
#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct SignIns {
    pub index: Index,
    pub sign_ins: Vec<SignIn>,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct SignIn {
    pub id: Id,
    /// Empty: an identity provider vouched for them, and they are no person of the cluster.
    pub person: String,
    /// Of such a one, the provider and the name that it gave. Another may have the same name.
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub issuer: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub name: String,
    /// Both in milliseconds since 1970, UTC.
    pub made: i64,
    pub ends: i64,
}

/// What a device needs to trust this cluster.
#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Authority {
    /// Of the authority that the API and the nodes are checked against: `sha384:` and hex.
    pub pin: String,
    /// The authority of the cluster's own domain. None: no domain here has its certificates from the
    /// cluster.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub root: Option<Root>,
}

/// A root certificate to install on a device.
#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Root {
    pub pem: String,
    /// Of the certificate as DER, for a person to compare.
    pub sha256: Digest,
    /// The domains it can sign for, and no other.
    pub names: Vec<String>,
    /// In milliseconds since 1970, UTC.
    pub not_after: i64,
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
    /// As a problem's: what was decided is so, and what it says of a node may not be any more.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub not_known: Option<String>,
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

// ---- Backups of volumes. A time is in milliseconds since 1970, UTC. ----

/// Asks for a backup of a volume, and of those that are backed up with it. Whoever asks sends it again
/// each second until the run that comes of it has ended: the control plane has it in memory alone, for
/// 30 s after it came last.
#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct BackupNow {
    pub tenant: String,
    pub volume: String,
    /// Whoever asks makes it. One ask comes to one run, however often it is sent.
    pub ask: Id,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct BackupAsked {
    pub index: Index,
    /// The run that came of it. None: none is ordered yet.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub run: Option<BackupRun>,
    pub words: String,
}

/// The volumes of a tenant and the runs of their backups, as the store has them.
#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Backups {
    pub index: Index,
    pub volumes: Vec<BackedUp>,
    /// The newest first.
    pub runs: Vec<BackupRun>,
    /// How many older ones there are beside these.
    pub older: u64,
}

/// Asks how the volumes of an application come back as they were at one time. The changeset that does it
/// is made of the answer, by whoever asks.
#[derive(Clone, Debug, Default, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct RestoreAsk {
    pub tenant: String,
    pub volume: String,
    /// The newest run of backups at or before this, such as `2026-12-26T08:00:00Z`. None: the newest.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub at: Option<String>,
    /// This run, by its name.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub run: Option<String>,
    /// These volumes and no others. Empty: all of the application that `volume` is of.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub only: Vec<String>,
    /// Not from a backup: what was set aside when `volume` was replaced last, all of it, back in its place.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub undo: bool,
    /// How the restore stands that was applied, and no other is worked out.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub applied: bool,
}

/// What a restore would do, or how one stands.
#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Restore {
    pub index: Index,
    /// It was applied, and is not over: a volume is being made, or a workload that it holds is not let go
    /// yet. Else it is what would be applied, or there is none.
    pub applied: bool,
    /// The run that every volume comes from. None: they come from several, and so not from one instant, or
    /// from none.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub run: Option<String>,
    pub volumes: Vec<Restored>,
    /// Every workload that mounts one of them.
    pub workloads: Vec<StoppedBy>,
    /// What there is to know of it, a line each.
    pub words: Vec<String>,
}

/// A volume of a restore.
#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Restored {
    pub name: String,
    /// The volume that is replaced; of a restore that was applied, the one in its place.
    pub id: Id,
    pub rev: Rev,
    /// The run whose backup it is made from, and the instant of that. Of one that becomes of a copy there is
    /// no run, and the instant is that at which the copy was replaced.
    pub run: String,
    pub instant: i64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub copy: Option<SetAside>,
    /// The store has it as made.
    pub made: bool,
    pub words: String,
}

/// A copy that a volume becomes of: the identity that the copy had as a volume, and its size.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct SetAside {
    pub volume: Id,
    pub size: i64,
}

/// A workload that a restore stops until it is over.
#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct StoppedBy {
    pub name: String,
    pub id: Id,
    pub rev: Rev,
    pub held: HeldBy,
}

/// Who holds a workload.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum HeldBy {
    Nobody,
    /// A restore set the hold, and lifts it once its volumes are made.
    Restore,
    /// Somebody else did, and it stays.
    Other,
}

/// What there is of a volume's backups.
#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct BackedUp {
    pub name: String,
    pub id: Id,
    /// Whether it declares that it is backed up.
    pub on: bool,
    /// The run that made the newest good backup, and the instant that it is of.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub newest: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub newest_at: Option<i64>,
    /// The part of what the target has of it that a run read back last, such as `3/720`: of it, only the
    /// presence and the size of the rest were looked at.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub read: Option<String>,
    /// How many runs in a row have failed, and the word for why the last one did.
    pub failures: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub why: Option<String>,
    /// What its node said beside that, for who reads the root.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub said: Option<String>,
    /// The run that goes on.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub run: Option<String>,
    pub words: String,
}

/// One run of backups: of every volume in it at one instant.
#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct BackupRun {
    pub name: String,
    /// What the target has it under.
    pub id: Id,
    pub node: String,
    /// `ordered`, `good`, `partial`, `failed` or `withdrawn`.
    pub state: String,
    /// Who asked for it. None: it was due.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub asked_by: Option<String>,
    pub ordered_at: i64,
    /// Everything that was synced before it is in the backups. None: it has not ended, or there is none.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub instant: Option<i64>,
    /// For how long the volumes took no write.
    pub frozen_ms: u64,
    pub volumes: Vec<InRun>,
    /// Those of the set that are not in it.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub left_out: Vec<NotInRun>,
    pub words: String,
}

/// What became of a volume in a run.
#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct InRun {
    pub name: String,
    /// The volume had this identity. Another may have its name by now.
    pub id: Id,
    /// `waiting`, `good` or `failed`.
    pub ended: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub why: Option<String>,
    /// What the target has it under.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub backup: Option<String>,
    /// How much the volume held, and how much of that was sent.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub bytes: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub sent: Option<u64>,
    /// The part that is to be read back, or was.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub read: Option<String>,
    pub words: String,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct NotInRun {
    pub name: String,
    pub why: String,
    pub words: String,
}

// ---- What is wrong, and why. Each sentence is for a person, and beside it is the figure a
// script compares. A time is in milliseconds since 1970, UTC. ----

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
    pub title: String,
    pub since: i64,
    /// The values its kind declares for this code, by name.
    pub facts: BTreeMap<String, String>,
    /// What its kind declares to be said of it, with the facts in their places.
    pub words: String,
    /// What to do about it.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub help: Option<String>,
    /// Set while the node of its object has said nothing since the control plane started: it was so
    /// before that, and whether it still is, is not known.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub not_known: Option<String>,
    /// What it comes from. None: it comes from nothing else that is known.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cause: Option<Cause>,
    /// Commands to type next.
    pub next: Vec<String>,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Cause {
    pub is: CauseIs,
    pub words: String,
    /// The workloads on the way to it, the nearest first: the first ten of `steps`.
    pub through: Vec<String>,
    pub steps: u64,
    /// The deepest one that is known, of `CauseIs::Problem`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub problem: Option<Box<Problem>>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum CauseIs {
    /// Another problem, which comes from no other that is known.
    Problem,
    /// The way leads back to a workload on it: each of these waits for the next.
    Cycle,
    /// Something in a tenant that the reader may not read.
    OtherTenant,
    /// What it waits for has no open problem.
    NotKnown,
}

/// One object: what became of it, what of it runs, and what each controller says of it now.
#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Explained {
    pub index: Index,
    pub object: Brief,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub outcome: Option<Outcome>,
    pub instances: Vec<InstanceNow>,
    /// Of a workload those it mounts, and of a volume itself, as far as they are on a node. One that
    /// is deleted has its data there for a while, and is asked for by its identity.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub volumes: Vec<VolumeNow>,
    /// Of a volume.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub backup: Option<BackedUp>,
    /// Of a route.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub lets_in: Option<LetsIn>,
    pub problems: Vec<Problem>,
    /// What of it could not be sent to a node.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub left_out: Vec<LeftOut>,
    pub controllers: Vec<Asked>,
}

/// Whom a route lets in.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct LetsIn {
    /// As it is declared: `public`, `signed-in` or `members`.
    pub who: String,
    /// The members that the caller may read, and how many there are beside them.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub members: Vec<String>,
    #[serde(default, skip_serializing_if = "is_zero")]
    pub more: u64,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub groups: Vec<String>,
    pub words: String,
}

/// A workload on one page.
#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Page {
    pub index: Index,
    /// What is declared. A field with a default is marked, and has the default of today beside it
    /// where that is another.
    pub object: Object,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub outcome: Option<Outcome>,
    pub instances: Vec<InstanceNow>,
    pub problems: Vec<Problem>,
    /// The controllers whose budget holds a decision about it.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub held: Vec<Asked>,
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
    /// What its node says of this generation now. None: it says nothing of it, or is not heard.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub doing: Option<Doing>,
    /// None: it is not ready, or its node does not say.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub ready_for_ms: Option<u64>,
    /// None: it does not run, or its node does not say.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub memory: Option<Memory>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_end: Option<LastEnd>,
    pub words: String,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Doing {
    Fetching,
    Starting,
    /// It runs, and not every declared port answers.
    NotReady,
    Ready,
    Stopping,
    Ended,
    /// It could not be started, and is tried again.
    Failed,
}

/// Where the data of a volume is.
#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct VolumeNow {
    pub name: String,
    pub id: Id,
    pub node: String,
    /// As the store has it: `fixed`, `lost`, `aside` or `removing`.
    pub state: String,
    pub node_state: NodeState,
    /// What its node says of the data now. None: it says nothing of it, or is not heard.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub data: Option<DataIs>,
    /// Of what is set aside: when it is removed at the latest, in milliseconds since 1970.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub until: Option<i64>,
    pub words: String,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum DataIs {
    /// It is not made yet, or its node has not found it yet.
    NotReady,
    /// It is there, and nothing has it in use.
    Made,
    /// An instance has it in use.
    Mounted,
    Aside,
    /// There is nothing of it.
    Gone,
    /// It cannot be given to an instance.
    Failed,
}

/// In bytes.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Memory {
    /// What its application may use.
    pub declared: u64,
    /// The most that its sandbox may take, with all that runs in it. The two cannot be told apart
    /// from outside, so what is in use is to be read against this.
    pub limit: u64,
    pub used: u64,
    /// The most it had in use since it started.
    pub peak: u64,
}

/// Whether the control plane hears a node.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum NodeState {
    /// Not since the control plane started, which says nothing against the node.
    NotYet,
    Heard { since: i64 },
    Silent { since: i64 },
    /// The cluster has no such node any more.
    Gone,
}

/// How an execution of an instance ended last.
#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct LastEnd {
    pub generation: u64,
    pub how: Ended,
    /// By the node's clock.
    pub at: i64,
    pub ran_ms: u64,
    pub was_ready: bool,
    pub out_of_memory: bool,
    /// It was at the most processes it may have.
    pub process_limit: bool,
    /// How many executions of this generation have ended, of which 20 are counted at most. A node
    /// that does not hear the control plane starts one again by itself.
    pub ends: u64,
    pub words: String,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Ended {
    Code(u8),
    Signal(u8),
    /// The node lost what would have said it, as in a power cut.
    Lost,
}

/// An item of a node's set that could not be made, or was made without a part of it.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct LeftOut {
    /// None: whoever asks may not know it.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub node: Option<String>,
    /// What it is, such as `call`.
    pub item: String,
    pub why: String,
}

/// One controller, asked about one object.
#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Asked {
    pub controller: String,
    /// What it decided last for the object, where that still holds.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last: Option<Last>,
    pub now: Says,
    pub words: String,
}

/// A decision that was stored.
#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Last {
    pub index: Index,
    pub at: i64,
    pub reason: String,
}

/// A controller's answer. Asking writes nothing.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Says {
    Nothing { why: String },
    /// The first of `until` that comes ends the wait.
    Waits { why: String, until: Vec<WaitsFor> },
    Decides { reason: String },
    /// It would decide this, and has decided as often as it may: `budget` times, and once more for
    /// each `refill_ms`. It does so at `until`.
    Held { until: i64, budget: u32, refill_ms: i64, reason: String },
    /// It works at an outside system, step by step.
    Steps { system: String, why: String },
    /// It could not be asked, or its answer was not one.
    Failed { why: String },
    /// This release does not have its code, so it decides nothing.
    NotBuilt,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum WaitsFor {
    /// In milliseconds on this clock.
    Time { at: i64, clock: Clock },
    /// That a node is heard, falls silent, or has applied what it was sent. None: some node, that
    /// whoever asks has nothing on.
    Node {
        #[serde(default, skip_serializing_if = "Option::is_none")]
        name: Option<String>,
    },
    /// That an object is there, or changes. None: whoever asks may not read it.
    Row {
        #[serde(default, skip_serializing_if = "Option::is_none")]
        kind: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        name: Option<String>,
    },
    /// That some node has room for this much memory and this much of volumes, in bytes.
    Room { memory: u64, volumes: u64 },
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
    pub objects: Vec<Then>,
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

/// What one controller says of one object now, and what it would say then, where they differ.
#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Then {
    pub tenant: String,
    pub kind: String,
    pub name: String,
    /// Of a workload, the node its instance is on.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub node: Option<String>,
    pub controller: String,
    pub now: Says,
    pub then: Says,
    pub words: String,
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
    /// The instance's generation now. A later one than `generation`: nothing more comes of this.
    pub newest: u64,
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
