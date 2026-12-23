//! The controller runtime (ADR 0030). A function in `ng-decide` answers; the shell here reads for
//! it, writes for it and keeps its due times. What nodes report is held in memory here.
//!
//! This is the seam: the types a controller is written against. B1 fills the runtime. What a
//! controller may read, and when it runs, is its `ng_kinds::Declaration`; what it writes goes
//! through `ng_admission::Admission::decide` and no other way.
#![forbid(unsafe_code)]

// A crate that holds a controller names this crate for them: it may not name admission.
pub use ng_admission::DecisionRow;
pub use ng_kinds::Clock;

use ng_model::{Id, Index, Read, State};
use ng_nodeproto::v1::Report;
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
    /// Each node's last report in its current session. A node that is not here has not been heard
    /// since the control plane started, or has been silent past its session's end.
    pub nodes: &'a BTreeMap<Id, Report>,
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
    /// The declared object it is a decision about.
    pub target: Option<Id>,
    /// Every declared field by its name, in its kind's shape at the read point and in the form
    /// `DecisionRow` takes; `null` where the object has no value of it. A name that is not here
    /// was not declared.
    pub fields: Map<String, Json>,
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
