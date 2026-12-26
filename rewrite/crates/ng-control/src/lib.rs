//! The controller runtime (ADR 0030). A function in `ng-decide` answers; the shell here reads for
//! it, writes for it and keeps what it waits for. What nodes report is held in memory here.
//!
//! This file is the types a controller is written against, and [`Control`] is the runtime. What a
//! controller may read, and when it runs, is its `ng_kinds::Declaration`; what it writes goes
//! through `ng_admission::Admission::decide` and no other way. The crate that holds a controller
//! hands it to [`Control::new`], so the runtime knows none by name.
#![forbid(unsafe_code)]

pub mod address;
mod backups;
mod diagnoses;
mod instances;
mod fit;
mod inquiry;
mod outcomes;
mod paths;
mod room;
mod runtime;
mod steps;
mod store;
mod told;
mod turns;
mod view;
mod waits;

// A crate that holds a controller names this crate for them: it may not name admission.
pub use ng_admission::{Admission, Begun, DecisionRow, Make, Members, Own, Refused, SIGN_IN_KEY, content_bytes, rev_text, time, time_ms};
pub use ng_decide::times::Times;
pub use diagnoses::volume_reason;
pub use fit::meant;
pub use instances::user;
pub use ng_kinds::Clock;
pub use backups::{backup_why, no_backup};
pub use inquiry::{Inquiry, Last, Side};
pub use runtime::{Asked, Clocks, Control, STALE, Says, Standing, Standings, Stopped};
pub use store::{Look, Named, Refs, Watched, Written};
pub use told::{BackupAsk, LeftOut, NodeForm, NotHeld, Suppose};
pub use view::{NodeNow, View, VolumeNow};

use ng_model::{Id, Index, Read, State};
use ng_nodeproto::v1::{End, ExecId, ExecState};
use serde_json::{Map, Value as Json, json};
use std::collections::BTreeMap;
use std::pin::Pin;
use std::sync::{Arc, Mutex, PoisonError};

/// The controllers this crate holds.
pub fn controllers() -> Vec<Box<dyn Controller>> {
    vec![Box::new(instances::Instances), Box::new(diagnoses::Diagnoses), Box::new(outcomes::Outcomes), Box::new(backups::Backups)]
}

/// A controller's code. It holds no state.
pub trait Controller: Send + Sync {
    /// The name of its declaration, the store's object of the kind `controller` (`ng-kinds`):
    /// what it acts on, reads, observes and writes, its due times and its budget. The runtime
    /// invokes it by that and gives it nothing more. There is no second declaration in code.
    fn name(&self) -> &'static str;
    /// The answer for the view's object, from what the view holds and nothing else.
    fn decide(&self, view: &View<'_>, now: Now) -> Answer;
}

/// A system outside the cluster, as a controller's declaration names it in `checks`. The crate that
/// speaks with it holds this and hands it to [`Control::new`]; the runtime alone asks it, for a
/// controller that answered [`Answer::Step`].
pub trait System: Send + Sync {
    fn name(&self) -> &'static str;
    /// Takes one step for an object, and gives what the system said. It is safe to repeat, since one
    /// that was lost is taken again, and the runtime ends it when it takes too long. No secret's
    /// value is in either: the system reads a credential itself.
    fn take(&self, object: Id, step: Json) -> Pin<Box<dyn Future<Output = Json> + Send + '_>>;
}

/// The last step of an object with an outside system, and what came of it. It is in memory alone:
/// what has to outlive the control plane, and cannot be seen again outside, is written by a decision
/// before the next step.
#[derive(Clone, Debug)]
pub struct Took {
    pub step: Json,
    /// What the system said, or why it said nothing ([`Took::unanswered`]).
    pub said: Json,
    /// When, on the running clock.
    pub at: i64,
}

impl Took {
    /// Why nothing was said. What came of the step is then not known.
    pub fn unanswered(&self) -> Option<&str> {
        self.said["unanswered"].as_str()
    }
}

/// What stands for the answer of a system that gave none.
pub fn unanswered(why: &str) -> Json {
    json!({ "unanswered": why })
}

/// Whether a node is heard, on the running clock.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum NodeState {
    /// Not since the control plane started. What runs there is not known.
    NotYet,
    /// Its session is open, and it has said what it runs.
    Heard { since: i64 },
    /// It was heard, and its session is over.
    Silent { since: i64 },
    /// It was removed. It is charged with nothing and offered to nobody, and what is about it is no
    /// other node's.
    Gone,
}

/// What a node that is heard says of one instance.
#[derive(Clone, Debug)]
pub struct Said {
    /// Of any generation, in any phase.
    pub executions: Vec<ExecState>,
    /// Those the store does not hold yet, the oldest first.
    pub ends: Vec<End>,
    /// The set the node has applied is what the store asked of it when the instance's row was last
    /// written, or later.
    pub current: bool,
    /// Of each execution among these, what is known beside its last report.
    pub kept: BTreeMap<ExecId, Kept>,
}

/// What of an execution is kept from one report to the next.
#[derive(Clone, Copy, Debug)]
pub struct Kept {
    /// How long it was ready without a break, at most, as far as that was heard.
    pub ready_ms: Option<i64>,
    /// How many of its children the kernel ended for memory.
    pub killed: u32,
    /// When that rose last, on the running clock. None: it has not since it was first heard of.
    pub killed_at: Option<i64>,
    /// When it was first heard of, since the control plane started.
    pub first: i64,
    /// Since when it runs, and since when it is ready, on the running clock. None: it does not, or is
    /// not. The longer a report takes to come, the later it dates both. One that dates them earlier
    /// than the last moves neither: it is no news, so whoever waits for a time counted from here
    /// would not be asked when the earlier one came. One that dates them later does, for a break that
    /// no report told of, and a wait that ends too early only asks once more.
    pub runs_since: Option<i64>,
    pub ready_since: Option<i64>,
}

