//! The runtime: one task that asks every controller about every object something changed for. An
//! object after another, so a node's room is never given twice.
//!
//! It sleeps until an entry is applied, a node says something, or a due time comes. All it keeps in
//! memory can be lost: it starts by asking about every object.

use crate::{Answer, Clock, Controller, Decision, Heard, Look, Now, Refused, Seen, View, Watched, diagnoses, id_text, instances};
use crate::store::Stored;
use ng_admission::Admission;
use ng_decide::instances::{EndHolder, end_is_settled};
use ng_kinds::{ANY_KIND, Declaration, Observation, PathStep, ReadField};
use ng_model::{Class, Id, Index, Row};
use ng_nodeproto::v1::{End, ExecId, ExecState, Phase, Readiness, Report, SessionNo};
use ng_storeapi::Store;
use std::collections::{BTreeMap, BTreeSet};
use std::io::Read;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::Duration;
use tokio::sync::{Notify, watch};

const CONTROLLERS: [&dyn Controller; 2] = [&instances::Instances, &diagnoses::Diagnoses];

/// The code of a decision refused because something it was made from has changed.
pub const STALE: &str = "D0101";

/// What nodes said, and what is to be looked at for it.
#[derive(Default)]
struct Told {
    nodes: BTreeMap<Id, (SessionNo, Heard)>,
    ends: BTreeMap<ExecId, (Id, End)>,
    /// Ends the store has, that their node has not been told of.
    stored: BTreeMap<Id, Vec<ExecId>>,
    /// The instances something new was said of.
    instances: BTreeSet<Id>,
    /// Something changed that a blocked answer may rest on.
    nodes_changed: bool,
}

impl Told {
    /// Forgets what a node said in a session, unless it has another by now.
    fn gone(&mut self, node: Id, session: SessionNo) {
        if self.nodes.get(&node).is_none_or(|(s, _)| *s != session) {
            return;
        }
        self.nodes.remove(&node);
        self.ends.retain(|_, (from, _)| *from != node);
        self.stored.remove(&node);
    }
}

struct Inner {
    store: Stored,
    admission: Admission,
    told: Mutex<Told>,
    /// Something was told.
    wake: Notify,
    /// Marked changed when ends were stored.
    stored: watch::Sender<()>,
}

/// The runtime, the store it shares with the node link, and what nodes said. Cheap to clone.
#[derive(Clone)]
pub struct Control(Arc<Inner>);

/// What of an execution's state a controller decides by. Memory and lengths of time are not.
fn decides(e: &ExecState) -> (Id, u64, u8, bool) {
    let (phase, ready) = match &e.phase {
        Phase::Fetching => (0, false),
        Phase::Starting => (1, false),
        Phase::Running { readiness: Readiness::Ready { .. }, .. } => (2, true),
        Phase::Running { readiness: Readiness::NotReady { .. }, .. } => (2, false),
        Phase::Stopping => (3, false),
        Phase::Ended => (4, false),
        Phase::Failed(_) => (5, false),
    };
    (e.instance, e.generation, phase, ready)
}

impl Control {
    /// The runtime on the store that admission writes: both must be given the same one.
    pub fn new<S: Store>(store: Arc<Watched<S>>, admission: Admission) -> Control {
        Control(Arc::new(Inner { store: Stored::new(store), admission, told: Mutex::default(), wake: Notify::new(), stored: watch::Sender::new(()) }))
    }

