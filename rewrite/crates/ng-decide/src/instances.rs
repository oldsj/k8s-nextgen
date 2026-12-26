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
//! once its hold is lifted. `cut_off` is a later slice's.
//!
//! **A node that was removed is told apart from every other by its identity,** also from the next one
//! of its name. What was on it is waited for no longer: its instance is placed on another node, and
//! keeps its identity and with it its address. Where a volume was fixed there the instance waits,
//! since the data is on that machine and nothing gives it up by itself.

use crate::copies::{Fact, runs};
use crate::times::{Times, said};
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
/// What no node delivers yet. Without it what runs on one node reaches nothing on another, so all
/// work is on one ([`Node::apart`]).
pub const PATH: &str = "a path between nodes";

/// What a placement gives an instance beside its declared memory, and what its node is charged. They
/// are worked out here alone, when it is placed, and kept in the placement: a release with other
/// figures changes no placement there is. A release with lower ones has [`Act::Settle`] go by the
/// placement's own `limit`, which its charge is never below, and changes the quota's copy of what is
/// charged beside the declared memory (`ng-admission`) with them.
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
    pub node: Option<On>,
    /// That node says that an instance has it, and it is not this workload's.
    pub in_use: bool,
}

/// A node that something refers to, which may have been removed since: it is one of the cluster's by
/// its identity alone, and its name is for words.
#[derive(Clone, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub struct On {
    pub id: [u8; 16],
    pub name: String,
}

#[derive(Clone, Debug)]
pub struct Instance {
    /// Its identity, whose last bytes are random ([`spread`]).
    pub id: [u8; 16],
    pub node: On,
    pub generation: i64,
    pub phase: Phase,
    pub failures: i64,
    /// In a backoff: when it ends, on the running clock.
    pub due_ms: i64,
    /// The current generation's facts. None: it has been taken off its node.
    pub placement: Option<Vec<(String, Fact)>>,
    /// The memory that generation declared.
    pub memory: i64,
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
    /// Its node was removed, and no other can take it yet.
    Waiting,
}

#[derive(Clone, Debug)]
pub struct Node {
    pub id: [u8; 16],
    pub name: String,
    pub state: NodeState,
    /// Whether it runs the class the workload asks for.
    pub runs_class: bool,
    /// What the workload asks for that the node does not deliver.
    pub lacks: Vec<String>,
    /// An instance or a volume is on another node, and none is on this one ([`PATH`]).
    pub apart: bool,
    /// The memory it may still be given ([`free`]).
    pub free: i64,
    /// What of that memory is charged for this workload's instance there.
    pub charged: i64,
    /// The room its volume group may still be given.
    pub volumes: i64,
}

impl Node {
    /// Whether the workload could run there if the node had the memory.
    fn delivers(&self) -> bool {
        self.runs_class && self.lacks.is_empty()
    }

    /// Whether it has this much, with what is charged for this workload's instance there.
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
    fn homes(&self) -> Vec<&On> {
        let mut homes: Vec<&On> = self.volumes.iter().filter_map(|x| x.node.as_ref()).collect();
        homes.sort_unstable();
        homes.dedup();
        homes
    }

    /// Whether a node was removed.
    fn gone(&self, on: &On) -> bool {
        self.nodes.iter().all(|n| n.id != on.id)
    }

    /// The nodes that could be given its first generation if they are heard, or once they are.
    pub fn fits(&self) -> impl Iterator<Item = &Node> {
        self.could().filter(|n| !n.apart)
    }

    /// Whether a node could be given it, were there a [`PATH`].
    pub fn is_apart(&self) -> bool {
        self.could().any(|n| n.apart)
    }

