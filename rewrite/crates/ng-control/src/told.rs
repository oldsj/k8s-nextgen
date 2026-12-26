//! What nodes said, and what is new in it since the runtime last looked. All of it can be lost: a
//! node says it again in its next session.

use crate::steps::With;
use crate::{Kept, NodeState, Took};
use ng_model::{Id, Index};
use ng_nodeproto::bounded::{Bytes, Detail};
use ng_nodeproto::v1::{BackupEnd, BackupPhase, BackupState, End, ExecId, ExecState, Exit, Fault, GatewayPhase, GatewayState, ItemId, MemberEnd, Phase, Readiness, Reason, Report, SessionNo, VolumePhase, VolumeState};
use std::collections::{BTreeMap, BTreeSet};
use std::sync::Arc;

/// A node that has been heard since the control plane started.
#[derive(Clone)]
pub(crate) struct Node {
    /// `Heard` or `Silent`.
    pub state: NodeState,
    /// The newest one it was heard in. None: it is only supposed.
    session: Option<SessionNo>,
    /// None: its session is over, and what it said counts no longer.
    pub heard: Option<Heard>,
    /// What is kept of its executions from one report to the next, and over its sessions.
    kept: Arc<BTreeMap<ExecId, Kept>>,
    /// The generations that ended last of each instance, the newest last, each with its last
    /// execution. The node keeps what they wrote, and the store does not have the execution of one
    /// that another revision replaced.
    past: Arc<BTreeMap<Id, Vec<(u64, ExecId)>>>,
}

/// The ended generations of an instance whose output a node keeps (ADR 0028).
const GENERATIONS: usize = 3;

/// What a node said in its session.
#[derive(Clone)]
pub(crate) struct Heard {
    pub report: Arc<Report>,
    /// When the report came, on the running clock.
    pub came: i64,
    /// The set the node has applied is what the store asked of it at this index.
    pub applied: Index,
    /// The ends it told that the store does not hold yet, in the order told.
    pub ends: Arc<Vec<End>>,
}

impl Heard {
    /// The executions of an instance, with every length of time counted until now and not until the
    /// report came.
    pub fn executions(&self, instance: Id, running: i64) -> Vec<ExecState> {
        let since = u64::try_from(running.saturating_sub(self.came)).unwrap_or(0);
        let mut out: Vec<ExecState> = self.report.executions.iter().filter(|e| e.instance == instance).cloned().collect();
        for e in &mut out {
            e.for_ms = e.for_ms.saturating_add(since);
            if let Phase::Running { readiness: Readiness::Ready { for_ms }, .. } = &mut e.phase {
                *for_ms = for_ms.saturating_add(since);
            }
        }
        out
    }
}

/// A person's ask that a volume is backed up now (ADR 0003). It is held in memory alone, for as long as
/// it is sent again; the run that comes of it names it, so that it is met once.
#[derive(Clone, Debug)]
pub struct BackupAsk {
    /// Whoever asks makes it, and gives it again.
    pub id: Id,
    pub volume: Id,
    pub tenant: Id,
    /// The person alone, whose asks are counted together, and as a record names who asked.
    pub person: Id,
    pub by: String,
    /// When it came first and last, on the running clock.
    pub since: i64,
    pub came: i64,
}

/// Why an ask is not held.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum NotHeld {
    /// Its identity is another's, or was given for another volume.
    Taken,
    /// As many are held as may be: of whom or where there are too many.
    TooMany(&'static str),
}

/// How long an ask is held after it came last. Whoever asks sends it again each second.
const HELD: i64 = 30_000;
/// The most asks that are held at once: of a person, in a tenant, and in all.
const ASKS: [usize; 3] = [8, 32, 256];

/// Everything nodes and outside systems said, as one question sees it. A copy costs nothing until
/// something else is said.
#[derive(Clone, Default)]
pub(crate) struct Heardsay {
    pub nodes: Arc<BTreeMap<Id, Node>>,
    /// The last step of each object with each outside system.
    pub steps: Arc<BTreeMap<Id, BTreeMap<&'static str, Arc<Taken>>>>,
    asks: Arc<BTreeMap<Id, BackupAsk>>,
    /// What nodes said beside the faults of runs of backups, the newest last.
    beside: Arc<Vec<Beside>>,
}

