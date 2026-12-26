//! controller:diagnoses: why a workload does not run, as a code with its figures. One is open at a
//! time. It is written when it opens and when it ends, and not again for each try. A new generation
//! or revision ends none by being placed: it does once it is ready, or by a problem of its own.
//!
//! What is stored is read by the workload's tenant. So a fact is a figure, a name or a word of a
//! closed list, and never what a node has, what another tenant has, or a sentence. What a tool said
//! is in a fact of its own.
//!
//! A cause that comes and goes is damped (ADR 0028): a workload's diagnosis may open and end six
//! times in hand, and once more for each refill. To open costs one and is never refused. To end or
//! to be replaced needs two in hand, so that what comes next can be said. A new revision has all six.

use crate::instances::{Need, On};
use crate::times::{Times, said};
use alloc::collections::BTreeMap;
use alloc::format;
use alloc::string::{String, ToString};
use alloc::vec;
use alloc::vec::Vec;

/// How many times a workload's diagnosis may change at once.
const IN_HAND: i64 = 6;

#[derive(Clone, Debug)]
pub struct View {
    pub name: String,
    /// False once it is deleted.
    pub live: bool,
    /// The revision its instance runs, or the declared one where it has none.
    pub rev: String,
    pub job: bool,
    /// The memory declared, and what its instance may take beside that for its sandbox.
    pub memory: i64,
    pub sandbox: i64,
    /// How long it may run before that it is not ready is said, by the clock that is waited on.
    pub ready_within: i64,
    /// The declared one, as a fact has it.
    pub ready_within_ms: i64,
    pub ports: Vec<i64>,
    /// It is held: since when, by the wall clock, and by whom.
    pub held: Option<(i64, String)>,
    pub open: Option<Open>,
    /// When this revision's bucket is full again, on the running clock.
    pub full: i64,
    pub at: At,
    pub calls: Vec<Callee>,
    /// None: it was not looked at ([`asks_removed`]).
    pub removed: Option<Removed>,
}

#[derive(Clone, Debug)]
pub struct Open {
    pub code: String,
    /// The revision it is about.
    pub rev: String,
    /// It says that the node of a volume was removed.
    pub removed: bool,
    /// What it says that no node delivers, as the fact has it.
    pub lacks: Option<String>,
}

/// Where the workload is.
#[derive(Clone, Debug)]
pub enum At {
    /// It has no instance, or that waits for a node.
    Nowhere(Nowhere),
    Placed(Placed),
}

#[derive(Clone, Debug)]
pub struct Nowhere {
    /// The memory it declares.
    pub memory: i64,
    /// The memory and the room for volumes that its first generation needs.
    pub need: i64,
    pub volumes: i64,
    /// What it asks for that no node gives.
    pub lacks: Vec<String>,
    /// A volume it mounts that is on a node already, and that node.
    pub pinned: Option<(String, On, Link)>,
    /// The nodes that could take it, if they are heard.
    pub fits: Vec<(On, Link)>,
    /// Every node.
    pub nodes: Vec<[u8; 16]>,
}

/// Whether a node is heard.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Link {
    Heard,
    /// Since when it is not, on the running clock and by the wall clock. Of one that was not heard
    /// yet, that is since the control plane started.
    Quiet { since: i64, wall: i64 },
    /// It was removed.
    Gone,
}

#[derive(Clone, Debug)]
pub struct Placed {
    pub node: On,
    pub link: Link,
    pub phase: Phase,
    /// Its generation runs what the declared revision says.
    pub current: bool,
    /// How that generation ended last, once it is stored.
    pub end: Option<Ended>,
    /// What its node says of that generation.
    pub seen: Seen,
    pub mounts: bool,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Phase {
    Placed,
    Backoff,
    Done,
    /// Its node is asked for it no longer.
    Stopped,
}

#[derive(Clone, Debug)]
pub struct Ended {
    /// The exit code, or 128 and the signal. None: it was lost, and says nothing.
    pub code: Option<i64>,
    pub ran_ms: i64,
    pub was_ready: bool,
    /// How long it was ready at most, as far as that was heard.
    pub ready_ms: Option<i64>,
    pub out_of_memory: bool,
    pub process_limit: bool,
}

#[derive(Clone, Debug)]
pub enum Seen {
    /// Nothing that judges it: it is not heard, or it is being fetched, started or stopped.
    Nothing,
    /// It did not start, and is tried again.
    Failed { code: &'static str, facts: Vec<(&'static str, String)> },
    Running(Running),
}

