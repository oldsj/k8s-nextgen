//! controller:instances: one instance for each workload, on a node that has room for it, a new
//! generation when the workload needs one or the last ended, and its end when the workload goes.
//!
//! Nothing is decided about an instance while its node is not heard. That is not yet, after a start
//! of the control plane, until the node's first whole report, which says what runs there; or no
//! longer, once the node went silent. Both wait for the node, and neither starts anything: a
//! decision made without it would start a second copy, or count a failure that was none.
//!
//! A volume is fixed on a node with the first generation that mounts it, and from then on what mounts
//! it runs there and nowhere else. A workload that is held is taken off its node, and placed again
//! once its hold is lifted. A node that is removed, and `cut_off`, are later slices'.

use crate::copies::{Fact, runs};
use crate::times::Times;
use alloc::format;
use alloc::string::String;
use alloc::vec;
use alloc::vec::Vec;

/// What an instance may take beside its declared memory, for its sandbox. gVisor's own part was up to
/// 51 MiB, and moves with the kernel and with what starts at the same time (ADR 0013).
const SANDBOX: i64 = 64 << 20;
/// What its node is charged beside that: its supervisor, 2 MiB at most, and the secrets of two
/// executions, 4 at most.
const BESIDE: i64 = 8 << 20;
/// What a node keeps for its system at least, whatever it says it offers.
const NODE_KEEPS: i64 = 512 << 20;

/// What a placement gives an instance beside its declared memory, and what its node is charged. They
/// are worked out here alone, when it is placed, and kept in the placement: a release with other
/// figures changes no placement there is.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Sizes {
    /// The most that its sandbox may take, with all that runs in it.
    pub limit: i64,
    pub charge: i64,
}

pub fn sizes(memory: i64) -> Sizes {
    let limit = memory.saturating_add(SANDBOX);
    Sizes { limit, charge: limit.saturating_add(BESIDE) }
}

/// The workload, its instance and what nodes say, at one read point.
#[derive(Clone, Debug)]
pub struct View {
    pub name: String,
    /// False once it is deleted.
    pub live: bool,
    /// Its instance is stopped, and none is placed until this is lifted.
    pub held: bool,
    /// The facts a placement copies, as the workload has them now.
    pub facts: Vec<(String, Fact)>,
    pub memory: i64,
    /// Those it mounts.
    pub volumes: Vec<Volume>,
    pub instance: Option<Instance>,
    /// Every node of the cluster.
    pub nodes: Vec<Node>,
}

#[derive(Clone, Debug)]
pub struct Volume {
    pub name: String,
    pub bytes: i64,
    /// The node it is fixed on. None: it is on none yet.
    pub node: Option<String>,
    /// That node says that an instance has it, and it is not this workload's.
    pub in_use: bool,
}

#[derive(Clone, Debug)]
pub struct Instance {
    /// Its identity, whose last bytes are random ([`spread`]).
    pub id: [u8; 16],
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
    /// Its node is asked for it no longer, and may still be stopping it.
    Stopped,
    /// Its workload is held, and nothing of it is on its node.
    Held,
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
    pub charged: i64,
    /// The room its volume group may still be given.
    pub volumes: i64,
}

impl Node {
    /// Whether the workload could run there if the node had the memory.
    fn suits(&self) -> bool {
        self.runs_class && self.lacks.is_empty()
    }

    /// Whether it has this much, once this workload's placement there has ended.
    fn has(&self, need: Need) -> bool {
        self.free.saturating_add(self.charged) >= need.memory && (need.volumes == 0 || self.volumes >= need.volumes)
    }
}

/// What a node is asked for with a generation.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Need {
    /// What its node is charged, of memory ([`sizes`]).
    pub memory: i64,
    /// The size of the volumes that are on no node yet.
    pub volumes: i64,
}

impl View {
    pub fn need(&self) -> Need {
        let new = self.volumes.iter().filter(|x| x.node.is_none()).map(|x| x.bytes);
        Need { memory: sizes(self.memory).charge, volumes: new.fold(0, i64::saturating_add) }
    }

    /// The nodes its volumes are on, each once.
    fn homes(&self) -> Vec<&str> {
        let mut homes: Vec<&str> = self.volumes.iter().filter_map(|x| x.node.as_deref()).collect();
        homes.sort_unstable();
        homes.dedup();
        homes
    }