    fn told(&self) -> MutexGuard<'_, Told> {
        self.0.told.lock().unwrap_or_else(PoisonError::into_inner)
    }

    // ---- The store, for the node link. ----

    /// Reads the store at its latest point.
    pub async fn read<T>(&self, f: impl FnOnce(&Look<'_>) -> Result<T, String>) -> Result<T, String> {
        self.0.store.read(f).await
    }

    /// The term this control plane leads in, which orders nodes' sessions. Asked before and after
    /// the read that judges a node: that read then holds what every earlier term wrote.
    pub fn term(&self) -> Result<u64, String> {
        self.0.store.term()
    }

    /// Writes a decision of a controller that runs in a node's session, about no declared object.
    pub async fn decide(&self, controller: &str, read_at: Index, d: Decision) -> Result<Index, Refused> {
        let fault = |message| Refused { code: "S0500", message };
        let (declared, tenant) = self.read(|look| Ok((look.declaration(controller)?.0, look.root))).await.map_err(fault)?;
        self.write(controller, declared, (tenant, None), read_at, d).await
    }

    async fn write(&self, controller: &str, declared: u64, (tenant, target): (Id, Option<Id>), read_at: Index, d: Decision) -> Result<Index, Refused> {
        let Decision { reason, reads, rows } = d;
        let d = ng_admission::Decision { controller: controller.to_owned(), declared, tenant, target, reason, read_at, reads, rows };
        self.0.admission.decide(&d).await
    }

    /// Marked changed whenever an entry was applied.
    pub fn applied(&self) -> watch::Receiver<Index> {
        self.0.store.applied()
    }

    /// The wall clock, in milliseconds.
    pub fn wall(&self) -> i64 {
        self.0.store.now().0
    }

    /// An identity for a new row, in the layout of a version 7 UUID as admission makes them.
    pub fn fresh(&self) -> Result<Id, String> {
        let mut b = [0u8; 16];
        std::fs::File::open("/dev/urandom").and_then(|mut f| f.read_exact(&mut b)).map_err(|e| format!("/dev/urandom: {e}"))?;
        b[..6].copy_from_slice(&self.wall().to_be_bytes()[2..8]);
        b[6] = 0x70 | (b[6] & 0x0f);
        b[8] = 0x80 | (b[8] & 0x3f);
        Ok(Id(b))
    }

    // ---- What a node's session tells. ----

    /// A whole report. The first of a session is what everything decided for the node waits for.
    pub fn heard(&self, node: Id, name: &str, report: Report) {
        let came = self.0.store.now().1;
        let mut t = self.told();
        let before = t.nodes.get(&node).filter(|(s, _)| *s == report.session);
        let old: BTreeMap<ExecId, _> = before.iter().flat_map(|(_, h)| &h.report.executions).map(|e| (e.id, decides(e))).collect();
        let new: BTreeMap<ExecId, _> = report.executions.iter().map(|e| (e.id, decides(e))).collect();
        let (first, matches) = (before.is_none(), before.map_or(Index(0), |(_, h)| h.matches));
        let differ = |(id, x): (&ExecId, &(Id, u64, u8, bool)), other: &BTreeMap<ExecId, _>| (other.get(id) != Some(x)).then_some(x.0);
        let changed: Vec<Id> = old.iter().filter_map(|e| differ(e, &new)).chain(new.iter().filter_map(|e| differ(e, &old))).collect();
        t.nodes_changed |= first;
        t.instances.extend(changed);
        let session = report.session;
        t.nodes.insert(node, (session, Heard { name: name.to_owned(), report, came, matches }));
        drop(t);
        self.0.wake.notify_one();
    }

    /// The set the node has applied is what the store asked of it at this index.
    pub fn matches(&self, node: Id, session: SessionNo, at: Index) {
        let mut t = self.told();
        if let Some((_, h)) = t.nodes.get_mut(&node).filter(|(s, h)| *s == session && h.matches < at) {
            h.matches = at;
            t.nodes_changed = true;
            drop(t);
            self.0.wake.notify_one();
        }
    }

    /// How executions ended. Each is told again until [`Control::take_stored`] names it.
    pub fn ended(&self, node: Id, ends: &[End]) {
        let mut t = self.told();
        for e in ends {
            t.instances.insert(e.instance);
            t.ends.insert(e.id, (node, e.clone()));
        }
        drop(t);
        self.0.wake.notify_one();
    }

    /// The ends that have been stored since this was last asked, or that nothing is left to hold.
    pub fn take_stored(&self, node: Id) -> Vec<ExecId> {
        self.told().stored.remove(&node).unwrap_or_default()
    }

    /// Marked changed when [`Control::take_stored`] may have more.
    pub fn stored(&self) -> watch::Receiver<()> {
        self.0.stored.subscribe()
    }

    /// The session is over. What the node said counts no longer.
    pub fn gone(&self, node: Id, session: SessionNo) {
        self.told().gone(node, session);
    }

    // ---- The runtime. ----

    /// Runs the controllers for as long as the process lives.
    pub async fn run(self) {
        let mut applied = self.applied();
        let mut run = Run { control: self, after: None, todo: BTreeSet::new(), blocked: BTreeSet::new(), due: BTreeMap::new() };
        loop {
            applied.borrow_and_update();
            let pause = match run.turn().await {
                Ok(next) => next,
                Err(e) => {
                    eprintln!("ngd: the controllers: {e}");
                    run.after = None;
                    Some(Duration::from_secs(1))
                }
            };
            let sleep = async {
                match pause {
                    Some(d) => tokio::time::sleep(d).await,
                    None => std::future::pending().await,
                }
            };
            tokio::select! {
                // The other end is dropped with the store, when the process ends.
                Ok(()) = applied.changed() => {}
                () = run.control.0.wake.notified() => {}
                () = sleep => {}
            }
        }
    }
}