/// What a node said beside a fault of a run of backups: of one volume in it, or of all of it. A run's
/// record has the fault alone, since these words may name what is the root's.
#[derive(Clone)]
pub(crate) struct Beside {
    node: Id,
    run: Id,
    volume: Option<Id>,
    detail: Detail,
}

/// How many of those are kept. They are lost with the process, and are in the node's log as well.
const BESIDE: usize = 1_000;

/// A step that was taken.
pub(crate) struct Taken {
    pub took: Took,
    /// How often in a row it was this one.
    pub times: u32,
}

/// What came since the runtime last took it.
#[derive(Default)]
pub(crate) struct News {
    /// The instances something new was said of.
    pub instances: BTreeSet<Id>,
    pub volumes: BTreeSet<Id>,
    /// The nodes whose state changed.
    pub nodes: BTreeSet<Id>,
    /// The nodes that applied a newer set, each with the index it is the store's at.
    pub applied: BTreeMap<Id, Index>,
    pub gateways: BTreeSet<Id>,
    /// The sign-ins that a gateway says were ended there.
    pub signed_out: BTreeSet<Id>,
    /// The runs of backups something new was said of.
    pub backups: BTreeSet<Id>,
    /// The volumes that a backup was asked for.
    pub asked: BTreeSet<Id>,
    /// The steps that came to an end.
    pub steps: BTreeSet<With>,
}

impl News {
    pub fn add(&mut self, more: News) {
        self.instances.extend(more.instances);
        self.volumes.extend(more.volumes);
        self.nodes.extend(more.nodes);
        self.applied.extend(more.applied);
        self.gateways.extend(more.gateways);
        self.signed_out.extend(more.signed_out);
        self.backups.extend(more.backups);
        self.asked.extend(more.asked);
        self.steps.extend(more.steps);
    }
}

/// An item of a node's set that could not be made.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct LeftOut {
    /// The declared object it is about.
    pub object: Id,
    pub item: ItemId,
    pub why: String,
}

#[derive(Default)]
pub(crate) struct Told {
    pub says: Heardsay,
    pub news: News,
    /// Ends the store has, that their node has not been told of.
    pub stored: BTreeMap<Id, Vec<ExecId>>,
    pub left_out: BTreeMap<Id, Vec<LeftOut>>,
}

/// Whether two states of an execution are the same to a controller. The memory it has in use and
/// lengths of time are no news.
fn same(a: &ExecState, b: &ExecState) -> bool {
    let phase = match (&a.phase, &b.phase) {
        (Phase::Fetching, Phase::Fetching) | (Phase::Starting, Phase::Starting) | (Phase::Stopping, Phase::Stopping) | (Phase::Ended, Phase::Ended) => true,
        (Phase::Running { readiness: a, memory: x }, Phase::Running { readiness: b, memory: y }) => {
            let ready = match (a, b) {
                (Readiness::Ready { .. }, Readiness::Ready { .. }) => true,
                (Readiness::NotReady { ports: a }, Readiness::NotReady { ports: b }) => a == b,
                (Readiness::Ready { .. }, Readiness::NotReady { .. }) | (Readiness::NotReady { .. }, Readiness::Ready { .. }) => false,
            };
            ready && x.killed == y.killed
        }
        (Phase::Failed(a), Phase::Failed(b)) => same_fault(a, b),
        (Phase::Fetching | Phase::Starting | Phase::Running { .. } | Phase::Stopping | Phase::Ended | Phase::Failed(_), _) => false,
    };
    phase && a.instance == b.instance && a.generation == b.generation
}

/// Whether two failures are for the same reason. How much a node has free is none.
fn same_fault(a: &Fault, b: &Fault) -> bool {
    match (&a.reason, &b.reason) {
        (Reason::NoRoom { of: a, need: x, free: _ }, Reason::NoRoom { of: b, need: y, free: _ }) => a == b && x == y,
        (Reason::VolumeNoRoom { volume: a, need: x, free: _ }, Reason::VolumeNoRoom { volume: b, need: y, free: _ }) => a == b && x == y,
        (a, b) => a == b,
    }
}

/// How much of one is made is no news.
fn same_volume(a: &VolumeState, b: &VolumeState) -> bool {
    match (&a.phase, &b.phase) {
        (VolumePhase::Making { why: a, .. }, VolumePhase::Making { why: b, .. }) => match (a, b) {
            (Some(a), Some(b)) => same_fault(a, b),
            (a, b) => a.is_none() && b.is_none(),
        },
        (VolumePhase::Failed(a), VolumePhase::Failed(b)) => same_fault(a, b),
        (a, b) => std::mem::discriminant(a) == std::mem::discriminant(b),
    }
}

