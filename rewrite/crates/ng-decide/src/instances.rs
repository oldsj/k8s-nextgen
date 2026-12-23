//! controller:instances: one instance for each workload, on a node that has room for it, a new
//! generation when the workload needs one or the last ended, and its end when the workload goes.
//!
//! Nothing is decided about an instance while its node is not heard. That is not yet, after a start
//! of the control plane, until the node's first whole report, which says what runs there; or no
//! longer, once the node went silent. Both wait for the node, and neither starts anything: a
//! decision made without it would start a second copy, or count a failure that was none.
//!
//! B1's part. A hold, a node that is removed, volumes and `cut_off` are later slices'.

use crate::outcomes::{Fact, runs};
use alloc::format;
use alloc::string::String;
use alloc::vec;
use alloc::vec::Vec;

/// What an instance is charged beside its declared memory: its sandbox and supervisor.
pub const PER_INSTANCE: i64 = 32 << 20;
/// What a node keeps for its system at least, whatever it says it offers.
const NODE_KEEPS: i64 = 512 << 20;

/// The wait before a generation that follows a failure: doubling from the first to the second.
const BACKOFF_FIRST: i64 = 5_000;
const BACKOFF_LAST: i64 = 300_000;
/// How long an instance is ready before its failures in a row are forgotten.
const RESET_AFTER: i64 = 600_000;

/// The workload, its instance and what nodes say, at one read point.
#[derive(Clone, Debug)]
pub struct View {
    pub name: String,
    /// False once it is deleted.
    pub live: bool,
    /// The facts a placement copies, as the workload has them now.
    pub facts: Vec<(String, Fact)>,
    pub memory: i64,
    pub instance: Option<Instance>,
    /// Every node of the cluster.
    pub nodes: Vec<Node>,
}

#[derive(Clone, Debug)]
pub struct Instance {
    pub node: String,
    pub generation: i64,
    pub phase: Phase,
    pub failures: i64,
    /// In a backoff: when it ends, on the running clock.
    pub due_ms: i64,
    /// The current generation's facts. None: it has been taken off its node.
    pub placement: Option<Vec<(String, Fact)>>,
    /// Whether that generation is a job, which is done when it ends with 0.
    pub job: bool,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Phase {
    Placed,
    Backoff,
    Done,
    /// Its workload is deleted, and its node is asked for it no longer.
    Stopped,
}

#[derive(Clone, Debug)]
pub struct Node {
    pub name: String,
    pub state: NodeState,
    /// Whether it runs the class the workload asks for.
    pub runs_class: bool,
    /// What the workload asks for that the node does not deliver.
    pub lacks: Vec<String>,
    /// The memory it may still be given ([`free`]).
    pub free: i64,
    /// What of that memory this workload's placement there is charged.
    pub held: i64,
}

impl Node {
    /// Whether the workload could run there if the node had the memory.
    fn suits(&self) -> bool {
        self.runs_class && self.lacks.is_empty()
    }

    /// Whether it has this much, once this workload's placement there has ended.
    fn has(&self, need: i64) -> bool {
        self.free.saturating_add(self.held) >= need
    }
}

#[derive(Clone, Debug)]
pub enum NodeState {
    /// Not since the control plane started.
    NotYet,
    /// With what it says of this workload's instance. None: the instance is not on this node.
    Heard(Option<Seen>),
    /// It was heard, and its session is over.
    Silent,
}

/// What a node says of one instance in its current session.
#[derive(Clone, Debug)]
pub struct Seen {
    /// The set the node has applied is what the store has asked of it since the instance's row was
    /// last written.
    pub current: bool,
    /// It has an execution of the instance, of any generation, in any phase.
    pub here: bool,
    /// Since when, on the running clock, every port of the current generation answers.
    pub ready_since: Option<i64>,
    /// How the current generation ended, when the store does not have it yet.
    pub end: Option<Exit>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Exit {
    Code(u8),
    Signal(u8),
    /// Its supervisor was lost with the status, as when the machine goes down.
    Lost,
}

/// Why a generation was made, as the placement's `reason` has it.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Reason {
    /// The one before it ended. How is in the instance's `last_end`.
    Failure,
    Revision,
}

/// What to write. The runtime makes the rows of it, with their identities.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Act {
    /// The instance and its first generation.
    Place { node: String },
    /// The next generation on the same node, in place of the current one.
    Next { reason: Reason, failures: i64 },
    /// The end, and when the next generation is due.
    Backoff { failures: i64, wait_ms: i64, due_ms: i64 },
    /// The end of a job that did its work.
    Done,
    /// The failures in a row are forgotten.
    Reset,
    /// The node is asked for it no longer.
    Withdraw,
    /// Nothing of it is left.
    Remove,
}