/// A controller by its place in [`CONTROLLERS`], and an object it is asked about.
type Ask = (usize, Id);

/// The runtime's memory. All of it can be lost.
struct Run {
    control: Control,
    /// The index the changes were followed up to. None: every object is to be asked about.
    after: Option<Index>,
    todo: BTreeSet<Ask>,
    /// Those whose last answer was `Blocked`.
    blocked: BTreeSet<Ask>,
    due: BTreeMap<Ask, (Clock, i64)>,
}

impl Run {
    /// How long until a time, or none when it has come.
    fn until(&self, (clock, at): (Clock, i64)) -> Option<Duration> {
        let (wall, running) = self.control.0.store.now();
        let now = match clock {
            Clock::Wall => wall,
            Clock::Running => running,
        };
        u64::try_from(at - now).ok().filter(|ms| *ms > 0).map(Duration::from_millis)
    }

    /// Asks about everything there is to ask about. How long until the next due time.
    async fn turn(&mut self) -> Result<Option<Duration>, String> {
        loop {
            let (instances, nodes_changed, ends) = {
                let mut t = self.control.told();
                (std::mem::take(&mut t.instances), std::mem::take(&mut t.nodes_changed), t.ends.clone())
            };
            let after = self.after;
            let looked = self.control.read(|look| follow(look, after, &instances, nodes_changed, &ends)).await?;
            self.after = Some(looked.point);
            self.todo.extend(looked.asks);
            let woken = self.blocked.extract_if(.., |(c, _)| looked.unblocked.contains(c));
            self.todo.extend(woken);
            self.settle(&looked.settled);
            let due: Vec<Ask> = self.due.iter().filter(|(_, at)| self.until(**at).is_none()).map(|(ask, _)| *ask).collect();
            self.todo.extend(due);
            if self.todo.is_empty() {
                return Ok(self.due.values().filter_map(|at| self.until(*at)).min());
            }
            while let Some(ask) = self.todo.pop_first() {
                self.ask(ask).await?;
            }
        }
    }

    /// Tells the nodes' sessions which ends are stored.
    fn settle(&self, ends: &[ExecId]) {
        if ends.is_empty() {
            return;
        }
        let mut t = self.control.told();
        for id in ends {
            if let Some((node, _)) = t.ends.remove(id) {
                t.stored.entry(node).or_default().push(*id);
            }
        }
        drop(t);
        self.control.0.stored.send_replace(());
    }

    /// Asks a controller about one object, and writes what it answers.
    async fn ask(&mut self, (at, object): Ask) -> Result<(), String> {
        let ask = (at, object);
        let c = CONTROLLERS[at];
        self.due.remove(&ask);
        self.blocked.remove(&ask);
        let (nodes, ends) = {
            let t = self.control.told();
            (t.nodes.iter().map(|(id, (_, h))| (*id, h.clone())).collect(), t.ends.clone())
        };
        let fresh = [self.control.fresh()?, self.control.fresh()?];
        let (wall, running) = self.control.0.store.now();
        let answer = self.control.read(|look| {
            let (declared, d) = &*look.declaration(c.name())?;
            let Some(row) = look.get(object)? else { return Ok(None) };
            let kind = look.kind_of(&row)?.0.name;
            let seen = shown(look, &row, &reads(look, d, &kind)?, &[Way::Itself, Way::All])?;
            let rows = rows(look, d, object)?;
            let view = View { read_at: look.point, object: &seen, rows: &rows, nodes: &nodes, ends: &ends, fresh };
            Ok(Some((*declared, seen.tenant, look.point, c.decide(&view, Now { wall, running }))))
        });
        let Some((declared, tenant, read_at, answer)) = answer.await? else { return Ok(()) };
        // Not tried again in a loop when the same rows would give the same refusal.
        let later = (Clock::Running, running + 5_000);
        match answer {
            Answer::Nothing { why: _ } => {}
            Answer::Blocked { why: _ } => {
                self.blocked.insert(ask);
            }
            Answer::Wait { until, clock, why: _ } => {
                self.due.insert(ask, (clock, until));
            }
            Answer::Write(d) => {
                let reason = d.reason.clone();
                match self.control.write(c.name(), declared, (tenant, Some(object)), read_at, d).await {
                    // Its rows lead back to the object, so it is asked about again.
                    Ok(at) => eprintln!("ngd: {} at 1.{}: {reason}", c.name(), at.0),
                    Err(e) if e.code == STALE && *self.control.applied().borrow() > read_at => {
                        self.todo.insert(ask);
                    }
                    Err(e) => {
                        eprintln!("ngd: {} for {}: {} {}", c.name(), id_text(object), e.code, e.message);
                        self.due.insert(ask, later);
                    }
                }
            }
        }
        Ok(())
    }
}

