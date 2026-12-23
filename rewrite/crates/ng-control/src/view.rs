//! What a controller is given: what its declaration reads, observes and checks, about one object
//! at one read point. A read of anything else fails the invocation, so a controller cannot come to
//! rest on what nothing asks it again for.

use crate::paths::{Back, Declared, Read};
use crate::room::Room;
use crate::told::Heardsay;
use crate::{Answer, Controller, Look, NodeState, Now, Said, Seen, Undeclared, Until, id_text};
use ng_kinds::{ANY_KIND, Clock};
use ng_model::{Id, Index, Row};
use ng_nodeproto::v1::Delivers;
use serde_json::Value as Json;
use std::collections::{BTreeMap, BTreeSet};
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::sync::Arc;

pub struct View<'a> {
    read_at: Index,
    object: Seen,
    /// The other objects its reads lead to, by the name of their kind.
    rows: BTreeMap<String, Arc<[Seen]>>,
    /// Every live node. None: it does not declare that it observes nodes.
    nodes: Option<Arc<[Seen]>>,
    /// What is said of each instance among the rows, None for one whose node is not heard. None at
    /// all: it does not declare that it observes instances.
    said: Option<BTreeMap<Id, Option<Said>>>,
    declared: &'a Declared,
    world: &'a World<'a>,
    seed: Id,
    undeclared: Arc<Undeclared>,
}

/// A node, whether it is heard, and what it can be given.
#[derive(Clone, Copy, Debug)]
pub struct NodeNow<'a> {
    pub row: &'a Seen,
    pub state: NodeState,
    pub delivers: &'a [Delivers],
    /// The memory it may still be given, after all that is placed on it.
    pub free: i64,
}

impl View<'_> {
    pub fn read_at(&self) -> Index {
        self.read_at
    }

    pub fn object(&self) -> &Seen {
        &self.object
    }

    /// The other objects of a kind that the declared reads lead to.
    pub fn all(&self, kind: &str) -> &[Seen] {
        if let Some(rows) = self.rows.get(kind) {
            return rows;
        }
        self.undeclared.note(|| format!("the kind {kind}"));
        &[]
    }

    /// Those of them that are decisions about the object.
    pub fn its(&self, kind: &str) -> impl Iterator<Item = &Seen> {
        self.all(kind).iter().filter(|r| r.target == Some(self.object.id))
    }

    /// The live node with a name.
    pub fn node(&self, name: &str) -> Option<NodeNow<'_>> {
        self.nodes().find(|n| n.row.name == name)
    }

    /// Every live node.
    pub fn nodes(&self) -> impl Iterator<Item = NodeNow<'_>> {
        if self.nodes.is_none() {
            self.undeclared.note(|| "node.session".into());
        }
        self.nodes.iter().flat_map(|n| n.iter()).map(|row| {
            let (free, delivers) = self.world.room.of(&row.name);
            NodeNow { row, state: self.world.says.state(row.id), delivers, free }
        })
    }

    /// What an instance's node says of it. None: that node is not heard.
    pub fn said(&self, instance: Id) -> Option<&Said> {
        match &self.said {
            None => self.undeclared.note(|| "what nodes say of instances".into()),
            Some(said) => match said.get(&instance) {
                Some(said) => return said.as_ref(),
                None => self.undeclared.note(|| format!("the instance {}, which its reads do not lead to", id_text(instance))),
            },
        }
        None
    }

    /// What the last check of an outside system said about the object. None: there was none since
    /// the control plane started.
    pub fn checked(&self, system: &str) -> Option<&Json> {
        if !self.declared.checks(system) {
            self.undeclared.note(|| format!("the outside system {system}"));
        }
        self.world.says.checks.iter().find(|((s, object), _)| *s == system && *object == self.object.id).map(|(_, said)| said)
    }

    /// An identity for a row it inserts, since the code itself makes nothing up. The same number
    /// gives the same one within one invocation.
    pub fn fresh(&self, n: u8) -> Id {
        let mut id = self.seed;
        id.0[15] ^= n;
        id
    }
}

/// What a question rests on beside the store.
pub(crate) struct World<'a> {
    pub says: &'a Heardsay,
    pub room: &'a Room,
    pub now: Now,
}

/// The rows every object's view holds alike, until one of their kind changes.
#[derive(Default)]
pub(crate) struct Shared {
    undeclared: Arc<Undeclared>,
    /// By the controller's name and the kind's.
    rows: BTreeMap<(String, String), Arc<[Seen]>>,
}

impl Shared {
    pub fn changed(&mut self, kinds: &BTreeSet<&str>) {
        self.rows.retain(|(_, kind), _| !kinds.contains(kind.as_str()));
    }