/// A run ends once.
fn same_backup(a: &BackupState, b: &BackupState) -> bool {
    match (&a.phase, &b.phase) {
        (BackupPhase::Failed(a), BackupPhase::Failed(b)) => same_fault(a, b),
        (a, b) => std::mem::discriminant(a) == std::mem::discriminant(b),
    }
}

/// What a node says beside the faults of a run.
fn beside(node: Id, b: &BackupState) -> Vec<Beside> {
    let of = |volume, fault: &Fault| fault.detail.clone().map(|detail| Beside { node, run: b.run, volume, detail });
    match &b.phase {
        BackupPhase::Running => Vec::new(),
        BackupPhase::Failed(fault) => of(None, fault).into_iter().collect(),
        BackupPhase::Ended { members, .. } => {
            let failed = |m: &MemberEnd| if let BackupEnd::Failed(fault) = &m.end { of(Some(m.volume), fault) } else { None };
            members.as_slice().iter().filter_map(failed).collect()
        }
    }
}

fn same_gateway(a: &GatewayState, b: &GatewayState) -> bool {
    match (&a.phase, &b.phase) {
        (GatewayPhase::Serving, GatewayPhase::Serving) => true,
        (GatewayPhase::Failed(a), GatewayPhase::Failed(b)) => same_fault(a, b),
        (GatewayPhase::Serving | GatewayPhase::Failed(_), _) => false,
    }
}

/// The objects whose part of one list is not the same in the other.
fn news<K: Ord, T>(old: &[T], new: &[T], key: impl Fn(&T) -> K, same: impl Fn(&T, &T) -> bool, about: impl Fn(&T) -> Id) -> Vec<Id> {
    let by = |all| <[T]>::iter(all).map(|x| (key(x), x)).collect::<BTreeMap<K, &T>>();
    let (old, new) = (by(old), by(new));
    let in_one = |one: &BTreeMap<K, &T>, other: &BTreeMap<K, &T>| one.iter().filter(|(k, x)| !other.get(k).is_some_and(|y| same(x, y))).map(|(_, x)| about(x)).collect::<Vec<_>>();
    [in_one(&old, &new), in_one(&new, &old)].concat()
}

fn first_heard(came: i64) -> Kept {
    Kept { ready_ms: None, killed: 0, killed_at: None, first: came, runs_since: None, ready_since: None }
}

/// What is kept of each execution, after a report that says these. What is not in the report any
/// more is kept while its end is still to be stored. Whether a child was ended for memory just now
/// is known only of an execution that was heard of before, or that this session did not have.
fn keeps(before: &BTreeMap<ExecId, Kept>, report: &Report, ends: &[End], same_session: bool, came: i64) -> BTreeMap<ExecId, Kept> {
    let mut out: BTreeMap<ExecId, Kept> = ends.iter().filter_map(|e| Some((e.id, *before.get(&e.id)?))).collect();
    for e in &report.executions {
        let was = before.get(&e.id);
        let mut k = was.copied().unwrap_or(first_heard(came));
        let since = |ms: u64, before| Some(came.saturating_sub(i64::try_from(ms).unwrap_or(i64::MAX))).max(before);
        let (runs, ready) = (k.runs_since.take(), k.ready_since.take());
        if let Phase::Running { readiness, memory } = &e.phase {
            k.runs_since = since(e.for_ms, runs);
            if memory.killed > k.killed {
                k.killed_at = (was.is_some() || same_session).then_some(came);
                k.killed = memory.killed;
            }
            if let Readiness::Ready { for_ms } = readiness {
                k.ready_ms = k.ready_ms.max(Some(i64::try_from(*for_ms).unwrap_or(i64::MAX)));
                k.ready_since = since(*for_ms, ready);
            }
        }
        out.insert(e.id, k);
    }
    out
}

/// How long an execution was ready before it ended, where the last report has it ready: it was so
/// until its end, by the node's own clock.
fn ready_until(e: &End, report: &Report) -> Option<i64> {
    let x = report.executions.iter().find(|x| x.id == e.id)?;
    let Phase::Running { readiness: Readiness::Ready { for_ms }, .. } = x.phase else { return None };
    i64::try_from(for_ms.saturating_add(e.ran_ms.saturating_sub(x.for_ms)).min(e.ran_ms.max(for_ms))).ok()
}