/// How a read's path leads from a row to an object, as far as this release's runtime follows it.
#[derive(Clone, Copy, PartialEq, Eq)]
enum Way {
    /// The row is the object.
    Itself,
    /// The row is a decision about the object.
    About,
    /// Every row of the kind concerns every object.
    All,
    /// Through a workload's volumes or calls, which nothing here acts on yet (B7).
    Further,
}

fn way(path: &[PathStep]) -> Way {
    match path {
        [PathStep::Itself] => Way::Itself,
        [PathStep::Field(_)] => Way::About,
        [PathStep::All] => Way::All,
        [_] | [] | [_, _, ..] => Way::Further,
    }
}

/// The ways a kind's rows are read by a declaration, each with the field it names.
fn reads<'d>(look: &Look<'_>, d: &'d Declaration, kind: &str) -> Result<Vec<(Way, &'d ReadField)>, String> {
    let declared = look.kind(kind)?.is_some_and(|(_, k)| k.class == Class::Declared);
    let of_it = d.reads.iter().filter(|r| r.kind == kind || r.kind == ANY_KIND && declared);
    Ok(of_it.map(|r| (way(&r.path), &r.field)).collect())
}

/// An object with the fields that are read by one of these ways, and no other.
fn shown(look: &Look<'_>, row: &Row, reads: &[(Way, &ReadField)], ways: &[Way]) -> Result<Seen, String> {
    let named = |f: &ReadField, field: &str| match f {
        ReadField::State => false,
        ReadField::Any => true,
        ReadField::Named(n) => n == field,
    };
    look.with(row, |field| reads.iter().any(|(way, f)| ways.contains(way) && named(f, field)))
}

/// The rows a declaration's reads lead to from an object.
fn rows(look: &Look<'_>, d: &Declaration, object: Id) -> Result<BTreeMap<String, Vec<Seen>>, String> {
    let kinds: BTreeSet<&str> = d.reads.iter().map(|r| r.kind.as_str()).filter(|k| *k != ANY_KIND).collect();
    let about = look.about(object)?;
    let mut out = BTreeMap::new();
    for kind in kinds {
        let Some((krow, _)) = look.kind(kind)? else { continue };
        let reads = reads(look, d, kind)?;
        let has = |way| reads.iter().any(|(w, _)| *w == way);
        let of_kind = if has(Way::All) {
            look.everywhere(kind)?
        } else if has(Way::About) {
            about.iter().filter(|r| r.kind == krow.id).cloned().collect()
        } else {
            continue;
        };
        let one = |r: &Row| shown(look, r, &reads, if r.target == Some(object) { &[Way::About, Way::All] } else { &[Way::All] });
        out.insert(kind.to_owned(), of_kind.iter().map(one).collect::<Result<_, _>>()?);
    }
    Ok(out)
}

/// What a turn found to do.
struct Looked {
    point: Index,
    asks: Vec<Ask>,
    /// The controllers whose blocked objects are to be asked about again.
    unblocked: BTreeSet<usize>,
    settled: Vec<ExecId>,
}