    fn could(&self) -> impl Iterator<Item = &Node> {
        let (need, homes) = (self.need(), self.homes());
        self.nodes.iter().filter(move |n| n.delivers() && n.has(need) && homes.iter().all(|home| home.id == n.id))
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
    /// It has one of another generation than the current, in any phase.
    pub older: bool,
    /// Since when, on the running clock, every port of the current generation answers.
    pub ready_since: Option<i64>,
    /// How the current generation ended last, when the store does not have it yet.
    pub end: Option<Exit>,
    /// How long it had run then.
    pub ran_ms: i64,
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
    /// It went with its machine: its node ended it for a shutdown, or its supervisor was lost with
    /// the status, and then nobody knows how long it had run, which is told as 0.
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
    /// Its node was removed.
    Lost,
}

/// What to write. The runtime makes the rows of it, with their identities. A generation that is
/// placed fixes the volumes that are on no node yet.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Act {
    /// The instance and its first generation, on the node with this identity.
    Place { node: [u8; 16] },
    /// The next generation of an instance whose node was removed, on this one.
    Again { node: [u8; 16], reason: Reason },
    /// It is on no node: its own was removed, and no other can take it.
    Leave,
    /// The next generation on the same node, in place of the current one. The node is charged this
    /// for it: what it needs, and no less than what is charged for the instance by now, since what ran
    /// before may run until the next one has started.
    Next { reason: Reason, failures: i64, charge: i64 },
    /// Nothing of another generation is left on its node, which is charged for the current one alone.
    Settle { charge: i64 },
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
    /// The node with this identity is heard, or no longer is.
    Node([u8; 16]),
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
    let answer = step(v, running, times);
    // What its node has of another generation is known once it has applied the set.
    let settles = |i: &Instance, n: &Node| i.placement.is_some() && n.id == i.node.id && n.charged > sizes(i.memory).charge && matches!(&n.state, NodeState::Heard(Some(seen)) if !seen.current);
    if !v.instance.as_ref().is_some_and(|i| v.nodes.iter().any(|n| settles(i, n))) {
        return answer;
    }
    match answer {
        Answer::Nothing(why) => Answer::Wait(vec![Until::Applied], why),
        Answer::Wait(until, why) => Answer::Wait(until.into_iter().chain([Until::Applied]).collect(), why),
        Answer::Do(..) => answer,
    }
}

