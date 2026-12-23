//! What a controller is given: what its declaration reads, observes and checks, about one object
//! at one read point. A read of anything else fails the invocation, so a controller cannot come to
//! rest on what nothing asks it again for.

use crate::paths::{Back, Declared, Read};
use crate::room::Room;
use crate::told::Heardsay;
use crate::{Answer, Controller, Look, NodeState, Now, Said, Seen, Times, Undeclared, Until, Written, id_text};
use ng_kinds::{ANY_KIND, Clock};
use ng_model::{Id, Index, Row};
use ng_nodeproto::v1::{Delivers, VolumePhase};
use serde_json::Value as Json;
use std::collections::{BTreeMap, BTreeSet};
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::sync::Arc;

pub struct View<'a> {
    look: &'a Look<'a>,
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
    /// The room its volume group may still be given, after every volume that is fixed there.
    pub volumes: i64,
}

/// What a node that is heard says of one volume.
#[derive(Clone, Copy, Debug)]
pub struct VolumeNow<'a> {
    /// None: it says nothing of it.
    pub phase: Option<&'a VolumePhase>,
    /// Used and free of the node's volume group, no older than the phase. None: it did not say, and
    /// then nothing goes before its time.
    pub group: Option<(i64, i64)>,
    /// The row of the volume that goes first of those set aside there.
    pub first_aside: Option<Id>,
}

impl View<'_> {
    pub fn read_at(&self) -> Index {
        self.look.point
    }

    /// The lengths of time to decide by.
    pub fn times(&self) -> &Times {
        self.world.times
    }

    /// When the control plane started, on the running clock. Nothing was heard before that.
    pub fn started(&self) -> i64 {
        self.world.started
    }

    /// A read of the store that fails is the invocation's failure.
    fn read<T: Default>(&self, read: Result<T, String>) -> T {
        read.unwrap_or_else(|e| {
            self.undeclared.fault(|| e);
            T::default()
        })
    }

    /// An object of the view at its revisions, the newest first, with the fields the view has of
    /// it, until this says that no more are asked for.
    pub fn history(&self, of: &Seen, mut more: impl FnMut(Seen) -> bool) {
        let shows = |field: &str| of.fields().contains_key(field);
        self.read(self.look.history(of.id, |row| Ok(more(self.look.with(&row, shows, Some(&self.undeclared))?))));
    }

    /// Who wrote an entry, and when.
    pub fn written(&self, at: Index) -> Option<Written> {
        self.read(self.look.written(at))
    }

    /// The live object with a name, of the kind of the view's object and in its tenant, where it
    /// was made before this entry. It is in no declared read: who rests on it waits for its row.
    pub fn sibling(&self, name: &str, before: Index) -> Option<Id> {
        let made = |id| {
            let mut first = None;
            self.look.history(id, |row| Ok({ first = Some(row.index); true })).map(|()| first)
        };
        let id = self.read(self.look.sibling(self.object.id, name))?;
        self.read(made(id)).filter(|at| *at < before).map(|_| id)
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

    /// The objects that one of the view refers to by a field, each by the name it is written with.
    /// The field itself has the names alone, and one name can mean another object later.
    pub fn refers(&self, of: &Seen, field: &str) -> BTreeMap<String, Id> {
        if !of.fields().contains_key(field) {
            self.undeclared.note(|| format!("{}.{field}", of.kind));
        }
        self.read(self.look.refs(of, field)).to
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
            let (given, delivers) = self.world.room.of(&row.name);
            NodeNow { row, state: self.world.says.state(row.id), delivers, free: given.memory, volumes: given.volumes }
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

    /// What a node says of a volume. None: that node is not heard.
    pub fn volume_on(&self, volume: &Seen, node: &str) -> Option<VolumeNow<'_>> {
        if !self.declared.observes_volumes() {
            self.undeclared.note(|| "what nodes say of volumes".into());
            return None;
        }
        let room = self.world.room;
        let h = self.world.says.heard(room.named(node)?)?;
        let phase = h.report.volumes.iter().find(|x| x.volume == volume.id).map(|x| &x.phase);
        let bytes = |n: u64| i64::try_from(n).unwrap_or(i64::MAX);
        let group = h.report.facts.as_ref().and_then(|f| f.group.as_ref()).map(|g| (bytes(g.used), bytes(g.free)));
        Some(VolumeNow { phase, group, first_aside: room.first_aside(node) })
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
    pub times: &'a Times,
    /// When the control plane started, on the running clock.
    pub started: i64,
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
        if reads.iter().all(|r| r.is_of_all() || r.is_of_placed()) {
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
    let view = View { look, object, rows, nodes, said, declared: d, world, seed, undeclared };
    // A fault in one controller's code costs the object it was asked about, and no other's.
    let answer = catch_unwind(AssertUnwindSafe(|| c.decide(&view, world.now)));
    let read = view.undeclared.take();
    let answer = answer.map_err(|_| format!("the controller {} came to a fault in its code", d.of.name))?;
    match read {
        Some(why) => Err(why),
        None => still_to_come(&answer, world).map(|()| answer),
    }
}

/// What the node of an instance says of it.
fn says(look: &Look<'_>, world: &World<'_>, instance: &Row) -> Result<Option<Said>, String> {
    let name = look.with(instance, |field| field == "node", None)?.text("node").to_owned();
    let Some(node) = world.room.named(&name) else { return Ok(None) };
    let Some(h) = world.says.heard(node) else { return Ok(None) };
    let executions = h.executions(instance.id, world.now.running);
    let ends: Vec<_> = h.ends.iter().filter(|e| e.instance == instance.id).cloned().collect();
    let kept = world.says.kept(node, |id| executions.iter().any(|e| e.id == id) || ends.iter().any(|e| e.id == id));
    Ok(Some(Said { executions, ends, current: h.applied >= instance.index, kept }))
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