impl Told {
    /// Whether this is the session the node has.
    pub fn holds(&self, node: Id, session: SessionNo) -> bool {
        self.says.nodes.get(&node).is_some_and(|n| n.heard.is_some() && n.session == Some(session))
    }

    /// A whole report. The first of a session is what everything decided for the node waits for.
    /// One of an older session than the newest is of a connection that is ending, and says what
    /// was so before.
    pub fn heard(&mut self, node: Id, mut report: Report, came: i64) {
        let session = Some(report.session);
        let nodes = Arc::make_mut(&mut self.says.nodes);
        let before = nodes.get(&node);
        if before.is_some_and(|n| session < n.session) {
            return;
        }
        let old = before.and_then(|n| n.heard.as_ref()).map(|h| Arc::clone(&h.report));
        // A report without them says that they are what an earlier one of its session said.
        let facts = old.as_ref().filter(|_| before.is_some_and(|n| n.session == session)).and_then(|r| r.facts.clone());
        report.facts = report.facts.or(facts);
        let (executions, volumes, gateways, signed_out, backups) = old.as_deref().map_or((&[][..], &[][..], &[][..], &[][..], &[][..]), |r| (&r.executions, &r.volumes, &r.gateways, &r.signed_out, &r.backups));
        self.news.instances.extend(news(executions, &report.executions, |e| e.id, same, |e| e.instance));
        self.news.volumes.extend(news(volumes, &report.volumes, |v| v.volume, same_volume, |v| v.volume));
        self.news.gateways.extend(news(gateways, &report.gateways, |g| g.gateway, same_gateway, |g| g.gateway));
        let runs = news(backups, &report.backups, |b| b.run, same_backup, |b| b.run);
        let said: Vec<Beside> = report.backups.iter().filter(|b| runs.contains(&b.run)).flat_map(|b| beside(node, b)).collect();
        if !said.is_empty() {
            let all = Arc::make_mut(&mut self.says.beside);
            all.retain(|old| !said.iter().any(|new| (new.node, new.run, new.volume) == (old.node, old.run, old.volume)));
            all.extend(said);
            all.drain(..all.len().saturating_sub(BESIDE));
        }
        self.news.backups.extend(runs);
        // Each is told until the node's set holds it no more, and that it is told no more is no news.
        let before_that: BTreeSet<&Id> = signed_out.iter().collect();
        self.news.signed_out.extend(report.signed_out.iter().filter(|id| !before_that.contains(id)));
        // The room of its volume group decides whether a copy that is set aside there goes early.
        let group = |r: &Report| r.facts.as_ref().and_then(|f| f.group.clone());
        if old.as_deref().and_then(group) != group(&report) {
            self.news.volumes.extend(report.volumes.iter().filter(|v| matches!(v.phase, VolumePhase::Aside)).map(|v| v.volume));
        }
        let state = match before.map(|n| n.state) {
            Some(heard @ NodeState::Heard { .. }) => heard,
            Some(NodeState::NotYet | NodeState::Silent { .. } | NodeState::Gone) | None => {
                self.news.nodes.insert(node);
                NodeState::Heard { since: came }
            }
        };
        let same = before.is_some_and(|n| n.session == session);
        let (kept, past) = before.map(|n| (Arc::clone(&n.kept), Arc::clone(&n.past))).unwrap_or_default();
        let report = Arc::new(report);
        let heard = match before.and_then(|n| n.heard.clone()) {
            Some(h) if same => Heard { report, came, ..h },
            // It tells its ends again in each session. Those of the session this one took the place
            // of are true as well.
            older => Heard { report, came, applied: Index(0), ends: older.map(|h| h.ends).unwrap_or_default() },
        };
        let kept = Arc::new(keeps(&kept, &heard.report, &heard.ends, same, came));
        nodes.insert(node, Node { state, session, heard: Some(heard), kept, past });
    }

    /// The set the node has applied is what the store asked of it at this index. False: that is no
    /// news.
    pub fn applied(&mut self, node: Id, session: SessionNo, at: Index) -> bool {
        if !self.holds(node, session) || self.says.heard(node).is_none_or(|h| h.applied >= at) {
            return false;
        }
        if let Some(h) = Arc::make_mut(&mut self.says.nodes).get_mut(&node).and_then(|n| n.heard.as_mut()) {
            h.applied = at;
        }
        self.news.applied.insert(node, at);
        true
    }

