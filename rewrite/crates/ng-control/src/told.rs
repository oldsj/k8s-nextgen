//! What nodes said, and what is new in it since the runtime last looked. All of it can be lost: a
//! node says it again in its next session.

use crate::NodeState;
use ng_model::{Id, Index};
use ng_nodeproto::bounded::Bytes;
use ng_nodeproto::v1::{End, ExecId, ExecState, Exit, ItemId, Phase, Readiness, Report, SessionNo};
use serde_json::Value as Json;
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
}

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

/// Everything nodes and outside systems said, as one question sees it. A copy costs nothing until
/// something else is said.
#[derive(Clone, Default)]
pub(crate) struct Heardsay {
    pub nodes: Arc<BTreeMap<Id, Node>>,
    /// What a crate's own check of an outside system said last about an object.
    pub checks: Arc<BTreeMap<(&'static str, Id), Json>>,
}

/// What came since the runtime last took it.
#[derive(Default)]
pub(crate) struct News {
    /// The instances something new was said of.
    pub instances: BTreeSet<Id>,
    /// The nodes whose state changed.
    pub nodes: BTreeSet<Id>,
    /// The nodes that applied a newer set, each with the index it is the store's at.
    pub applied: BTreeMap<Id, Index>,
    pub checks: BTreeSet<(&'static str, Id)>,
}

impl News {
    pub fn add(&mut self, more: News) {
        self.instances.extend(more.instances);
        self.nodes.extend(more.nodes);
        self.applied.extend(more.applied);
        self.checks.extend(more.checks);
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

impl Told {
    /// Whether this is the session the node has.
    pub fn holds(&self, node: Id, session: SessionNo) -> bool {
        self.says.nodes.get(&node).is_some_and(|n| n.heard.is_some() && n.session == Some(session))
    }

    /// A whole report. The first of a session is what everything decided for the node waits for.
    /// One of an older session than the newest is of a connection that is ending, and says what
    /// was so before.
    pub fn heard(&mut self, node: Id, report: Report, came: i64) {
        let session = Some(report.session);
        let nodes = Arc::make_mut(&mut self.says.nodes);
        let before = nodes.get(&node);
        if before.is_some_and(|n| session < n.session) {
            return;
        }
        let by_id = |r: &Report| r.executions.iter().map(|e| (e.id, decides(e))).collect::<BTreeMap<ExecId, _>>();
        let old = before.and_then(|n| n.heard.as_ref()).map(|h| by_id(&h.report)).unwrap_or_default();
        let new = by_id(&report);
        let differ = |(id, x): (&ExecId, &(Id, u64, u8, bool)), other: &BTreeMap<ExecId, _>| (other.get(id) != Some(x)).then_some(x.0);
        self.news.instances.extend(old.iter().filter_map(|e| differ(e, &new)));
        self.news.instances.extend(new.iter().filter_map(|e| differ(e, &old)));
        let state = match before.map(|n| n.state) {
            Some(heard @ NodeState::Heard { .. }) => heard,
            Some(NodeState::NotYet | NodeState::Silent { .. }) | None => {
                self.news.nodes.insert(node);
                NodeState::Heard { since: came }
            }
        };
        let same = before.is_some_and(|n| n.session == session);
        let report = Arc::new(report);
        let heard = match before.and_then(|n| n.heard.clone()) {
            Some(h) if same => Heard { report, came, ..h },
            // It tells its ends again in each session. Those of the session this one took the place
            // of are true as well.
            older => Heard { report, came, applied: Index(0), ends: older.map(|h| h.ends).unwrap_or_default() },
        };
        nodes.insert(node, Node { state, session, heard: Some(heard) });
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
        let Some(h) = Arc::make_mut(&mut self.says.nodes).get_mut(&node).and_then(|n| n.heard.as_mut()) else { return };
        let held = Arc::make_mut(&mut h.ends);
        for e in ends {
            // One told again may be stored by now, so it is looked at again.
            self.news.instances.insert(e.instance);
            if !held.iter().any(|x| x.id == e.id) {
                held.push(e.clone());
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
        Arc::make_mut(&mut self.says.nodes).insert(node, Node { state: NodeState::Silent { since: now }, session: Some(session), heard: None });
        self.news.nodes.insert(node);
        self.stored.remove(&node);
        self.left_out.remove(&node);
        true
    }

    /// What was checked. False: it is what the last check said.
    pub fn checked(&mut self, system: &'static str, object: Id, said: Json) -> bool {
        if self.says.checks.get(&(system, object)) == Some(&said) {
            return false;
        }
        Arc::make_mut(&mut self.says.checks).insert((system, object), said);
        self.news.checks.insert((system, object));
        true
    }

    /// Objects that are no more, so nothing said about them is kept.
    pub fn retired(&mut self, objects: &BTreeSet<Id>) {
        if self.says.checks.keys().any(|(_, o)| objects.contains(o)) {
            Arc::make_mut(&mut self.says.checks).retain(|(_, o), _| !objects.contains(o));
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

    /// As it would be if this were so.
    pub fn suppose(&mut self, Suppose::Node { node, form }: Suppose, wall: i64, running: i64) {
        let nodes = Arc::make_mut(&mut self.nodes);
        match form {
            NodeForm::Silent => {
                nodes.insert(node, Node { state: NodeState::Silent { since: running }, session: None, heard: None });
            }
            NodeForm::Rebooted => {
                let Some(h) = nodes.get_mut(&node).and_then(|n| n.heard.as_mut()) else { return };
                let ends = Arc::make_mut(&mut h.ends);
                for e in &mut Arc::make_mut(&mut h.report).executions {
                    let was_ready = decides(e).3;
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
    use ng_model::Gen;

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
        let report = |count| Report { session: session(count), seq: 1, applied: None, executions: Vec::new(), volumes: Vec::new(), gateways: Vec::new(), signed_out: Vec::new(), facts: None };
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
}