/// What ends a wait. What a controller declares that it reads ends every wait too, when it changes.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Until {
    /// A time on the running clock.
    Time(i64),
    /// The node with this name is heard, or no longer is.
    Node(String),
    /// The instance's node has applied what the store asked of it when the instance's row was last
    /// written.
    Applied,
    /// Some node may be given this much memory, and could not before.
    Room(i64),
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Answer {
    Nothing(String),
    /// Ask again when the first of these comes.
    Wait(Vec<Until>, String),
    Do(Act, String),
}

/// The memory a node may still be given: what it offers, less what it must keep, times what its
/// object allows (in tenths), less what its placements are charged.
pub fn free(offered: i64, kept: i64, allowed_tenths: i64, charged: i64) -> i64 {
    let offered = offered.min(offered.saturating_add(kept).saturating_sub(NODE_KEEPS)).max(0);
    (offered.saturating_mul(allowed_tenths) / 10).saturating_sub(charged)
}

pub fn decide(v: &View, running: i64) -> Answer {
    let need = v.memory.saturating_add(PER_INSTANCE);
    let Some(i) = &v.instance else { return first(v, need) };
    let g = i.generation;
    let Some(node) = v.nodes.iter().find(|n| n.name == i.node) else {
        return Answer::Nothing(format!("{}: node {} is not in the cluster, and nothing is decided for generation {g}", v.name, i.node));
    };
    let its_node = || Until::Node(i.node.clone());
    let seen = match &node.state {
        NodeState::Heard(Some(seen)) => seen,
        NodeState::NotYet | NodeState::Heard(None) => {
            return Answer::Wait(vec![its_node()], format!("{}: node {} has not been heard yet, and nothing is decided for it until it is", v.name, i.node));
        }
        NodeState::Silent => {
            return Answer::Wait(vec![its_node()], format!("{}: node {} is silent, and nothing is decided for it until it is heard again", v.name, i.node));
        }
    };
    // An end is stored before anything else is asked, of a deleted workload too: its node tells it
    // until it is.
    if let (Phase::Placed, Some(end)) = (i.phase, seen.end) {
        return ended(v, i, end, running);
    }
    if !v.live {
        return if i.phase != Phase::Stopped {
            Answer::Do(Act::Withdraw, format!("{} is deleted: generation {g} is taken off {}", v.name, i.node))
        } else if seen.current && !seen.here {
            Answer::Do(Act::Remove, format!("{} is deleted, and nothing of it is left on {}", v.name, i.node))
        } else {
            // Once the set is applied, what is left to come is that the node has none of it.
            let applied = (!seen.current).then_some(Until::Applied);
            Answer::Wait(applied.into_iter().chain([its_node()]).collect(), format!("{} is deleted, and {} is stopping generation {g}", v.name, i.node))
        };
    }

    let next = |reason, failures, why: &str| {
        if !node.suits() {
            let lacks = if node.runs_class { node.lacks.join(", ") } else { "its class".into() };
            return Answer::Wait(vec![its_node()], format!("{}: {why}, and {} does not deliver {lacks}", v.name, i.node));
        }
        if !node.has(need) {
            let room = Until::Room(need.saturating_sub(node.held));
            return Answer::Wait(vec![room, its_node()], format!("{}: {why}, and {} has no room for generation {} of {need} bytes", v.name, i.node, g + 1));
        }
        Answer::Do(Act::Next { reason, failures }, format!("{}: {why}: generation {} on {}", v.name, g + 1, i.node))
    };
    if !i.placement.as_ref().is_some_and(|p| runs(p, &v.facts)) {
        return next(Reason::Revision, 0, "its revision needs a new generation");
    }
    match i.phase {
        Phase::Placed if i.failures == 0 => Answer::Nothing(format!("{}: generation {g} is placed on {}", v.name, i.node)),
        Phase::Placed => match seen.ready_since.map(|since| since.saturating_add(RESET_AFTER)) {
            Some(at) if at <= running => {
                Answer::Do(Act::Reset, format!("{}: generation {g} has been ready long enough to forget {} failures", v.name, i.failures))
            }
            Some(at) => Answer::Wait(vec![Until::Time(at)], format!("{}: its failures are forgotten once it has been ready for {RESET_AFTER} ms", v.name)),
            None => Answer::Nothing(format!("{}: generation {g} is not ready, after {} failures in a row", v.name, i.failures)),
        },
        Phase::Backoff if i.due_ms > running => Answer::Wait(vec![Until::Time(i.due_ms)], format!("{}: the next generation waits for its backoff", v.name)),
        Phase::Backoff => next(Reason::Failure, i.failures, "its backoff is over"),
        Phase::Done | Phase::Stopped => Answer::Nothing(format!("{}: its work is done, and runs again when a revision needs a new generation", v.name)),
    }
}