    /// The nodes that could be given its first generation if they are heard, or once they are.
    pub fn fits(&self) -> impl Iterator<Item = &Node> {
        let (need, homes) = (self.need(), self.homes());
        self.nodes.iter().filter(move |n| n.suits() && n.has(need) && homes.iter().all(|home| *home == n.name))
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
    /// How the current generation ended last, when the store does not have it yet.
    pub end: Option<Exit>,
    /// How often it ended that the store does not have: more than once where the node was cut off,
    /// and started again by itself what had ended.
    pub ends: i64,
    /// It has an execution of the current generation that has not ended.
    pub runs: bool,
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
    /// It was taken off its node, and may run again.
    Lifted,
}

/// What to write. The runtime makes the rows of it, with their identities. A generation that is
/// placed fixes the volumes that are on no node yet.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Act {
    /// The instance and its first generation.
    Place { node: String },
    /// The next generation on the same node, in place of the current one.
    Next { reason: Reason, failures: i64 },
    /// The end, and when the next generation is due.
    Backoff { failures: i64, wait_ms: i64, due_ms: i64 },
    /// Its node runs the generation again by itself: how it ended is stored, and nothing starts.
    Runs { failures: i64 },
    /// The end of a job that did its work.
    Done,
    /// The failures in a row are forgotten.
    Reset,
    /// The node is asked for it no longer.
    Withdraw,
    /// Nothing of it is left on its node, and none is placed while it is held.
    Hold,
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
    /// Some node may be given this much, and could not before.
    Room(Need),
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

pub fn decide(v: &View, running: i64, times: &Times) -> Answer {
    let need = v.need();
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
    if let (Phase::Placed | Phase::Backoff, Some(end)) = (i.phase, seen.end) {
        return ended(v, i, seen, end, running, times);
    }
    let elsewhere = v.homes().into_iter().find(|home| *home != i.node);
    let leaves = if !v.live {
        Some("is deleted".into())
    } else if let Some(home) = elsewhere {
        Some(format!("mounts a volume that is on {home}"))
    } else {
        (v.held && !matches!(i.phase, Phase::Done | Phase::Held)).then(|| "is held".into())
    };
    if let Some(why) = leaves {
        return if !matches!(i.phase, Phase::Stopped | Phase::Held) {
            Answer::Do(Act::Withdraw, format!("{} {why}: generation {g} is taken off {}", v.name, i.node))
        } else if seen.current && !seen.here {
            let act = if v.live && elsewhere.is_none() { Act::Hold } else { Act::Remove };
            Answer::Do(act, format!("{} {why}, and nothing of it is left on {}", v.name, i.node))
        } else {
            // Once the set is applied, what is left to come is that the node has none of it.
            let applied = (!seen.current).then_some(Until::Applied);
            Answer::Wait(applied.into_iter().chain([its_node()]).collect(), format!("{} {why}, and {} is stopping generation {g}", v.name, i.node))
        };
    }

    let next = |reason, failures, why: &str| {
        if !node.suits() {
            let lacks = if node.runs_class { node.lacks.join(", ") } else { "its class".into() };
            return Answer::Wait(vec![its_node()], format!("{}: {why}, and {} does not deliver {lacks}", v.name, i.node));
        }
        if !node.has(need) {
            let room = Until::Room(Need { memory: need.memory.saturating_sub(node.charged), ..need });
            return Answer::Wait(vec![room, its_node()], format!("{}: {why}, and {} has no room for generation {}", v.name, i.node, g + 1));
        }
        Answer::Do(Act::Next { reason, failures }, format!("{}: {why}: generation {} on {}", v.name, g + 1, i.node))
    };
    match i.phase {
        Phase::Held if v.held => return Answer::Nothing(format!("{} is held, and nothing of it runs", v.name)),
        Phase::Held | Phase::Stopped => return next(Reason::Lifted, 0, "it may run again"),
        Phase::Placed | Phase::Backoff | Phase::Done => {}
    }
    if !v.held && !i.placement.as_ref().is_some_and(|p| runs(p, &v.facts)) {
        return next(Reason::Revision, 0, "its revision needs a new generation");
    }
    match i.phase {
        Phase::Placed if i.failures == 0 => Answer::Nothing(format!("{}: generation {g} is placed on {}", v.name, i.node)),
        Phase::Placed => match seen.ready_since.map(|since| since.saturating_add(times.reset_after)) {
            Some(at) if at <= running => {
                Answer::Do(Act::Reset, format!("{}: generation {g} has been ready long enough to forget {} failures", v.name, i.failures))
            }
            Some(at) => Answer::Wait(vec![Until::Time(at)], format!("{}: its failures are forgotten once it has been ready for {} ms", v.name, times.reset_after)),
            None => Answer::Nothing(format!("{}: generation {g} is not ready, after {} failures in a row", v.name, i.failures)),
        },
        Phase::Backoff if seen.runs => {
            Answer::Do(Act::Runs { failures: i.failures }, format!("{}: {} runs generation {g} again by itself", v.name, i.node))
        }
        Phase::Backoff if i.due_ms > running => Answer::Wait(vec![Until::Time(i.due_ms)], format!("{}: the next generation waits for its backoff", v.name)),
        Phase::Backoff => next(Reason::Failure, i.failures, "its backoff is over"),
        Phase::Done | Phase::Stopped | Phase::Held => {
            Answer::Nothing(format!("{}: its work is done, and runs again when a revision needs a new generation", v.name))
        }
    }
}

/// How an execution ended, in words.
fn how(end: Exit) -> String {
    match end {
        Exit::Code(code) => format!("with code {code}"),
        Exit::Signal(signal) => format!("by signal {signal}"),
        Exit::Lost => "with its node's machine".into(),
    }
}

/// A workload that is on no node.
fn first(v: &View, need: Need) -> Answer {
    if !v.live {
        return Answer::Nothing(format!("{} is deleted, and nothing of it is left", v.name));
    }
    if v.held {
        return Answer::Nothing(format!("{} is held, and none is placed until that is lifted", v.name));
    }
    let homes = v.homes();
    if let [one, other, ..] = homes.as_slice() {
        return Answer::Nothing(format!("{} mounts volumes on {one} and on {other}, and can run on only one node", v.name));
    }
    // What ran for a workload that is deleted may still be stopping, and writes there until then.
    if let Some(x) = v.volumes.iter().find(|x| x.in_use) {
        let nodes = homes.iter().map(|home| Until::Node((*home).into())).collect();
        return Answer::Wait(nodes, format!("{} waits for its volume {}: another instance has it still", v.name, x.name));
    }
    let fits = v.fits().filter(|n| matches!(n.state, NodeState::Heard(_)));
    // The node with the most room, the first by name among equals.
    if let Some(n) = fits.max_by(|a, b| a.free.cmp(&b.free).then_with(|| b.name.cmp(&a.name))) {
        return Answer::Do(Act::Place { node: n.name.clone() }, format!("{}: first placement, on {}", v.name, n.name));
    }
    // A home that is not in the cluster has no room, and has some when it is again.
    let nodes = v.nodes.iter().filter(|n| homes.iter().all(|home| *home == n.name)).map(|n| Until::Node(n.name.clone()));
    let on = homes.first().map(|home| format!(" to be {home}, where its volumes are, and")).unwrap_or_default();
    let why = format!("{} waits for a node{on} that is heard, runs its class, delivers what it asks for and has room for it", v.name);
    Answer::Wait([Until::Room(need)].into_iter().chain(nodes).collect(), why)
}

/// What the end of a placed generation comes to: a job that is done, or a failure and its wait. A
/// first failure that is a loss waits for nothing, since it says nothing against the application.
fn ended(v: &View, i: &Instance, seen: &Seen, end: Exit, running: i64, times: &Times) -> Answer {
    let g = i.generation;
    let failures = i.failures.saturating_add(seen.ends.max(1));
    if seen.runs {
        return Answer::Do(Act::Runs { failures }, format!("{}: generation {g} ended {}, and {} runs it again by itself", v.name, how(end), i.node));
    }
    if i.job && end == Exit::Code(0) {
        return Answer::Do(Act::Done, format!("{}: generation {g} did its work", v.name));
    }
    let wait_ms = if failures == 1 && end == Exit::Lost { 0 } else { spread(backoff(failures, times), &i.id) };
    let why = format!("{}: generation {g} ended {}; {failures} in a row, the next in {wait_ms} ms", v.name, how(end));
    Answer::Do(Act::Backoff { failures, wait_ms, due_ms: running.saturating_add(wait_ms) }, why)
}

fn backoff(failures: i64, times: &Times) -> i64 {
    let mut wait = times.backoff_first;
    for _ in 1..failures {
        if wait >= times.backoff_last {
            break;
        }
        wait = wait.saturating_mul(2);
    }
    wait.min(times.backoff_last)
}

/// A wait made up to a quarter longer, by the instance's identity: instances that ended together do
/// not all start together again, and the same instance waits the same each time.
pub fn spread(wait_ms: i64, instance: &[u8; 16]) -> i64 {
    let part = i64::from(u16::from_be_bytes([instance[14], instance[15]]));
    wait_ms.saturating_add(wait_ms.saturating_mul(part) / (4 * i64::from(u16::MAX)))
}

/// The room a volume group may still be given: what the node says is free, and no more than the
/// whole of it less what the volumes fixed there declare, since one that is not made yet takes none.
pub fn group_free(used: i64, free: i64, fixed: i64) -> i64 {
    free.min(used.saturating_add(free).saturating_sub(fixed)).max(0)
}

/// Whether the store has all it will ever have of an end, so that the node may be told so. `now`
/// is the instance as the store has it, None when it is gone. An end of the current generation is
/// held by the row that counts its execution; of any other, nothing is left to hold it.
pub fn end_is_settled(now: Option<EndHolder<'_>>, generation: i64, execution: &str) -> bool {
    now.is_none_or(|i| !i.on_this_node || !i.asked || i.generation != generation || i.counts(execution))
}

/// An instance's row, as much of it as says whether it holds an end.
#[derive(Clone, Copy, Debug)]
pub struct EndHolder<'a> {
    /// The node that tells the end is the one the instance is placed on: another's word about it
    /// counts for nothing.
    pub on_this_node: bool,
    /// Its phase is `Placed` or `Backoff`: the generation may end once more.
    pub asked: bool,
    pub generation: i64,
    /// The executions of that generation whose ends are counted, as `last_end` has them.
    pub counted: &'a str,
}

impl EndHolder<'_> {
    fn counts(&self, execution: &str) -> bool {
        counts(self.counted, execution)
    }
}

/// Whether a list of executions, as `last_end` has them, names this one.
pub fn counts(counted: &str, execution: &str) -> bool {
    counted.split(' ').any(|c| c == execution)
}