/// From what changed in the store and what nodes said to the objects to ask about.
fn follow(look: &Look<'_>, after: Option<Index>, instances: &BTreeSet<Id>, nodes_changed: bool, ends: &BTreeMap<ExecId, (Id, End)>) -> Result<Looked, String> {
    let (mut asks, mut unblocked) = (Vec::new(), BTreeSet::new());
    let changes = match after {
        Some(at) => look.changed(at)?,
        None => None,
    };
    let mut changed = Vec::new();
    for (id, kind) in changes.iter().flatten() {
        changed.extend(look.get(*id)?.map(|row| (row, kind)));
    }
    let mut told = Vec::new();
    for id in instances {
        told.extend(look.get(*id)?.and_then(|row| row.target));
    }
    for (c, controller) in CONTROLLERS.iter().enumerate() {
        let (_, d) = &*look.declaration(controller.name())?;
        if changes.is_none() {
            for kind in &d.acts_on {
                asks.extend(look.everywhere(kind)?.iter().map(|row| (c, row.id)));
            }
            // A deleted object is in no list. What is left of it is about it.
            for kind in &d.writes {
                asks.extend(look.everywhere(kind)?.iter().filter_map(|row| Some((c, row.target?))));
            }
            unblocked.insert(c);
        }
        for (row, kind) in &changed {
            for (way, _) in reads(look, d, kind)? {
                match way {
                    Way::Itself => asks.push((c, row.id)),
                    Way::About => asks.extend(row.target.map(|t| (c, t))),
                    Way::All => {
                        unblocked.insert(c);
                    }
                    Way::Further => {}
                }
            }
        }
        for o in &d.observes {
            match o {
                Observation::InstanceReadiness | Observation::InstanceState | Observation::InstanceExecution => asks.extend(told.iter().map(|t| (c, *t))),
                Observation::NodeSession if nodes_changed => {
                    unblocked.insert(c);
                }
                Observation::NodeSession | Observation::VolumeState | Observation::VolumeBackup | Observation::VolumeAsked | Observation::StoreBackup => {}
            }
        }
    }
    let mut settled = Vec::new();
    for (exec, (from, end)) in ends {
        let row = look.object(end.instance)?.filter(|r| r.live() && r.kind == "instance");
        let node = row.as_ref().map(|r| look.named("node", r.text("node"))).transpose()?.flatten();
        let holder = row.as_ref().map(|r| EndHolder {
            on_this_node: node.is_some_and(|n| n.id == *from),
            placed: r.text("state") == "placed",
            generation: r.int("generation"),
            last_end: r.value("last_end")["execution"].as_str(),
        });
        if end_is_settled(holder, i64::try_from(end.generation).unwrap_or(i64::MAX), &id_text(exec.0)) {
            settled.push(*exec);
        }
    }
    Ok(Looked { point: look.point, asks, unblocked, settled })
}

#[cfg(test)]
mod tests {
    use super::*;
    use ng_model::Gen;
    use ng_nodeproto::bounded::Bytes;
    use ng_nodeproto::v1::Exit;

    /// The older connection of a node can end after the newer has been heard, whose ends would then
    /// wait for the next session.
    #[test]
    fn the_end_of_an_older_session_leaves_what_the_newer_one_said() {
        let (node, exec) = (Id([1; 16]), ExecId(Id([2; 16])));
        let session = |count| SessionNo { generation: Gen(1), term: 1, count };
        let report = Report { session: session(2), seq: 1, applied: None, executions: Vec::new(), volumes: Vec::new(), gateways: Vec::new(), signed_out: Vec::new(), facts: None };
        let last_output = Bytes::new(Vec::new()).expect("none is within the limit");
        let end = End { id: exec, instance: node, generation: 1, exit: Exit::Code(0), ended_at_ms: 0, ran_ms: 0, was_ready: false, out_of_memory: false, memory_peak: 0, last_output, not_kept: 0 };
        let mut t = Told::default();
        t.nodes.insert(node, (session(2), Heard { name: "one".to_owned(), report, came: 0, matches: Index(0) }));
        t.ends.insert(exec, (node, end));
        t.stored.insert(node, vec![exec]);

        t.gone(node, session(1));
        assert_eq!((t.nodes.len(), t.ends.len(), t.stored.len()), (1, 1, 1));
        t.gone(node, session(2));
        assert_eq!((t.nodes.len(), t.ends.len(), t.stored.len()), (0, 0, 0));
    }
}