#[derive(Clone, Debug)]
pub struct Running {
    /// Since when, on the running clock.
    pub since: i64,
    /// Since when every declared port answers.
    pub ready: Option<i64>,
    /// The declared ports that do not answer, and those of them that do on IPv4 alone.
    pub silent: Vec<i64>,
    pub ipv4_only: Vec<i64>,
    /// How many of its children the kernel ended for memory, and when that was last heard to rise.
    /// None: it has not risen since the control plane started, which was then.
    pub killed: i64,
    pub killed_at: Option<i64>,
    pub heard_first: i64,
}

/// A workload it calls.
#[derive(Clone, Debug)]
pub struct Callee {
    pub name: String,
    pub id: String,
    /// Its node says that it answers, or that it does not. None: that is not known.
    pub ready: Option<bool>,
    /// The code of its open diagnosis.
    pub code: Option<String>,
    /// It calls this workload.
    pub calls_back: bool,
}

/// A declared call that a changeset took out of the workload, after the workload was last ready.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Removed {
    /// None was.
    No,
    /// What it called is there, and is not called.
    Stands { other: String, changeset: String, by: String, at: i64 },
    /// It is declared again, or what it called is gone.
    Lifted,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Until {
    /// A time on the running clock.
    Time(i64),
    /// The node with this identity is heard, or no longer is.
    Node([u8; 16]),
    /// Some node may be given this much, and could not before.
    Room(Need),
}