    /// How executions ended. Each is told again until its node hears that it is stored.
    pub fn ended(&mut self, node: Id, ends: &[End]) {
        let Some(n) = Arc::make_mut(&mut self.says.nodes).get_mut(&node) else { return };
        let Some(h) = n.heard.as_mut() else { return };
        let (held, kept, past) = (Arc::make_mut(&mut h.ends), Arc::make_mut(&mut n.kept), Arc::make_mut(&mut n.past));
        for e in ends {
            // One told again may be stored by now, so it is looked at again.
            self.news.instances.insert(e.instance);
            // Before its node hears that the end is stored, and has the execution in no report more.
            let of = past.entry(e.instance).or_default();
            match of.iter_mut().find(|(generation, _)| *generation == e.generation) {
                Some((_, last)) => *last = e.id.max(*last),
                None => of.push((e.generation, e.id)),
            }
            of.sort_unstable();
            of.drain(..of.len().saturating_sub(GENERATIONS));
            if !held.iter().any(|x| x.id == e.id) {
                held.push(e.clone());
                let k = kept.entry(e.id).or_insert(first_heard(h.came));
                k.ready_ms = k.ready_ms.max(ready_until(e, &h.report));
            }
        }
    }

    /// The ends that the store holds, or that nothing is left to hold.
    pub fn settled(&mut self, ends: &[(Id, ExecId)]) {
        let nodes = Arc::make_mut(&mut self.says.nodes);
        for (node, id) in ends {
            if let Some(h) = nodes.get_mut(node).and_then(|n| n.heard.as_mut())
                && h.ends.iter().any(|e| e.id == *id)
            {
                Arc::make_mut(&mut h.ends).retain(|e| e.id != *id);
                self.stored.entry(*node).or_default().push(*id);
            }
        }
    }

    /// The session is over, and what the node said counts no longer. False: it has another by now.
    pub fn gone(&mut self, node: Id, session: SessionNo, now: i64) -> bool {
        if !self.holds(node, session) {
            return false;
        }
        if let Some(n) = Arc::make_mut(&mut self.says.nodes).get_mut(&node) {
            (n.state, n.heard) = (NodeState::Silent { since: now }, None);
        }
        self.news.nodes.insert(node);
        self.stored.remove(&node);
        self.left_out.remove(&node);
        true
    }

    /// A step came to an end. That is news also when the same was said the last time: whoever asked
    /// for it waits for nothing else.
    pub fn took(&mut self, with: With, took: Took) {
        let of = Arc::make_mut(&mut self.says.steps).entry(with.0).or_default();
        let times = of.get(with.1).filter(|last| last.took.step == took.step).map_or(0, |last| last.times).saturating_add(1);
        of.insert(with.1, Arc::new(Taken { took, times }));
        self.news.steps.insert(with);
    }

    /// Holds an ask, or goes on holding it.
    pub fn asked(&mut self, ask: BackupAsk) -> Result<(), NotHeld> {
        let asks = Arc::make_mut(&mut self.says.asks);
        asks.retain(|_, a| a.came.saturating_add(HELD) > ask.came);
        if let Some(a) = asks.get_mut(&ask.id) {
            // An identity is one person's ask for one volume. Another's under it is not taken for it.
            if a.volume != ask.volume || a.person != ask.person {
                return Err(NotHeld::Taken);
            }
            a.came = ask.came;
            return Ok(());
        }
        let [person, tenant, all] = ASKS;
        if asks.values().filter(|a| a.person == ask.person).count() >= person {
            return Err(NotHeld::TooMany("you wait for as many backups as one person may"));
        }
        if asks.values().filter(|a| a.tenant == ask.tenant).count() >= tenant {
            return Err(NotHeld::TooMany("as many backups are asked for in the tenant as may be at once"));
        }
        if asks.len() >= all {
            return Err(NotHeld::TooMany("as many backups are asked for in the cluster as may be at once"));
        }
        self.news.asked.insert(ask.volume);
        asks.insert(ask.id, ask);
        Ok(())
    }

    /// Objects that are no more, so nothing said about them is kept.
    pub fn retired(&mut self, objects: &BTreeSet<Id>) {
        if objects.iter().any(|o| self.says.steps.contains_key(o)) {
            Arc::make_mut(&mut self.says.steps).retain(|o, _| !objects.contains(o));
        }
        if self.says.nodes.values().any(|n| objects.iter().any(|o| n.past.contains_key(o))) {
            for n in Arc::make_mut(&mut self.says.nodes).values_mut() {
                Arc::make_mut(&mut n.past).retain(|instance, _| !objects.contains(instance));
            }
        }
    }
}

