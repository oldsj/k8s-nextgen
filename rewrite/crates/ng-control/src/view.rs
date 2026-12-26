//! What a controller is given: what its declaration reads, observes and checks, about one object
//! at one read point. A read of anything else fails the invocation, so a controller cannot come to
//! rest on what nothing asks it again for.

use crate::paths::{Back, Declared, Read};
use crate::room::Room;
use crate::told::{BackupAsk, Heard, Heardsay};
use crate::{Answer, Controller, Look, NodeState, Now, Said, Seen, Times, Took, Undeclared, Until, Written, id_text};
use ng_decide::volumes;
use ng_kinds::{ANY_KIND, Clock};
use ng_model::{Id, Index, Row};
use ng_nodeproto::v1::{BackupPhase, Delivers, GatewayPhase, VolumePhase};
use std::cell::{OnceCell, RefCell};
use std::collections::{BTreeMap, BTreeSet};
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::sync::Arc;

pub struct View<'a> {
    look: &'a Look<'a>,
    object: Seen,
    /// The objects its reads lead to, by the name of their kind ([`View::all`]). Each kind is read
    /// when the controller asks for it first: most questions are answered from few of them, and one of
    /// them may be every row of a kind.
    rows: BTreeMap<&'a str, OnceCell<Arc<[Seen]>>>,
    back: Back<'a, 'a>,
    shared: &'a RefCell<Shared>,
    /// Every live node. None: it does not declare that it observes nodes.
    nodes: Option<Arc<[Seen]>>,
    /// What is said of each instance among the rows, None for one whose node is not heard.
    said: OnceCell<BTreeMap<Id, Option<Said>>>,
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
    /// The isolation classes that it runs.
    pub classes: &'a [String],
    /// An instance or a volume is on another node, and none is on this one.
    pub apart: bool,
    /// The memory it may still be given, after all that is placed on it or stops there.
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

    /// The objects of a kind that the declared reads lead to. A path that is `all` or `placed` leaves
    /// nothing out, so the view's own object is there too, once, when it is of the kind. Every other
    /// path leaves it out.
    pub fn all(&self, kind: &str) -> &[Seen] {
        if let Some(rows) = self.rows.get(kind) {
            return rows.get_or_init(|| self.read(self.load(kind)));
        }
        self.undeclared.note(|| format!("the kind {kind}"));
        &[]
    }

    /// The live row with a name, of a kind that the view reads, in the object's tenant. It is found
    /// without the others of its kind, of which there may be thousands. A change of it asks the object
    /// again only where a declared read leads from it there.
    pub fn named(&self, kind: &str, name: &str) -> Option<Seen> {
        if !self.rows.contains_key(kind) {
            self.undeclared.note(|| format!("the kind {kind}"));
        }
        let row = self.read(self.look.row_in(self.object.tenant, kind, name))?;
        self.read(self.shared.borrow().shown(self.look, &row, &self.reads_of(kind)).map(Some))
    }

    /// What is read of a kind. What is read of the object itself is in the object, and leads to no row.
    fn reads_of(&self, kind: &str) -> Vec<&Read> {
        self.declared.reads.iter().filter(|r| r.kind == kind && !r.is_of_itself()).collect()
    }

    fn load(&self, kind: &str) -> Result<Arc<[Seen]>, String> {
        let mut shared = self.shared.borrow_mut();
        let reads = self.reads_of(kind);
        if !reads.is_empty() && reads.iter().all(|r| r.is_of_all() || r.is_of_placed()) {
            return shared.all(self.look, self.declared, kind);
        }
        let mut found: BTreeMap<Id, (Row, Vec<&Read>)> = BTreeMap::new();
        for read in reads {
            for r in self.back.rows(read, self.object.id)? {
                found.entry(r.id).or_insert_with(|| (r, Vec::new())).1.push(read);
            }
        }
        found.values().map(|(r, reads)| shared.shown(self.look, r, reads)).collect()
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

    /// The node that an object of the view refers to, which may have been removed ([`Look::node_of`]).
    pub fn node_of(&self, of: &Seen) -> Option<Id> {
        if !of.fields().contains_key("node") {
            self.undeclared.note(|| format!("{}.node", of.kind));
        }
        self.read(self.look.node_of(of.id))
    }

    /// Whether a node is heard, or was removed.
    pub fn state(&self, node: Id) -> NodeState {
        self.nodes().find(|n| n.row.id == node).map_or(NodeState::Gone, |n| n.state)
    }

    /// Every live node.
    pub fn nodes(&self) -> impl Iterator<Item = NodeNow<'_>> {
        if self.nodes.is_none() {
            self.undeclared.note(|| "node.session".into());
        }
        self.nodes.iter().flat_map(|n| n.iter()).map(|row| {
            let (given, (delivers, classes)) = (self.world.room.of(row.id), self.world.room.can(row.id));
            NodeNow { row, state: self.world.says.state(row.id), delivers, classes, apart: self.world.room.apart(row.id), free: given.memory, volumes: given.volumes }
        })
    }

    /// What a node is charged for the object's instance, by its placement or, while it stops, by the
    /// one it had.
    pub fn charged(&self, node: Id) -> i64 {
        self.its("placement").chain(self.its("instance")).map(|r| self.world.room.charged(r.id, node)).sum()
    }

    /// What an instance's node says of it. None: that node is not heard.
    pub fn said(&self, instance: Id) -> Option<&Said> {
        if !self.declared.observes_instances() {
            self.undeclared.note(|| "what nodes say of instances".into());
            return None;
        }
        let said = self.said.get_or_init(|| self.all("instance").iter().map(|i| (i.id, self.read(says(self.look, self.world, i)))).collect());
        if !said.contains_key(&instance) {
            self.undeclared.note(|| format!("the instance {}, which its reads do not lead to", id_text(instance)));
        }
        said.get(&instance)?.as_ref()
    }

    /// What a node says of a volume. None: that node is not heard.
    pub fn volume_on(&self, volume: &Seen, node: Id) -> Option<VolumeNow<'_>> {
        if !self.declared.observes_volumes() {
            self.undeclared.note(|| "what nodes say of volumes".into());
            return None;
        }
        let h = self.world.heard(node)?;
        let phase = h.report.volumes.iter().find(|x| x.volume == volume.id).map(|x| &x.phase);
        let bytes = |n: u64| i64::try_from(n).unwrap_or(i64::MAX);
        let group = h.report.facts.as_ref().and_then(|f| f.group.as_ref()).map(|g| (bytes(g.used), bytes(g.free)));
        Some(VolumeNow { phase, group })
    }

    /// The row of the volume that goes first of those that are set aside on a node, for want of room. One
    /// that a restore keeps is passed over.
    pub fn first_aside(&self, node: Id) -> Option<Id> {
        let kept = |volume: Id, due: i64| {
            self.read(self.look.object(volume)).is_some_and(|copy| self.kept(&copy, due, &self.restoring(copy.tenant)).is_some())
        };
        self.world.room.aside(node).into_iter().find(|(_, volume, due)| !kept(*volume, *due)).map(|(row, ..)| row)
    }

    /// What keeps a copy that is set aside and has this time, while these volumes of its tenant are being
    /// restored.
    pub fn kept(&self, copy: &Seen, due_ms: i64, restoring: &[Id]) -> Option<volumes::Kept> {
        let replaced = self.read(self.look.replaced(copy.index, copy.tenant)).iter().any(|was| was.id == copy.id);
        volumes::kept(due_ms, !restoring.is_empty(), replaced, self.world.now.running, self.times())
    }

    /// The live volumes of a tenant that are being made from backups or of copies ([`Look::restoring`]).
    /// They are in no declared read: who rests on one waits for its row.
    pub fn restoring(&self, tenant: Id) -> Vec<Id> {
        self.read(self.look.restoring(tenant))
    }

    /// The volume that is to become of a copy ([`Look::becomes`]), which is in no declared read either.
    pub fn becomes(&self, copy: &Seen) -> Option<Id> {
        self.read(self.look.becomes(copy))
    }

    /// The newest good run at this target that has a backup of a volume of this name.
    pub fn newest_of(&self, name: &str, target_no: i64) -> Option<Seen> {
        let mut runs = self.read(self.look.within(self.object.tenant, "backup_run"));
        runs.retain(|r| r.int("target_no") == target_no && r.value("members").as_array().into_iter().flatten().any(|m| m["name"] == name && m["ended"] == "good"));
        runs.into_iter().max_by_key(|r| r.int("instant"))
    }

    /// What a node says of a run of backups. None: nothing, or that node is not heard.
    pub fn backup_on(&self, run: Id, node: Id) -> Option<&BackupPhase> {
        if !self.declared.observes_backups() {
            self.undeclared.note(|| "what nodes say of runs of backups".into());
        }
        self.world.heard(node)?.report.backups.iter().find(|b| b.run == run).map(|b| &b.phase)
    }

    /// Who asks for a backup of the object now, the one that asked first before the others.
    pub fn asks(&self) -> Vec<&BackupAsk> {
        if !self.declared.observes_asks() {
            self.undeclared.note(|| "the asks for a backup".into());
        }
        let mut out: Vec<&BackupAsk> = self.world.says.asks(self.world.now.running).filter(|a| a.volume == self.object.id).collect();
        out.sort_by_key(|a| (a.since, a.id));
        out
    }

    /// What its node says of the object, a gateway. None: that is not known, since the node is not
    /// heard or names no such gateway in its reports. It is then not well, and has not failed.
    pub fn gateway(&self) -> Option<&GatewayPhase> {
        if !self.declared.observes_gateways() {
            self.undeclared.note(|| "what nodes say of gateways".into());
        }
        let h = self.world.heard(self.node_of(&self.object)?)?;
        h.report.gateways.iter().find(|g| g.gateway == self.object.id).map(|g| &g.phase)
    }

    /// Whether a gateway says that the object, a sign-in, was ended there. Only a node with a gateway
    /// is believed.
    pub fn signed_out(&self) -> bool {
        if !self.declared.observes_signed_out() {
            self.undeclared.note(|| "the sign-ins that end at gateways".into());
        }
        let says = |node: &Id| self.world.says.heard(*node).is_some_and(|h| h.report.signed_out.contains(&self.object.id));
        self.world.says.nodes.keys().filter(|node| says(node)).any(|node| !self.read(self.look.referring(*node, "gateway", "node")).is_empty())
    }

    /// The gateway that serves a route of the view, by its own field or by that of the nearest tenant.
    pub fn gateway_of(&self, route: &Seen) -> Option<Id> {
        if !self.declared.reads.iter().any(|r| r.kind == "tenant" && r.is_of_all() && r.shows("gateway")) {
            self.undeclared.note(|| "the gateways of tenants".into());
        }
        self.read(self.look.gateway_of(route.id))
    }

    /// The last step of the object with an outside system. None: there was none since the control
    /// plane started.
    pub fn took(&self, system: &str) -> Option<&Took> {
        // It is told when the system is not declared.
        let _ = self.period(system);
        self.world.says.taken(self.object.id, system).map(|t| &t.took)
    }

    /// How long after a step with an outside system the next check is due, as the controller declares
    /// it, in milliseconds.
    pub fn period(&self, system: &str) -> i64 {
        let declared = self.declared.period(system).unwrap_or_else(|| {
            self.undeclared.note(|| format!("the outside system {system}"));
            0
        });
        self.world.times.of(declared)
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

impl World<'_> {
    /// What a node said last. None: it is not heard, or was removed. Nothing that one says after that
    /// is believed, also while its session is not over yet.
    fn heard(&self, node: Id) -> Option<&Heard> {
        self.says.heard(node).filter(|_| self.room.has(node))
    }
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
        let reads: Vec<&Read> = d.reads.iter().filter(|r| r.kind == kind && !r.is_of_itself()).collect();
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
pub(crate) fn invoke(look: &Look<'_>, c: &dyn Controller, d: &Declared, row: &Row, world: &World<'_>, shared: &RefCell<Shared>, seed: Id) -> Result<Answer, String> {
    let (krow, _) = look.kind_of(row)?;
    let its_own: Vec<&Read> = d.reads.iter().filter(|r| (r.is_of_itself() || r.is_of_all()) && (r.kind == krow.name || r.kind == ANY_KIND)).collect();
    let object = shared.borrow().shown(look, row, &its_own)?;
    let rows = d.reads.iter().map(|r| r.kind.as_str()).filter(|k| *k != ANY_KIND).map(|kind| (kind, OnceCell::new())).collect();
    let nodes = d.observes_nodes().then(|| shared.borrow_mut().all(look, d, "node")).transpose()?;
    let undeclared = Arc::clone(&shared.borrow().undeclared);
    let view = View { look, object, rows, back: Back::new(look, &d.of.name), shared, nodes, said: OnceCell::new(), declared: d, world, seed, undeclared };
    // A fault in one controller's code costs the object it was asked about, and no other's.
    let answer = catch_unwind(AssertUnwindSafe(|| c.decide(&view, world.now)));
    let read = view.undeclared.take();
    let answer = answer.map_err(|_| format!("the controller {} came to a fault in its code", d.of.name))?;
    match (read, &answer) {
        (Some(why), _) => Err(why),
        (None, Answer::Step { system, .. }) if d.period(system).is_none() => Err(format!("it answers with a step at {system}, which it does not declare that it checks")),
        (None, _) => still_to_come(&answer, world).map(|()| answer),
    }
}

/// What the node of an instance says of it.
fn says(look: &Look<'_>, world: &World<'_>, instance: &Seen) -> Result<Option<Said>, String> {
    let Some(node) = look.node_of(instance.id)? else { return Ok(None) };
    let Some(h) = world.heard(node) else { return Ok(None) };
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
