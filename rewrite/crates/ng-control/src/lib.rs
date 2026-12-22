//! The controller runtime (ADR 0030). A function in `ng-decide` answers; the shell here reads for
//! it, writes for it and keeps its due times. What nodes report is held in memory here.
//!
//! This is the seam: the types a controller is written against. B1 fills the runtime.
#![forbid(unsafe_code)]

use ng_model::{Id, Raw, RowOp, State};
use ng_nodeproto::v1::Report;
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

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Clock {
    /// Counts while the control plane runs: its own waits.
    Running,
    /// Dates the outside world sets.
    Wall,
}

/// What the shell read at one index: the declared fields, and no other.
pub struct View<'a> {
    pub object: &'a Seen,
    /// The other declared objects, by kind.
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
    pub name: String,
    pub state: State,
    pub rev: u64,
    /// The declared object it is a decision about.
    pub target: Option<Id>,
    /// Every declared field by its name, with `None` where the object has no value of it. A name
    /// that is not here was not declared.
    pub fields: BTreeMap<String, Option<Raw>>,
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

/// The rows to write in one entry. The shell adds the request identity, the trigger and the read
/// point.
#[derive(Debug)]
pub struct Decision {
    /// Every object the answer rests on, at the revision seen; 0 for one that was not there.
    /// Admission refuses the decision when one is at another by then (D0101).
    pub reads: Vec<(Id, u64)>,
    pub rows: Vec<RowOp>,
    pub why: String,
}