/// Something that has not happened, for a question that writes nothing.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Suppose {
    Node { node: Id, form: NodeForm },
}

/// How a node is supposed to be lost.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum NodeForm {
    /// Its session ends, and nothing more is heard of it.
    Silent,
    /// Its machine starts again: all it ran is lost, and it says so.
    Rebooted,
}

impl Heardsay {
    pub fn state(&self, node: Id) -> NodeState {
        self.nodes.get(&node).map_or(NodeState::NotYet, |n| n.state)
    }

    pub fn heard(&self, node: Id) -> Option<&Heard> {
        self.nodes.get(&node)?.heard.as_ref()
    }

    pub fn taken(&self, object: Id, system: &str) -> Option<&Taken> {
        self.steps.get(&object)?.get(system).map(|t| &**t)
    }

    /// The asks for a backup that are held now.
    pub fn asks(&self, running: i64) -> impl Iterator<Item = &BackupAsk> {
        self.asks.values().filter(move |a| a.came.saturating_add(HELD) > running)
    }

    /// What a node said beside why a volume was not backed up in a run, if it is known still.
    pub fn beside(&self, node: Id, run: Id, volume: Id) -> Option<&Detail> {
        self.beside.iter().rfind(|b| b.node == node && b.run == run && b.volume.is_none_or(|v| v == volume)).map(|b| &b.detail)
    }

    /// The generations of an instance that ended last on a node, the newest last.
    pub fn past(&self, node: Id, instance: Id) -> &[(u64, ExecId)] {
        self.nodes.get(&node).and_then(|n| n.past.get(&instance)).map_or(&[], Vec::as_slice)
    }

    /// What is kept of the executions of an instance on a node.
    pub fn kept(&self, node: Id, of: impl Fn(ExecId) -> bool) -> BTreeMap<ExecId, Kept> {
        self.nodes.get(&node).map(|n| n.kept.iter().filter(|(id, _)| of(**id)).map(|(id, k)| (*id, *k)).collect()).unwrap_or_default()
    }