/// Why an invocation fails whatever its controller answers: it read something it does not declare,
/// or the store could not be read.
#[derive(Debug, Default)]
pub(crate) struct Undeclared(Mutex<Option<String>>);

impl Undeclared {
    pub fn note(&self, what: impl FnOnce() -> String) {
        self.fault(|| format!("it read {}, which it does not declare", what()));
    }

    pub fn fault(&self, why: impl FnOnce() -> String) {
        self.0.lock().unwrap_or_else(PoisonError::into_inner).get_or_insert_with(why);
    }

    pub fn take(&self) -> Option<String> {
        self.0.lock().unwrap_or_else(PoisonError::into_inner).take()
    }
}

/// One object, as much of it as the controller declared.
#[derive(Clone, Debug)]
pub struct Seen {
    pub id: Id,
    pub tenant: Id,
    /// Its kind's name: a declaration may act on several kinds, or on every declared one.
    pub kind: String,
    pub name: String,
    pub state: State,
    pub rev: u64,
    /// The entry that wrote this revision.
    pub index: Index,
    /// The declared object it is a decision about.
    pub target: Option<Id>,
    /// Every declared field by its name, in its kind's shape at the read point and in the form
    /// `DecisionRow` takes; `null` where the object has no value of it.
    fields: Map<String, Json>,
    /// Where a read of any other is noted. None: this is no controller's, and shows every field.
    undeclared: Option<Arc<Undeclared>>,
}

impl Seen {
    pub fn live(&self) -> bool {
        self.state == State::Live
    }

    /// The fields that were declared, by name.
    pub fn fields(&self) -> &Map<String, Json> {
        &self.fields
    }

    /// A field's value, `null` where the object has none. In a controller's view a read of a field
    /// it does not declare gives `null` too, and fails the invocation.
    pub fn value(&self, field: &str) -> &Json {
        if let (None, Some(u)) = (self.fields.get(field), &self.undeclared) {
            u.note(|| format!("{}.{field}", self.kind));
        }
        self.fields.get(field).unwrap_or(&Json::Null)
    }

    pub fn text(&self, field: &str) -> &str {
        self.value(field).as_str().unwrap_or_default()
    }

    pub fn int(&self, field: &str) -> i64 {
        self.value(field).as_i64().unwrap_or_default()
    }
}

/// Whether this provider vouches for a sign-in: it is declared, has the issuer that the sign-in names,
/// and was there when the sign-in was made. An identity begins with the time it was made at, 48 bits
/// of milliseconds, on the one clock of the store's commits. A sign-in is made after its provider, and
/// may be of the same millisecond. An edit leaves the provider's identity as it is.
pub fn vouches(provider: &Seen, sign_in: &Seen) -> bool {
    provider.live() && provider.text("issuer") == sign_in.text("issuer") && provider.id.0[..6] <= sign_in.id.0[..6]
}

/// An identity as every reply has it.
pub fn id_text(id: Id) -> String {
    let h: String = id.0.iter().map(|b| format!("{b:02x}")).collect();
    format!("{}-{}-{}-{}-{}", &h[0..8], &h[8..12], &h[12..16], &h[16..20], &h[20..32])
}

pub fn parse_id(s: &str) -> Option<Id> {
    serde_json::from_value(Json::String(s.replace('-', ""))).ok()
}

/// Both clocks when the view was read, in milliseconds, as the store's entries have them.
#[derive(Clone, Copy, Debug)]
pub struct Now {
    pub wall: i64,
    pub running: i64,
}

/// What ends a wait. It is something still to come: an answer that waits for what has come already
/// is a fault of the controller, and fails.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Until {
    Time { at: i64, clock: Clock },
    /// The node's state changes: it is heard, or no longer is.
    Node(Id),
    /// What the node has applied is what the store asked of it at this index, or later.
    Applied { node: Id, at: Index },
    /// The object changes in any way, or a row about it does.
    Row(Id),
    /// What some node may still be given rises to this much memory, and this much for volumes,
    /// from less.
    Room { memory: u64, volumes: u64 },
}

/// What a controller says for an object. Each comes with why, for `explain`. After any of them a
/// change of what the controller declares that it reads or observes asks it again.
#[derive(Debug)]
pub enum Answer {
    Nothing { why: String },
    /// Ask it again when the first of these comes, and for nothing else.
    Wait { until: Vec<Until>, why: String },
    Write(Decision),
    /// The one next step with an outside system that its declaration checks. The runtime takes it
    /// beside its questions, and then asks again whatever was said ([`View::took`]). The same step
    /// again is taken after a pause, which grows; another one at once.
    Step { system: &'static str, step: Json, why: String },
}

/// What a controller itself knows of an `ng_admission::Decision`, by the same names and types.
/// The shell adds the rest: the controller's name, the revision of the declaration it ran under,
/// the view's object as the target, that object's tenant, and the view's read point.
#[derive(Clone, Debug)]
pub struct Decision {
    /// Why, for `explain` and the store's record of the decision.
    pub reason: String,
    /// Every object the answer rests on, at the revision seen; 0 for one that was not there.
    /// Admission refuses the decision when one is at another by then (D0101).
    pub reads: Vec<Read>,
    pub rows: Vec<DecisionRow>,
    /// The controller's own secrets that this makes a version of. A row names the version as
    /// `{"own": NAME}` where its number goes.
    pub own: Vec<Own>,
}