type Facts = BTreeMap<String, String>;

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Answer {
    Nothing(String),
    Wait(Vec<Until>, String),
    /// `full` is when the bucket is full again after this.
    Open { code: &'static str, facts: Facts, full: i64, why: String },
    /// The open one ends as `replaced`, and this one opens.
    Replace { code: &'static str, facts: Facts, full: i64, why: String },
    /// The open one ends, for the reason its field `end_reason` has.
    End { reason: &'static str, full: i64, why: String },
    /// The workload is gone, and so is all that was said of it.
    Forget(String),
}

/// What the evidence says now.
enum Evidence {
    /// A problem, and when it is over with nothing else heard.
    Is(&'static str, Facts, Vec<Until>),
    /// Since when it is ready.
    Ready(i64),
    /// Nothing that opens or ends one, and when to look again.
    Unknown(Vec<Until>, String),
}

/// Where a workload is waited for: a failure that its own code may explain.
const OWN: [&str; 3] = ["R0102", "R0104", "R0105"];
const REMOVED: &str = "R0119";
const HELD: &str = "R0113";
/// The fact of R0111 that names a node which was removed.
const GONE: &str = "removed";
/// The fact of R0120 that names what no node delivers.
const LACKS: &str = "lacks";

/// Whether [`decide`] needs [`View::removed`]. It is read from the workload's history, so it is
/// looked at for no other.
pub fn asks_removed(v: &View, running: i64, times: &Times) -> bool {
    let open = v.open.as_ref().is_some_and(|o| o.code == REMOVED);
    match evidence(v, running, times) {
        _ if !v.live || v.held.is_some() => false,
        Evidence::Is(code, _, _) => open || OWN.contains(&code),
        Evidence::Ready(_) => false,
        Evidence::Unknown(..) => open,
    }
}

pub fn decide(v: &View, running: i64, times: &Times) -> Answer {
    if !v.live {
        return Answer::Forget(format!("{} is deleted", v.name));
    }
    let spent = |n: i64| v.full.max(running).saturating_add(n * times.damp_refill).min(running.saturating_add(IN_HAND * times.damp_refill));
    let open = v.open.as_ref();
    let is_open = |code: &str| open.is_some_and(|o| o.code == code);
    let end = |reason, why: String| Answer::End { reason, full: spent(1), why };
    // When two are in hand. An end that comes and goes with what is heard waits for it.
    let two = v.full.saturating_sub((IN_HAND - 2) * times.damp_refill);
    let damped = |then: Answer| {
        if two <= running {
            return then;
        }
        Answer::Wait(vec![Until::Time(two)], format!("{}: its diagnosis changed often, and changes again later", v.name))
    };

    let mut now = match &v.held {
        Some((since, by)) => Evidence::Is(HELD, facts(v, &[("since", since), ("by", by)]), Vec::new()),
        // A person's change, which does not come and go: it ends whatever is in hand.
        None if is_open(HELD) => return end("lifted", format!("{}: its hold is lifted", v.name)),
        None => evidence(v, running, times),
    };
    if let (Evidence::Is(code, ..), Some(Removed::Stands { other, changeset, by, at })) = (&now, &v.removed)
        && OWN.contains(code)
    {
        now = Evidence::Is(REMOVED, facts(v, &[("other", other), ("changeset", changeset), ("by", by), ("at", at), ("failing", code)]), Vec::new());
    } else if is_open(REMOVED)
        && v.removed == Some(Removed::Lifted)
        && let Evidence::Is(code, facts, _) = now
    {
        // A person's change too. It stays until there is something else to say, so that a workload
        // which fails is not without a problem meanwhile.
        return Answer::Replace { code, facts, full: spent(2), why: format!("{}: {code}, and the call that was removed is declared again, or what it called is gone", v.name) };
    }

    match (now, open) {
        // Of a hold there is one, whatever revision it is held at.
        (Evidence::Is(code, facts, until), Some(o)) if o.code == code && (o.rev == v.rev || code == HELD) && o.removed == facts.contains_key(GONE) && o.lacks.as_ref() == facts.get(LACKS) => {
            let why = format!("{}: {code} is open, and still so", v.name);
            if until.is_empty() { Answer::Nothing(why) } else { Answer::Wait(until, why) }
        }
        (Evidence::Is(code, facts, _), Some(o)) => {
            let was = match o.code.as_str() {
                same if same == code && o.rev == v.rev => "the one from before the nodes changed",
                same if same == code => "the one of an earlier revision",
                other => other,
            };
            damped(Answer::Replace { code, facts, full: spent(2), why: format!("{}: {code} is in place of {was}", v.name) })
        }
        (Evidence::Is(code, facts, _), None) => Answer::Open { code, facts, full: spent(1), why: format!("{}: {code}", v.name) },
        (Evidence::Ready(_), None) => Answer::Nothing(format!("{}: nothing is known to be wrong", v.name)),
        // A generation that is ready for less is not one that counts as ready, and it would open
        // again for the same call.
        (Evidence::Ready(since), Some(o)) if o.code == REMOVED && since.saturating_add(times.settle) > running => {
            Answer::Wait(vec![Until::Time(since.saturating_add(times.settle))], format!("{}: {REMOVED} ends once it has been ready for {}", v.name, said(times.settle)))
        }
        (Evidence::Ready(_), Some(_)) => damped(end("ready", format!("{} is ready", v.name))),
        (Evidence::Unknown(until, why), None) => if until.is_empty() { Answer::Nothing(why) } else { Answer::Wait(until, why) },
        (Evidence::Unknown(until, why), Some(o)) => match over(v, &o.code) {
            Some(what) => damped(end("lifted", format!("{}: {what}", v.name))),
            // Also when it is of an earlier revision: that another is placed does not make it well.
            None if until.is_empty() => Answer::Nothing(format!("{}: {} stays open: {why}", v.name, o.code)),
            None => Answer::Wait(until, format!("{}: {} stays open: {why}", v.name, o.code)),
        },
    }
}

/// Why a problem is over that is not one of the instance itself, with nothing known of it yet.
fn over(v: &View, code: &str) -> Option<&'static str> {
    match (&v.at, code) {
        (At::Placed(p), "R0117") if p.link == Link::Heard => Some("its node is heard again"),
        (At::Placed(_), "R0111" | "R0120") => Some("it is placed"),
        (At::Nowhere(n), "R0117") if n.pinned.is_none() => Some("it is on that node no longer"),
        (At::Nowhere(Nowhere { pinned: Some((_, _, Link::Heard)), .. }), "R0111" | "R0117") => Some("the node of its volume is heard again"),
        (_, _) => None,
    }
}

fn facts(v: &View, more: &[(&str, &dyn ToString)]) -> Facts {
    let own: (&str, &dyn ToString) = ("workload", &v.name);
    [own].iter().chain(more).map(|(name, value)| ((*name).to_string(), value.to_string())).collect()
}

/// A list, as a fact has it.
fn list<T: ToString>(of: &[T]) -> String {
    let all: Vec<String> = of.iter().map(|x| format!("\"{}\"", x.to_string())).collect();
    format!("[{}]", all.join(","))
}

/// Until when nothing is said of a node that is not heard, once that is over.
fn grace(link: Link, running: i64, times: &Times) -> Option<i64> {
    match link {
        Link::Quiet { since, .. } => Some(since.saturating_add(times.silent_after)).filter(|at| *at > running),
        Link::Heard | Link::Gone => None,
    }
}

fn evidence(v: &View, running: i64, times: &Times) -> Evidence {
    match &v.at {
        At::Nowhere(n) => nowhere(v, n, running, times),
        At::Placed(p) => placed(v, p, running, times),
    }
}

/// A workload that is on no node: the one of its volume is away or was removed (R0111), or none can
/// take it (R0120).
fn nowhere(v: &View, n: &Nowhere, running: i64, times: &Times) -> Evidence {
    if let Some((volume, node, link)) = &n.pinned
        && *link != Link::Heard
    {
        let mut facts = facts(v, &[("volume", volume), ("node", &node.name)]);
        if *link == Link::Gone {
            facts.insert(GONE.into(), node.name.clone());
            return Evidence::Is("R0111", facts, Vec::new());
        }
        return match grace(*link, running, times) {
            Some(at) => Evidence::Unknown(vec![Until::Time(at), Until::Node(node.id)], format!("the node of its volume, {}, is not heard", node.name)),
            None => Evidence::Is("R0111", facts, vec![Until::Node(node.id)]),
        };
    }
    let mut until = Vec::new();
    for (node, link) in &n.fits {
        match link {
            // It is placed there next. Whatever else it may come to is asked for again.
            Link::Heard => until.push(Until::Time(running.saturating_add(times.settle))),
            Link::Quiet { .. } => until.extend(grace(*link, running, times).into_iter().flat_map(|at| [Until::Time(at), Until::Node(node.id)])),
            Link::Gone => {}
        }
    }
    if !until.is_empty() {
        return Evidence::Unknown(until, "a node may take it".into());
    }
    let mut facts = facts(v, &[("need", &n.need), ("memory", &n.memory)]);
    if n.volumes > 0 {
        facts.insert("volumes".into(), n.volumes.to_string());
    }
    if !n.lacks.is_empty() {
        facts.insert(LACKS.into(), list(&n.lacks));
    }
    // What the nodes have and deliver by then may be another reason.
    let need = Need { memory: n.need, volumes: n.volumes };
    Evidence::Is("R0120", facts, [Until::Room(need)].into_iter().chain(n.nodes.iter().copied().map(Until::Node)).collect())
}

/// A workload with an instance, by the evidence of its current generation alone.
fn placed(v: &View, p: &Placed, running: i64, times: &Times) -> Evidence {
    let unknown = |why: &str| Evidence::Unknown(Vec::new(), why.into());
    match p.phase {
        Phase::Stopped => return unknown("it is being stopped"),
        // A job that did its work.
        Phase::Done if p.current => return Evidence::Ready(0),
        Phase::Done | Phase::Placed | Phase::Backoff => {}
    }
    if let Link::Quiet { wall, .. } = p.link {
        if let Some(at) = grace(p.link, running, times) {
            return Evidence::Unknown(vec![Until::Time(at), Until::Node(p.node.id)], format!("its node {} is not heard", p.node.name));
        }
        let then = if p.mounts { "volume" } else { "stays" };
        return Evidence::Is("R0117", facts(v, &[("node", &p.node.name), ("since", &wall), ("then", &then)]), Vec::new());
    }
    // What is heard is of the generation that runs, and says nothing of a revision that does not.
    if !p.current {
        return unknown("its declared revision does not run yet");
    }
    match (&p.seen, &p.end) {
        (Seen::Failed { code, facts: more }, _) => {
            let more: Vec<(&str, &dyn ToString)> = more.iter().map(|(name, value)| (*name, value as &dyn ToString)).collect();
            Evidence::Is(code, facts(v, &more), Vec::new())
        }
        (Seen::Running(r), _) => runs(v, r, running, times),
        (Seen::Nothing, Some(end)) if p.phase == Phase::Backoff => ended(v, end),
        (Seen::Nothing, _) => unknown("it has not run for long enough to say"),
    }
}

fn ended(v: &View, end: &Ended) -> Evidence {
    let ran: (&str, &dyn ToString) = ("ran", &end.ran_ms);
    let Some(code) = &end.code else { return Evidence::Unknown(Vec::new(), "it was lost, and how it ended is not known".into()) };
    let code: (&str, &dyn ToString) = ("code", code);
    let (is, of) = if end.out_of_memory {
        ("R0106", facts(v, &[("memory", &v.memory), ("sandbox", &v.sandbox), ran]))
    } else if end.process_limit {
        ("R0121", facts(v, &[ran, code]))
    } else if v.job {
        ("R0103", facts(v, &[ran, code]))
    } else if !end.was_ready {
        ("R0102", facts(v, &[ran, code]))
    } else if let Some(ready) = &end.ready_ms {
        ("R0104", facts(v, &[ran, code, ("ready_for", ready)]))
    } else {
        ("R0104", facts(v, &[ran, code]))
    };
    Evidence::Is(is, of, Vec::new())
}

fn runs(v: &View, r: &Running, running: i64, times: &Times) -> Evidence {
    // Of a rise that was not heard, one that is open stays for as long as if it had been just now.
    let open = v.open.as_ref().is_some_and(|o| o.code == "R0108");
    if let Some(at) = r.killed_at.or(open.then_some(r.heard_first)).filter(|_| r.killed > 0) {
        let over = at.saturating_add(times.child_oom);
        if over > running {
            return Evidence::Is("R0108", facts(v, &[("memory", &v.memory), ("sandbox", &v.sandbox), ("kills", &r.killed), ("since", &(running - at))]), vec![Until::Time(over)]);
        }
    }
    if let Some(since) = r.ready {
        return Evidence::Ready(since);
    }
    let due = r.since.saturating_add(v.ready_within);
    if due > running {
        return Evidence::Unknown(vec![Until::Time(due)], "it is not ready yet".into());
    }
    let ran: (&str, &dyn ToString) = ("ran", &(running - r.since));
    if let Some(c) = v.calls.iter().find(|c| holds_up(c)) {
        let mut facts = facts(v, &[ran, ("callee", &c.name), ("callee_id", &c.id)]);
        facts.extend(c.code.iter().map(|code| ("callee_code".to_string(), code.clone())));
        return Evidence::Is("R0107", facts, Vec::new());
    }
    let within: (&str, &dyn ToString) = ("ready_within", &v.ready_within_ms);
    if let Some(port) = r.ipv4_only.first() {
        return Evidence::Is("R0110", facts(v, &[ran, within, ("port", port)]), Vec::new());
    }
    let ports = if r.silent.is_empty() { &v.ports } else { &r.silent };
    Evidence::Is("R0105", facts(v, &[ran, within, ("ports", &list(ports))]), Vec::new())
}

/// Whether a workload that is called may be why its caller is not ready. Of two that call each
/// other each would name the other, so there the one that is called needs a fault of its own.
fn holds_up(c: &Callee) -> bool {
    match (c.ready, c.code.as_deref()) {
        (Some(true), _) | (_, None | Some("R0105" | "R0107" | "R0110" | REMOVED)) if c.calls_back => false,
        (Some(true), _) => false,
        (_, Some(_)) => true,
        (ready, None) => ready == Some(false),
    }
}