    /// As it would be if this were so. A node that is supposed silent has been so for `grace`:
    /// what is asked is what comes of it, and not that this is waited for.
    pub fn suppose(&mut self, Suppose::Node { node, form }: Suppose, wall: i64, running: i64, grace: i64) {
        let nodes = Arc::make_mut(&mut self.nodes);
        match form {
            NodeForm::Silent => {
                nodes.insert(node, Node { state: NodeState::Silent { since: running.saturating_sub(grace) }, session: None, heard: None, kept: Arc::default(), past: Arc::default() });
            }
            NodeForm::Rebooted => {
                let Some(h) = nodes.get_mut(&node).and_then(|n| n.heard.as_mut()) else { return };
                let ends = Arc::make_mut(&mut h.ends);
                for e in &mut Arc::make_mut(&mut h.report).executions {
                    let was_ready = matches!(e.phase, Phase::Running { readiness: Readiness::Ready { .. }, .. });
                    match e.phase {
                        Phase::Fetching | Phase::Starting | Phase::Running { .. } | Phase::Stopping => {}
                        Phase::Ended | Phase::Failed(_) => continue,
                    }
                    e.phase = Phase::Ended;
                    ends.push(End {
                        id: e.id,
                        instance: e.instance,
                        generation: e.generation,
                        exit: Exit::Lost,
                        ended_at_ms: wall,
                        ran_ms: e.for_ms,
                        was_ready,
                        out_of_memory: false,
                        process_limit: false,
                        memory_peak: 0,
                        last_output: Bytes::new(Vec::new()).expect("none is within the limit"),
                        not_kept: 0,
                    });
                }
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use ng_model::{Gen, Hash};
    use ng_nodeproto::v1::{Answers, Arch, Facts, Memory, MemoryUse, PortState, Room, Runtime, Space};
    use std::num::{NonZeroU16, NonZeroU32};

    fn end(id: ExecId, instance: Id) -> End {
        let last_output = Bytes::new(Vec::new()).expect("none is within the limit");
        End { id, instance, generation: 1, exit: Exit::Code(0), ended_at_ms: 0, ran_ms: 0, was_ready: false, out_of_memory: false, process_limit: false, memory_peak: 0, last_output, not_kept: 0 }
    }

    /// The older connection of a node can end, and say its last, after the newer has been heard.
    /// The newer one's ends would else wait for the next session, and what it runs be forgotten.
    #[test]
    fn an_older_session_leaves_what_the_newer_one_said() {
        let (node, exec) = (Id([1; 16]), ExecId(Id([2; 16])));
        let session = |count| SessionNo { generation: Gen(1), term: 1, count };
        let report = |count| Report { session: session(count), seq: 1, applied: None, executions: Vec::new(), volumes: Vec::new(), gateways: Vec::new(), signed_out: Vec::new(), backups: Vec::new(), facts: None };
        let mut t = Told::default();
        assert_eq!(t.says.state(node), NodeState::NotYet);
        t.heard(node, report(1), 5);
        t.heard(node, report(2), 7);
        t.ended(node, &[end(exec, node)]);
        assert_eq!(t.says.state(node), NodeState::Heard { since: 5 });

        t.heard(node, report(1), 8);
        assert_eq!(t.says.heard(node).map(|h| (h.report.session, h.came)), Some((session(2), 7)));
        assert!(!t.gone(node, session(1), 9) && !t.holds(node, session(1)));
        assert_eq!(t.says.heard(node).map(|h| h.ends.len()), Some(1));
        t.settled(&[(node, exec)]);
        assert_eq!((t.says.heard(node).map(|h| h.ends.len()), t.stored.len()), (Some(0), 1));
        assert!(t.gone(node, session(2), 9));
        t.heard(node, report(1), 10);
        assert_eq!((t.says.state(node), t.stored.len()), (NodeState::Silent { since: 9 }, 0));
    }

    /// What a node keeps the output of is known after its end is stored, and as long as the instance
    /// is there.
    #[test]
    fn the_generations_that_ended_last_are_known() {
        let (node, instance) = (Id([1; 16]), Id([3; 16]));
        let exec = |n| ExecId(Id([n; 16]));
        let session = SessionNo { generation: Gen(1), term: 1, count: 1 };
        let mut t = Told::default();
        t.heard(node, Report { session, seq: 1, applied: None, executions: Vec::new(), volumes: Vec::new(), gateways: Vec::new(), signed_out: Vec::new(), backups: Vec::new(), facts: None }, 1);
        // The second generation ran twice.
        for (n, generation) in [(1, 1), (2, 2), (3, 2), (4, 3), (5, 4)] {
            t.ended(node, &[End { generation, ..end(exec(n), instance) }]);
            t.settled(&[(node, exec(n))]);
        }
        assert_eq!(t.says.past(node, instance), [(2, exec(3)), (3, exec(4)), (4, exec(5))]);
        t.retired(&BTreeSet::from([instance]));
        assert_eq!(t.says.past(node, instance), []);
    }

    /// The room of a volume group is news for what is set aside there, and for nothing else.
    #[test]
    fn a_groups_room_is_news_for_what_is_set_aside() {
        let space = |free| Space { used: 10, free };
        let facts = |free| Facts { arch: Arch::Arm64, kernel: String::new(), bundle: 0, runtime: Runtime { id: Hash([0; 32]), version: String::new() }, classes: Vec::new(), delivers: Vec::new(), cpus: NonZeroU32::MIN, memory: Memory { offered: 1, kept: 0 }, group: Some(space(free)), disk: space(1) };
        let (made, aside) = (Id([4; 16]), Id([5; 16]));
        let mut t = Told::default();
        let mut tell = |facts| {
            let volumes = vec![VolumeState { volume: made, phase: VolumePhase::Made }, VolumeState { volume: aside, phase: VolumePhase::Aside }];
            let session = SessionNo { generation: Gen(1), term: 1, count: 1 };
            t.heard(Id([1; 16]), Report { session, seq: 1, applied: None, executions: Vec::new(), volumes, gateways: Vec::new(), signed_out: Vec::new(), backups: Vec::new(), facts }, 1);
            std::mem::take(&mut t.news).volumes.into_iter().collect::<Vec<_>>()
        };
        assert_eq!(tell(Some(facts(5))), [made, aside]);
        assert_eq!(tell(None), [], "what was said before still is so");
        assert_eq!(tell(Some(facts(5))), []);
        assert_eq!(tell(Some(facts(1))), [aside]);
    }

    /// What a controller waits from does not move earlier, since that is no news. It moves later, for
    /// a break in what was so that no report told of, as over two sessions.
    #[test]
    fn since_when_something_is_so_moves_only_later() {
        let (node, id) = (Id([1; 16]), ExecId(Id([2; 16])));
        let mut t = Told::default();
        let mut tell = |came, for_ms, ready: Option<u64>| {
            let readiness = ready.map_or(Readiness::NotReady { ports: Vec::new() }, |for_ms| Readiness::Ready { for_ms });
            let phase = Phase::Running { readiness, memory: MemoryUse { used: 1, peak: 1, killed: 0 } };
            let exec = ExecState { id, instance: Id([3; 16]), generation: 1, image: None, runtime: None, for_ms, phase };
            let session = SessionNo { generation: Gen(1), term: 1, count: 1 };
            t.heard(node, Report { session, seq: 1, applied: None, executions: vec![exec], volumes: Vec::new(), gateways: Vec::new(), signed_out: Vec::new(), backups: Vec::new(), facts: None }, came);
            let kept = t.says.kept(node, |_| true).into_values().next().expect("the execution");
            (kept.runs_since, kept.ready_since)
        };
        assert_eq!(tell(1000, 100, None), (Some(900), None));
        assert_eq!(tell(1100, 250, Some(50)), (Some(900), Some(1050)));
        assert_eq!(tell(1200, 350, Some(250)), (Some(900), Some(1050)), "it came sooner than the one before");
        assert_eq!(tell(9000, 8100, Some(5)), (Some(900), Some(8995)), "it was not ready in between");
        assert_eq!(tell(9100, 8200, None), (Some(900), None));
        assert_eq!(tell(9200, 8300, Some(150)), (Some(900), Some(9050)));
    }

    /// What a controller decides by is news once, and what it does not is none.
    #[test]
    fn what_is_news_is_told_once() {
        let node = Id([1; 16]);
        let running = |readiness, killed| Phase::Running { readiness, memory: MemoryUse { used: 1, peak: 1, killed } };
        let not = |ports: &[u16]| Readiness::NotReady { ports: ports.iter().map(|p| PortState { port: NonZeroU16::new(*p).expect("a port"), answers: Answers::Nowhere }).collect() };
        let room = |free| Phase::Failed(Fault { reason: Reason::NoRoom { of: Room::Disk, need: 9, free }, detail: None });
        let mut t = Told::default();
        let mut tell = |came, for_ms, phase, volume| {
            let exec = ExecState { id: ExecId(Id([2; 16])), instance: Id([3; 16]), generation: 1, image: None, runtime: None, for_ms, phase };
            let volumes = vec![VolumeState { volume: Id([4; 16]), phase: volume }];
            let session = SessionNo { generation: Gen(1), term: 1, count: 1 };
            t.heard(node, Report { session, seq: 1, applied: None, executions: vec![exec], volumes, gateways: Vec::new(), signed_out: Vec::new(), backups: Vec::new(), facts: None }, came);
            let News { instances, volumes, .. } = std::mem::take(&mut t.news);
            let kept = t.says.kept(node, |_| true).into_values().next().expect("the execution");
            (instances.len(), volumes.len(), kept.ready_ms, kept.killed_at)
        };
        assert_eq!(tell(1, 0, Phase::Starting, VolumePhase::Made), (1, 1, None, None));
        assert_eq!(tell(2, 5, Phase::Starting, VolumePhase::Made), (0, 0, None, None));
        assert_eq!(tell(3, 0, running(not(&[80]), 0), VolumePhase::Mounted), (1, 1, None, None));
        assert_eq!(tell(4, 0, running(not(&[80, 81]), 0), VolumePhase::Mounted), (1, 0, None, None));
        assert_eq!(tell(5, 9, running(Readiness::Ready { for_ms: 8 }, 0), VolumePhase::Mounted), (1, 0, Some(8), None));
        assert_eq!(tell(6, 9, running(Readiness::Ready { for_ms: 3 }, 1), VolumePhase::Mounted), (1, 0, Some(8), Some(6)));
        assert_eq!(tell(7, 9, room(1), VolumePhase::Aside), (1, 1, Some(8), Some(6)));
        assert_eq!(tell(8, 9, room(2), VolumePhase::Aside), (0, 0, Some(8), Some(6)));
        assert_eq!(tell(9, 9, Phase::Failed(Fault { reason: Reason::Internal, detail: None }), VolumePhase::Aside), (1, 0, Some(8), Some(6)));
    }
}