    /// Every row of a kind, with what the controller declares that it reads of each.
    fn all(&mut self, look: &Look<'_>, d: &Declared, kind: &str) -> Result<Arc<[Seen]>, String> {
        let key = (d.of.name.clone(), kind.to_owned());
        if let Some(rows) = self.rows.get(&key) {
            return Ok(Arc::clone(rows));
        }
        let reads: Vec<&Read> = d.reads.iter().filter(|r| r.kind == kind).collect();
        let rows: Arc<[Seen]> = look.everywhere(kind)?.iter().map(|row| self.shown(look, row, &reads)).collect::<Result<_, _>>()?;
        self.rows.insert(key, Arc::clone(&rows));
        Ok(rows)
    }

    fn shown(&self, look: &Look<'_>, row: &Row, reads: &[&Read]) -> Result<Seen, String> {
        look.with(row, |field| reads.iter().any(|r| r.shows(field)), Some(&self.undeclared))
    }
}

/// Asks one controller about one object. Err: why the invocation failed. It wrote nothing, and
/// what it answered counts for nothing.
pub(crate) fn invoke(look: &Look<'_>, c: &dyn Controller, d: &Declared, row: &Row, world: &World<'_>, shared: &mut Shared, seed: Id) -> Result<Answer, String> {
    let (krow, _) = look.kind_of(row)?;
    let its_own: Vec<&Read> = d.reads.iter().filter(|r| (r.is_of_itself() || r.is_of_all()) && (r.kind == krow.name || r.kind == ANY_KIND)).collect();
    let object = shared.shown(look, row, &its_own)?;
    let mut rows = BTreeMap::new();
    let mut said = d.observes_instances().then(BTreeMap::new);
    let mut back = Back::new(look);
    for kind in d.reads.iter().map(|r| r.kind.as_str()).filter(|k| *k != ANY_KIND).collect::<BTreeSet<_>>() {
        let reads: Vec<&Read> = d.reads.iter().filter(|r| r.kind == kind).collect();
        if reads.iter().all(|r| r.is_of_all()) {
            rows.insert(kind.to_owned(), shared.all(look, d, kind)?);
            continue;
        }
        let mut found: BTreeMap<Id, (Row, Vec<&Read>)> = BTreeMap::new();
        for read in reads {
            for r in back.rows(read, row.id)? {
                found.entry(r.id).or_insert_with(|| (r, Vec::new())).1.push(read);
            }
        }
        if let (Some(said), "instance") = (&mut said, kind) {
            for (id, (r, _)) in &found {
                said.insert(*id, says(look, world, r)?);
            }
        }
        rows.insert(kind.to_owned(), found.values().map(|(r, reads)| shared.shown(look, r, reads)).collect::<Result<_, _>>()?);
    }
    let nodes = d.observes_nodes().then(|| shared.all(look, d, "node")).transpose()?;
    let undeclared = Arc::clone(&shared.undeclared);
    let view = View { read_at: look.point, object, rows, nodes, said, declared: d, world, seed, undeclared };
    // A fault in one controller's code costs the object it was asked about, and no other's.
    let answer = catch_unwind(AssertUnwindSafe(|| c.decide(&view, world.now)));
    let read = view.undeclared.take();
    let answer = answer.map_err(|_| format!("the controller {} came to a fault in its code", d.of.name))?;
    match read {
        Some(what) => Err(format!("it read {what}, which it does not declare")),
        None => still_to_come(&answer, world).map(|()| answer),
    }
}

/// What the node of an instance says of it.
fn says(look: &Look<'_>, world: &World<'_>, instance: &Row) -> Result<Option<Said>, String> {
    let node = look.seen(instance)?.text("node").to_owned();
    let Some(h) = world.room.named(&node).and_then(|node| world.says.heard(node)) else { return Ok(None) };
    Ok(Some(Said {
        executions: h.executions(instance.id, world.now.running),
        ends: h.ends.iter().filter(|e| e.instance == instance.id).cloned().collect(),
        current: h.applied >= instance.index,
    }))
}

/// Whether each end of a wait can still come. One that has come already would ask again in a loop,
/// or never; and a wait that names no end has none.
fn still_to_come(answer: &Answer, world: &World<'_>) -> Result<(), String> {
    let Answer::Wait { until, .. } = answer else { return Ok(()) };
    let come = |u: &Until| match u {
        Until::Time { at, clock: Clock::Running } => *at <= world.now.running,
        Until::Time { at, clock: Clock::Wall } => *at <= world.now.wall,
        Until::Applied { node, at } => world.says.heard(*node).is_some_and(|h| h.applied >= *at),
        Until::Node(_) | Until::Row(_) | Until::Room { .. } => false,
    };
    match until.iter().find(|u| come(u)) {
        None if until.is_empty() => Err("it waits, and names nothing that ends the wait".to_owned()),
        Some(u) => Err(format!("it waits for {u:?}, which has come already")),
        None => Ok(()),
    }
}
