//! The controller runtime (ADR 0030). A function in `ng-decide` answers; the shell here reads for
//! it, writes for it and keeps its due times. What nodes report is held in memory here.
//!
//! This file is the types a controller is written against, and [`Control`] is the runtime. What a
//! controller may read, and when it runs, is its `ng_kinds::Declaration`; what it writes goes
//! through `ng_admission::Admission::decide` and no other way.
#![forbid(unsafe_code)]

pub mod address;
mod diagnoses;
mod instances;
mod runtime;
mod store;

// A crate that holds a controller names this crate for them: it may not name admission.
pub use ng_admission::{DecisionRow, Refused};
pub use instances::user;
pub use ng_kinds::Clock;
pub use runtime::{Control, STALE};
pub use store::{Look, Watched};

use ng_model::{Id, Index, Read, State};
use ng_nodeproto::v1::{End, ExecId, Report};
use serde_json::{Map, Value as Json};
use std::collections::BTreeMap;

/// A controller's code. It holds no state.
pub trait Controller: Send + Sync {
    /// The name of its declaration, the store's object of the kind `controller` (`ng-kinds`):
    /// what it acts on, reads, observes and writes, its due times and its budget. The runtime
    /// invokes it by that and gives it nothing more. There is no second declaration in code.
    fn name(&self) -> &'static str;
    /// The answer for `view.object`, from what the view holds and nothing else.
    fn decide(&self, view: &View<'_>, now: Now) -> Answer;
}

/// What the shell read at one index: what the declaration's `reads` and `observes` name, and
/// nothing else.
pub struct View<'a> {
    pub read_at: Index,
    pub object: &'a Seen,
    /// The other objects its reads lead to, by the name of their kind.
    pub rows: &'a BTreeMap<String, Vec<Seen>>,
    /// What each node said last in its current session. A node that is not here has not been heard
    /// since the control plane started, or has been silent past its session's end.
    pub nodes: &'a BTreeMap<Id, Heard>,
    /// The ends nodes told that the store does not hold yet, each with the node that told it.
    pub ends: &'a BTreeMap<ExecId, (Id, End)>,
    /// Identities for the rows it inserts: the code itself makes nothing up.
    pub fresh: [Id; 2],
}

impl View<'_> {
    pub fn all(&self, kind: &str) -> &[Seen] {
        self.rows.get(kind).map_or(&[], Vec::as_slice)
    }

    /// The rows of a kind that are decisions about the object.
    pub fn its(&self, kind: &str) -> impl Iterator<Item = &Seen> {
        self.all(kind).iter().filter(|r| r.target == Some(self.object.id))
    }

    /// The node with a name.
    pub fn node(&self, name: &str) -> Option<&Seen> {
        self.all("node").iter().find(|n| n.name == name)
    }

    /// What the node with a name said last. An observation: the reads need not lead to the node.
    pub fn heard(&self, name: &str) -> Option<(Id, &Heard)> {
        self.nodes.iter().find(|(_, h)| h.name == name).map(|(id, h)| (*id, h))
    }
}

/// What a node said last.
#[derive(Clone, Debug)]
pub struct Heard {
    /// The node's.
    pub name: String,
    pub report: Report,
    /// When it came, on the running clock.
    pub came: i64,
    /// The set the node has applied is what the store asked of it at this index.
    pub matches: Index,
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
    /// `DecisionRow` takes; `null` where the object has no value of it. A name that is not here
    /// was not declared.
    pub fields: Map<String, Json>,
}

impl Seen {
    pub fn live(&self) -> bool {
        self.state == State::Live
    }

    pub fn value(&self, field: &str) -> &Json {
        self.fields.get(field).unwrap_or(&Json::Null)
    }

    pub fn text(&self, field: &str) -> &str {
        self.value(field).as_str().unwrap_or_default()
    }

    pub fn int(&self, field: &str) -> i64 {
        self.value(field).as_i64().unwrap_or_default()
    }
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

/// What a controller says for an object. Each comes with why, for `explain`.
#[derive(Debug)]
pub enum Answer {
    Nothing {
        why: String,
    },
    /// Invoke it again when a node says something new, or when a row changes that it reads by the
    /// path `all`. After any other answer such a change does not concern the object.
    Blocked {
        why: String,
    },
    /// Invoke it again at this time, or sooner when something it reads changes.
    Wait {
        until: i64,
        clock: Clock,
        why: String,
    },
    Write(Decision),
}

/// What a controller itself knows of an `ng_admission::Decision`, by the same names and types.
/// The shell adds the rest: the controller's name, the revision of the declaration it ran under,
/// the view's object as the target, that object's tenant, and the view's `read_at`.
#[derive(Clone, Debug)]
pub struct Decision {
    /// Why, for `explain` and the store's record of the decision.
    pub reason: String,
    /// Every object the answer rests on, at the revision seen; 0 for one that was not there.
    /// Admission refuses the decision when one is at another by then (D0101).
    pub reads: Vec<Read>,
    pub rows: Vec<DecisionRow>,
}