fn step(v: &View, running: i64, times: &Times) -> Answer {
    let need = v.need();
    let Some(i) = &v.instance else { return first(v, need) };
    let g = i.generation;
    let Some(node) = v.nodes.iter().find(|n| n.id == i.node.id) else { return removed(v, i, need) };
    let its_node = || Until::Node(i.node.id);
    let seen = match &node.state {
        NodeState::Heard(Some(seen)) => seen,
        NodeState::NotYet | NodeState::Heard(None) => {
            return Answer::Wait(vec![its_node()], format!("{}: node {} has not been heard yet, and nothing is decided for it until it is", v.name, i.node.name));
        }
        NodeState::Silent => {
            return Answer::Wait(vec![its_node()], format!("{}: node {} is silent, and nothing is decided for it until it is heard again", v.name, i.node.name));
        }
    };
    // An end is stored before anything else is asked, of a deleted workload too: its node tells it
    // until it is.
    if let (Phase::Placed | Phase::Backoff, Some(end)) = (i.phase, seen.end) {
        return ended(v, i, seen, end, running, times);
    }
    let elsewhere = v.homes().into_iter().find(|home| home.id != i.node.id);
    let leaves = if !v.live {
        Some("is deleted".into())
    } else if let Some(home) = elsewhere {
        Some(format!("mounts a volume that is on {}", home.name))
    } else {
        (v.held && !matches!(i.phase, Phase::Done | Phase::Held)).then(|| "is held".into())
    };
    if let Some(why) = leaves {
        return if !matches!(i.phase, Phase::Stopped | Phase::Held) {
            Answer::Do(Act::Withdraw, format!("{} {why}: generation {g} is taken off {}", v.name, i.node.name))
        } else if seen.current && !seen.here {
            let act = if v.live && elsewhere.is_none() { Act::Hold } else { Act::Remove };
            Answer::Do(act, format!("{} {why}, and nothing of it is left on {}", v.name, i.node.name))
        } else {
            // Once the set is applied, what is left to come is that the node has none of it.
            let applied = (!seen.current).then_some(Until::Applied);
            Answer::Wait(applied.into_iter().chain([its_node()]).collect(), format!("{} {why}, and {} is stopping generation {g}", v.name, i.node.name))
        };
    }

    let next = |reason, failures, why: &str| {
        if !node.delivers() {
            let lacks = if node.runs_class { node.lacks.join(", ") } else { "its class".into() };
            return Answer::Wait(vec![its_node()], format!("{}: {why}, and {} does not deliver {lacks}", v.name, i.node.name));
        }
        if !node.has(need) {
            let room = Until::Room(Need { memory: need.memory.saturating_sub(node.charged), ..need });
            return Answer::Wait(vec![room, its_node()], format!("{}: {why}, and {} has no room for generation {}", v.name, i.node.name, g + 1));
        }
        let charge = need.memory.max(node.charged);
        Answer::Do(Act::Next { reason, failures, charge }, format!("{}: {why}: generation {} on {}", v.name, g + 1, i.node.name))
    };
    match i.phase {
        Phase::Held if v.held => return Answer::Nothing(format!("{} is held, and nothing of it runs", v.name)),
        // One that waits has a node that was removed, and does not come to this.
        Phase::Held | Phase::Stopped | Phase::Waiting => return next(Reason::Lifted, 0, "it may run again"),
        Phase::Placed | Phase::Backoff | Phase::Done => {}
    }
    let charge = sizes(i.memory).charge;
    if node.charged > charge && seen.current && !seen.older {
        return Answer::Do(Act::Settle { charge }, format!("{}: only generation {g} is left on {}, which is charged for that alone", v.name, i.node.name));
    }
    if !v.held && !i.placement.as_ref().is_some_and(|p| runs(p, &v.facts)) {
        return next(Reason::Revision, 0, "its revision needs a new generation");
    }
    match i.phase {
        Phase::Placed if i.failures == 0 => Answer::Nothing(format!("{}: generation {g} is placed on {}", v.name, i.node.name)),
        Phase::Placed => match seen.ready_since.map(|since| since.saturating_add(times.reset_after)) {
            Some(at) if at <= running => {
                Answer::Do(Act::Reset, format!("{}: generation {g} has been ready long enough to forget {} failures", v.name, i.failures))
            }
            Some(at) => Answer::Wait(vec![Until::Time(at)], format!("{}: its failures are forgotten once it has been ready for {}", v.name, said(times.reset_after))),
            None => Answer::Nothing(format!("{}: generation {g} is not ready, after {} failures in a row", v.name, i.failures)),
        },
        Phase::Backoff if seen.runs => {
            Answer::Do(Act::Runs { failures: i.failures }, format!("{}: {} runs generation {g} again by itself", v.name, i.node.name))
        }
        Phase::Backoff if i.due_ms > running => Answer::Wait(vec![Until::Time(i.due_ms)], format!("{}: the next generation waits for its backoff", v.name)),
        Phase::Backoff => next(Reason::Failure, i.failures, "its backoff is over"),
        Phase::Done | Phase::Stopped | Phase::Held | Phase::Waiting => {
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
    match place(v, need) {
        Place::On(n) => Answer::Do(Act::Place { node: n.id }, format!("{}: first placement, on {}", v.name, n.name)),
        Place::Never(why) => Answer::Nothing(why),
        Place::Later(until, why) => Answer::Wait(until, why),
    }
}

/// A workload whose instance was on a node that was removed. Its agent stops what it runs, now or
/// once it is heard, and nothing that it says is believed: so none of that is waited for.
fn removed(v: &View, i: &Instance, need: Need) -> Answer {
    let was = format!("{}: its node {} was removed", v.name, i.node.name);
    if !v.live {
        return Answer::Do(Act::Remove, format!("{} is deleted, and its node {} was removed", v.name, i.node.name));
    }
    let same = i.placement.as_ref().is_some_and(|p| runs(p, &v.facts));
    if v.held {
        return if matches!(i.phase, Phase::Done | Phase::Held) {
            Answer::Nothing(format!("{} is held, and nothing of it runs", v.name))
        } else {
            Answer::Do(Act::Hold, format!("{was}, and it is held"))
        };
    }
    if i.phase == Phase::Done && same {
        return Answer::Nothing(format!("{}: its work is done, and runs again when a revision needs a new generation", v.name));
    }
    let leaves = |why: &str| Answer::Do(Act::Leave, format!("{was}: {why}"));
    match place(v, need) {
        Place::On(n) => {
            let reason = match i.phase {
                Phase::Done => Reason::Revision,
                Phase::Held => Reason::Lifted,
                Phase::Placed | Phase::Backoff | Phase::Stopped | Phase::Waiting => Reason::Lost,
            };
            Answer::Do(Act::Again { node: n.id, reason }, format!("{was}: generation {} on {}", i.generation + 1, n.name))
        }
        Place::Never(why) if i.phase == Phase::Waiting => Answer::Nothing(why),
        Place::Later(until, why) if i.phase == Phase::Waiting => Answer::Wait(until, why),
        Place::Never(why) | Place::Later(_, why) => leaves(&why),
    }
}

/// Where a workload that is on no node may go.
enum Place<'a> {
    On(&'a Node),
    /// Nowhere, until something that is declared changes.
    Never(String),
    Later(Vec<Until>, String),
}

fn place(v: &View, need: Need) -> Place<'_> {
    let homes = v.homes();
    if let [one, other, ..] = homes.as_slice() {
        return Place::Never(format!("{} mounts volumes on {} and on {}, and can run on only one node", v.name, one.name, other.name));
    }
    if let Some((x, home)) = v.volumes.iter().find_map(|x| Some((x, x.node.as_ref().filter(|on| v.gone(on))?))) {
        return Place::Never(format!("{} waits: its volume {} is on the machine of node {}, which was removed, and no empty one is made in its place", v.name, x.name, home.name));
    }
    // What ran for a workload that is deleted may still be stopping, and writes there until then.
    if let Some(x) = v.volumes.iter().find(|x| x.in_use) {
        let nodes = homes.iter().map(|home| Until::Node(home.id)).collect();
        return Place::Later(nodes, format!("{} waits for its volume {}: another instance has it still", v.name, x.name));
    }
    let fits = v.fits().filter(|n| matches!(n.state, NodeState::Heard(_)));
    // The node with the most room, the first by name among equals.
    if let Some(n) = fits.max_by(|a, b| a.free.cmp(&b.free).then_with(|| b.name.cmp(&a.name))) {
        return Place::On(n);
    }
    let nodes = v.nodes.iter().filter(|n| homes.iter().all(|home| home.id == n.id)).map(|n| Until::Node(n.id));
    let on = homes.first().map(|home| format!(" to be {}, where its volumes are, and", home.name)).unwrap_or_default();
    let apart = if v.is_apart() { format!("; a node with no work could take it, were there {PATH}") } else { String::new() };
    let why = format!("{} waits for a node{on} that is heard, runs its class, delivers what it asks for and has room for it{apart}", v.name);
    Place::Later([Until::Room(need)].into_iter().chain(nodes).collect(), why)
}

/// What the end of a placed generation comes to: a job that is done, or a failure and its wait.
///
/// A loss says nothing against the application. So one that had run for a while is no failure and
/// waits for nothing, however often its machine is restarted. Of any other, which may be lost at each
/// start by what it does itself, the first in a row waits for nothing.
fn ended(v: &View, i: &Instance, seen: &Seen, end: Exit, running: i64, times: &Times) -> Answer {
    let g = i.generation;
    let no_failure = end == Exit::Lost && seen.ran_ms >= times.settle;
    let failures = i.failures.saturating_add(seen.ends.max(1) - i64::from(no_failure));
    if seen.runs {
        return Answer::Do(Act::Runs { failures }, format!("{}: generation {g} ended {}, and {} runs it again by itself", v.name, how(end), i.node.name));
    }
    if i.job && end == Exit::Code(0) {
        return Answer::Do(Act::Done, format!("{}: generation {g} did its work", v.name));
    }
    let wait_ms = if no_failure || failures == 1 && end == Exit::Lost { 0 } else { spread(backoff(failures, times), &i.id) };
    let count = if no_failure { "which is no failure".into() } else { format!("{failures} in a row") };
    let why = format!("{}: generation {g} ended {}; {count}, the next in {}", v.name, how(end), said(wait_ms));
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