/// A workload that is on no node.
fn first(v: &View, need: i64) -> Answer {
    if !v.live {
        return Answer::Nothing(format!("{} is deleted, and nothing of it is left", v.name));
    }
    let fits = v.nodes.iter().filter(|n| matches!(n.state, NodeState::Heard(_)) && n.suits() && n.has(need));
    // The node with the most room, the first by name among equals.
    if let Some(n) = fits.max_by(|a, b| a.free.cmp(&b.free).then_with(|| b.name.cmp(&a.name))) {
        return Answer::Do(Act::Place { node: n.name.clone() }, format!("{}: first placement, on {}", v.name, n.name));
    }
    let nodes = v.nodes.iter().map(|n| Until::Node(n.name.clone()));
    let why = format!("{} waits for a node that is heard, runs its class, delivers what it asks for and has {need} bytes of memory free", v.name);
    Answer::Wait([Until::Room(need)].into_iter().chain(nodes).collect(), why)
}

/// What the end of a placed generation comes to: a job that is done, or a failure and its wait. A
/// first failure that is a loss waits for nothing, since it says nothing against the application.
fn ended(v: &View, i: &Instance, end: Exit, running: i64) -> Answer {
    let g = i.generation;
    if i.job && end == Exit::Code(0) {
        return Answer::Do(Act::Done, format!("{}: generation {g} did its work", v.name));
    }
    let failures = i.failures.saturating_add(1);
    let wait_ms = if failures == 1 && end == Exit::Lost { 0 } else { backoff(failures) };
    let why = format!("{}: generation {g} ended ({end:?}); {failures} in a row, the next in {wait_ms} ms", v.name);
    Answer::Do(Act::Backoff { failures, wait_ms, due_ms: running.saturating_add(wait_ms) }, why)
}

fn backoff(failures: i64) -> i64 {
    let mut wait = BACKOFF_FIRST;
    for _ in 1..failures {
        if wait >= BACKOFF_LAST {
            break;
        }
        wait *= 2;
    }
    wait.min(BACKOFF_LAST)
}

/// Whether the store has all it will ever have of an end, so that the node may be told so. `now`
/// is the instance as the store has it, None when it is gone. An end of the current generation is
/// held by the row that names its execution; of any other, nothing is left to hold it.
pub fn end_is_settled(now: Option<EndHolder<'_>>, generation: i64, execution: &str) -> bool {
    now.is_none_or(|i| !i.on_this_node || !i.placed || i.generation != generation || i.last_end == Some(execution))
}

/// An instance's row, as much of it as says whether it holds an end.
#[derive(Clone, Copy, Debug)]
pub struct EndHolder<'a> {
    /// The node that tells the end is the one the instance is placed on: another's word about it
    /// counts for nothing.
    pub on_this_node: bool,
    /// Its phase is `Placed`: the end of that generation is not known yet.
    pub placed: bool,
    pub generation: i64,
    /// The execution its `last_end` names.
    pub last_end: Option<&'a str>,
}
