//! The store as this crate has it: what changed, and its objects by name at one read point. It
//! only reads; a decision is written by `ng-admission`.

use crate::diagnoses::holds;
use crate::paths::Declared;
use crate::{Seen, Undeclared, id_text};
use ng_admission::{Members, actor_name};
use ng_kinds::{ANY_KIND, CONTROLLER, Declaration, KindDef, SubField, display, kind_kind};
use ng_model::{Body, Budget, Caller, Change, Changes, Class, Committed, FieldId, Gen, Id, Index, Page, Paged, Proposal, Row, State, Verdict};
use ng_storeapi::{ReadError, Reader, Store, StoreError};
use serde_json::{Map, Value as Json};
use std::cell::RefCell;
use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet};
use std::pin::Pin;
use std::rc::Rc;
use std::sync::{Arc, Mutex, OnceLock, PoisonError};
use std::time::Duration;
use tokio::sync::watch;

/// How long one read may take. `caller` is whose connections of the store it takes.
fn budget(caller: Caller) -> Budget {
    Budget { caller, millis: 5000 }
}

/// When whoever waits looks a second time after a write that may still commit.
const DOUBT: Duration = Duration::from_secs(5);

/// A store that says when an entry was applied through it. Admission and this crate share one, so
/// a controller is woken by a write and never looks for one.
pub struct Watched<S> {
    store: Arc<S>,
    applied: watch::Sender<Index>,
}

impl<S: Store> Watched<S> {
    pub fn new(store: Arc<S>) -> Watched<S> {
        Watched { store, applied: watch::Sender::new(Index(0)) }
    }
}

/// Tells whoever follows the store of a commit's end.
fn mark(applied: &watch::Sender<Index>, out: &Result<Committed, StoreError>) {
    match out {
        Ok(c) => {
            applied.send_if_modified(|at| {
                let newer = c.verdict == Verdict::Applied && c.index > *at;
                if newer {
                    *at = c.index;
                }
                newer
            });
        }
        // It may still commit, so whoever waits looks, and looks again.
        Err(_) => {
            applied.send_modify(|_| ());
            let applied = applied.clone();
            tokio::spawn(async move {
                tokio::time::sleep(DOUBT).await;
                applied.send_modify(|_| ());
            });
        }
    }
}

impl<S: Store> Store for Watched<S> {
    type Reader = S::Reader;

    /// A task of its own sees it through. Whoever asked may leave before the answer, as a client
    /// that closes its connection does, and the store applies the entry all the same.
    async fn commit(&self, p: Proposal) -> Result<Committed, StoreError> {
        let (store, applied) = (Arc::clone(&self.store), self.applied.clone());
        let done = tokio::spawn(async move {
            let out = store.commit(p).await;
            mark(&applied, &out);
            out
        });
        // Not done: the process ends, or the store came to a fault in its code.
        done.await.unwrap_or(Err(StoreError::Unknown))
    }

    async fn read_latest(&self, b: Budget) -> Result<S::Reader, StoreError> {
        self.store.read_latest(b).await
    }

    async fn read_at(&self, at: Index, b: Budget) -> Result<S::Reader, StoreError> {
        self.store.read_at(at, b).await
    }

    fn now(&self) -> (i64, i64) {
        self.store.now()
    }

    fn term(&self) -> Result<u64, StoreError> {
        self.store.term()
    }
}

type Latest<'a> = Pin<Box<dyn Future<Output = Result<Box<dyn Reader>, StoreError>> + Send + 'a>>;

/// The store behind a box, as `ng-authz` and `ng-admission` have it.
trait Engine: Send + Sync + 'static {
    fn latest(&self, caller: Caller) -> Latest<'_>;
    fn at(&self, at: Index) -> Latest<'_>;
    fn now(&self) -> (i64, i64);
    fn term(&self) -> Result<u64, StoreError>;
}

impl<S: Store> Engine for Watched<S> {
    fn latest(&self, caller: Caller) -> Latest<'_> {
        Box::pin(async move { self.read_latest(budget(caller)).await.map(|r| Box::new(r) as Box<dyn Reader>) })
    }

    fn at(&self, at: Index) -> Latest<'_> {
        Box::pin(async move { self.read_at(at, budget(Caller::System)).await.map(|r| Box::new(r) as Box<dyn Reader>) })
    }

    fn now(&self) -> (i64, i64) {
        Store::now(self)
    }

    fn term(&self) -> Result<u64, StoreError> {
        Store::term(self)
    }
}

/// What was made of a row at one of its revisions.
type Made<T> = Mutex<HashMap<(Id, u64), Arc<T>>>;

/// The objects every read starts from, which never change.
#[derive(Clone, Copy)]
struct Base {
    root: Id,
    tenant_kind: Id,
    kind_kind: Id,
}

#[derive(Default)]
struct Known {
    base: OnceLock<Base>,
    kinds: Made<KindDef>,
    declarations: Made<Declared>,
    /// The tenant below the root that each tenant is in.
    lanes: Mutex<HashMap<Id, Id>>,
}

pub(crate) struct Stored {
    engine: Arc<dyn Engine>,
    applied: watch::Receiver<Index>,
    known: Known,
}

fn rd<T>(r: Result<T, ReadError>) -> Result<T, String> {
    r.map_err(|e| format!("the store's read failed: {e:?}"))
}

impl Stored {
    pub fn new<S: Store>(store: Arc<Watched<S>>) -> Stored {
        Stored { applied: store.applied.subscribe(), engine: store, known: Known::default() }
    }

    /// Marked changed whenever an entry was applied.
    pub fn applied(&self) -> watch::Receiver<Index> {
        self.applied.clone()
    }

    /// The wall clock and the running clock, in milliseconds.
    pub fn now(&self) -> (i64, i64) {
        self.engine.now()
    }

    /// The term the store's member leads in.
    pub fn term(&self) -> Result<u64, String> {
        self.engine.term().map_err(|e| format!("the store: {e:?}"))
    }

    /// Reads the store at its latest point. The reader ends with the call.
    pub async fn read<T>(&self, f: impl FnOnce(&Look<'_>) -> Result<T, String>) -> Result<T, String> {
        self.look(self.engine.latest(Caller::System), f).await
    }

    /// The same for a person, on the connections that people's reads take: however many ask, the
    /// controllers and the nodes' sessions have theirs.
    pub async fn read_for<T>(&self, who: Id, f: impl FnOnce(&Look<'_>) -> Result<T, String>) -> Result<T, String> {
        self.look(self.engine.latest(Caller::Tenant(who)), f).await
    }

    /// Reads the store as it was at an index.
    pub async fn read_at<T>(&self, at: Index, f: impl FnOnce(&Look<'_>) -> Result<T, String>) -> Result<T, String> {
        self.look(self.engine.at(at), f).await
    }

    async fn look<T>(&self, reader: Latest<'_>, f: impl FnOnce(&Look<'_>) -> Result<T, String>) -> Result<T, String> {
        let r = reader.await.map_err(|e| format!("the store: {e:?}"))?;
        tokio::task::block_in_place(|| f(&Look::open(&*r, &self.known)?))
    }
}

/// What an object is called, which is all that is known of one that is not there yet.
#[derive(Clone, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub struct Named {
    pub tenant: Id,
    pub kind: String,
    pub name: String,
}

/// An object's references in one field.
#[derive(Debug, Default)]
pub struct Refs {
    /// The objects they lead to, by the name each is written with.
    pub to: BTreeMap<String, Id>,
    /// Those that wait for their object. The one that takes the name ends the wait, and the object
    /// that refers does not change with it.
    pub waits: BTreeSet<Named>,
}

/// Who wrote an entry, and when.
#[derive(Clone, Debug)]
pub struct Written {
    /// None: it is no changeset.
    pub changeset: Option<Id>,
    /// Why, of a decision.
    pub reason: Option<String>,
    /// The name of its actor.
    pub by: String,
    pub wall: i64,
    pub running: i64,
}

/// A stored decision.
pub(crate) struct Decided {
    pub actor: Id,
    pub target: Id,
    pub running: i64,
}

/// The store at one read point, by name.
pub struct Look<'a> {
    r: &'a dyn Reader,
    known: &'a Known,
    pub root: Id,
    tenant_kind: Id,
    kind_kind: Id,
    pub point: Index,
    pub generation: Gen,
    pub cluster_version: u32,
    /// The kinds' rows it has read. Every object asks for its kind, and none changes at one point.
    kinds: RefCell<HashMap<Id, Rc<Row>>>,
    /// The root's kinds by name, None for a name that no kind has: one question asks for a dozen,
    /// and a kind's row is among the largest there are.
    by_name: RefCell<HashMap<String, Option<Kind>>>,
}

/// A kind's row and its definition.
type Kind = (Rc<Row>, Arc<KindDef>);

impl<'a> Look<'a> {
    fn open(r: &'a dyn Reader, known: &'a Known) -> Result<Look<'a>, String> {
        let point = r.point();
        let Base { root, tenant_kind, kind_kind } = match known.base.get() {
            Some(b) => *b,
            None => {
                let b = Look::base(r, point.index)?;
                *known.base.get_or_init(|| b)
            }
        };
        let (kinds, by_name) = (RefCell::default(), RefCell::default());
        Ok(Look { r, known, root, tenant_kind, kind_kind, point: point.index, generation: point.generation, cluster_version: point.cluster_version, kinds, by_name })
    }

    fn base(r: &dyn Reader, point: Index) -> Result<Base, String> {
        let missing = "the store has no bootstrap entry";
        // The root's kind is the tenant kind, whose kind is the kind of kinds. The root is found by
        // the bootstrap entry, which is the first that holds a proposal.
        let mut at = 1;
        let root = loop {
            match rd(r.entry(Index(at)))? {
                Some(e) => break e.tenant,
                None if at < point.0 => at += 1,
                None => return Err(missing.to_owned()),
            }
        };
        let tenant_kind = rd(r.get(root))?.ok_or(missing)?.kind;
        let kind_kind = rd(r.get(tenant_kind))?.ok_or(missing)?.kind;
        Ok(Base { root, tenant_kind, kind_kind })
    }

    pub(crate) fn get(&self, id: Id) -> Result<Option<Row>, String> {
        rd(self.r.get(id))
    }

    fn find(&self, tenant: Id, kind: Id, name: &str) -> Result<Option<Row>, String> {
        rd(self.r.find(tenant, kind, name))
    }

    /// A kind of the root, by name.
    pub(crate) fn kind(&self, name: &str) -> Result<Option<Kind>, String> {
        if let Some(known) = self.by_name.borrow().get(name) {
            return Ok(known.clone());
        }
        let found = match self.find(self.root, self.kind_kind, name)? {
            Some(row) => {
                let def = self.def(&row)?;
                Some((Rc::new(row), def))
            }
            None => None,
        };
        self.by_name.borrow_mut().insert(name.to_owned(), found.clone());
        Ok(found)
    }

    fn def(&self, krow: &Row) -> Result<Arc<KindDef>, String> {
        let mut defs = self.known.kinds.lock().unwrap_or_else(PoisonError::into_inner);
        if let Some(d) = defs.get(&(krow.id, krow.rev)) {
            return Ok(Arc::clone(d));
        }
        let d = if krow.id == self.kind_kind { kind_kind() } else { KindDef::from_fields(&krow.fields).map_err(|e| format!("kind {}: {e}", krow.name))? };
        let d = Arc::new(d);
        defs.insert((krow.id, krow.rev), Arc::clone(&d));
        Ok(d)
    }

    fn kind_row(&self, id: Id) -> Result<Option<Rc<Row>>, String> {
        if let Some(k) = self.kinds.borrow().get(&id) {
            return Ok(Some(Rc::clone(k)));
        }
        let Some(row) = self.get(id)?.map(Rc::new) else { return Ok(None) };
        self.kinds.borrow_mut().insert(id, Rc::clone(&row));
        Ok(Some(row))
    }

    pub(crate) fn kind_of(&self, row: &Row) -> Result<(Rc<Row>, Arc<KindDef>), String> {
        let krow = self.kind_row(row.kind)?.ok_or_else(|| format!("the kind of {} is missing", row.name))?;
        let def = self.def(&krow)?;
        Ok((krow, def))
    }

    /// An object with every field its kind has.
    pub fn seen(&self, row: &Row) -> Result<Seen, String> {
        self.with(row, |_| true, None)
    }

    /// An object with those of its kind's fields that a controller declared, and where a read of
    /// another is noted.
    pub(crate) fn with(&self, row: &Row, declared: impl Fn(&str) -> bool, undeclared: Option<&Arc<Undeclared>>) -> Result<Seen, String> {
        let (krow, def) = self.kind_of(row)?;
        let shown = |f: &SubField| display(&f.ty, &def.read(f, row.fields.get(&f.id)));
        let fields: Map<String, Json> = def.fields.iter().filter(|f| declared(&f.name)).map(|f| (f.name.clone(), shown(f))).collect();
        Ok(Seen {
            id: row.id,
            tenant: row.tenant,
            kind: krow.name.clone(),
            name: row.name.clone(),
            state: row.state,
            rev: row.rev,
            index: row.index,
            target: row.target,
            fields,
            undeclared: undeclared.cloned(),
        })
    }

    pub fn object(&self, id: Id) -> Result<Option<Seen>, String> {
        self.get(id)?.map(|r| self.seen(&r)).transpose()
    }

    /// A live object of the root tenant.
    pub fn named(&self, kind: &str, name: &str) -> Result<Option<Seen>, String> {
        self.named_in(self.root, kind, name)
    }

    /// A live object of a root kind in a tenant.
    pub fn named_in(&self, tenant: Id, kind: &str, name: &str) -> Result<Option<Seen>, String> {
        self.row_in(tenant, kind, name)?.map(|r| self.seen(&r)).transpose()
    }

    pub(crate) fn row_in(&self, tenant: Id, kind: &str, name: &str) -> Result<Option<Row>, String> {
        let Some((krow, _)) = self.kind(kind)? else { return Ok(None) };
        self.find(tenant, krow.id, name)
    }

    fn all<T>(&self, page: impl Fn(Page) -> Result<Paged<T>, ReadError>) -> Result<Vec<T>, String> {
        let (mut out, mut after) = (Vec::new(), None);
        loop {
            let p = rd(page(Page { after: after.take(), limit: 0 }))?;
            out.extend(p.items);
            after = p.next;
            if after.is_none() {
                return Ok(out);
            }
        }
    }

    /// The live decisions about an object, with every field.
    pub fn decisions(&self, about: Id) -> Result<Vec<Seen>, String> {
        self.about(about)?.iter().map(|row| self.seen(row)).collect()
    }

    /// Those that have ended, as each was last.
    pub fn past_decisions(&self, about: Id) -> Result<Vec<Seen>, String> {
        self.all(|p| self.r.about(about, p))?.iter().filter(|r| r.state != State::Live).map(|row| self.seen(row)).collect()
    }

    /// An object at its revisions, the newest first, until this says that no more are asked for.
    pub fn revisions(&self, id: Id, mut more: impl FnMut(Seen) -> bool) -> Result<(), String> {
        self.history(id, |row| Ok(more(self.seen(&row)?)))
    }

    /// The live decisions about an object.
    pub(crate) fn about(&self, target: Id) -> Result<Vec<Row>, String> {
        Ok(self.all(|p| self.r.about(target, p))?.into_iter().filter(|r| r.state == State::Live).collect())
    }

    /// The objects that an object's references lead to, now: of one field, or of every one.
    pub fn refers_to(&self, from: Id, field: Option<&str>) -> Result<Vec<Id>, String> {
        let of = match (field, self.get(from)?) {
            (None, _) => None,
            (Some(_), None) => return Ok(Vec::new()),
            (Some(name), Some(row)) => match self.field_of(&row, name)? {
                Some(f) => Some(f),
                None => return Ok(Vec::new()),
            },
        };
        let refs = rd(self.r.refs_from(from))?;
        Ok(refs.into_iter().filter(|r| of.is_none_or(|f| f == r.field)).filter_map(|r| r.r.target).collect())
    }

    /// The node that a row refers to by its field `node`: by the identity that it holds, and never by
    /// the name. A node's name is free once the node is removed, and the next to have it is another
    /// machine, which has nothing of the first (ADR 0014). The node may have been removed since. None:
    /// the row has ended, and refers to nothing.
    pub fn node_of(&self, row: Id) -> Result<Option<Id>, String> {
        Ok(self.refers_to(row, Some("node"))?.into_iter().next())
    }

    /// Whether an object is there and was not retired.
    pub fn is_live(&self, id: Id) -> Result<bool, String> {
        Ok(self.get(id)?.is_some_and(|row| row.state == State::Live))
    }

    /// An object's references in one field, as they are now.
    pub fn refs(&self, from: &Seen, field: &str) -> Result<Refs, String> {
        let row = self.get(from.id)?.ok_or("an object that was read is not there")?;
        let mut out = Refs::default();
        let Some(of) = self.field_of(&row, field)? else { return Ok(out) };
        for r in rd(self.r.refs_from(from.id))?.into_iter().filter(|r| r.field == of).map(|r| r.r) {
            if let Some(id) = r.target {
                out.to.insert(r.name, id);
            } else {
                let kind = self.kind_row(r.kind)?.ok_or("the kind of a reference is missing")?.name.clone();
                out.waits.insert(Named { tenant: r.tenant, kind, name: r.name });
            }
        }
        Ok(out)
    }

    fn field_of(&self, row: &Row, name: &str) -> Result<Option<FieldId>, String> {
        Ok(self.kind_of(row)?.1.field(name).map(|f| f.id))
    }

    /// The objects of a root kind that refer to an object, by one field or by any.
    pub(crate) fn referrers(&self, to: Id, kind: &str, field: Option<&str>) -> Result<Vec<Row>, String> {
        let Some((krow, def)) = self.kind(kind)? else { return Ok(Vec::new()) };
        let of = field.map(|name| def.field(name).map(|f| f.id));
        let (mut out, mut seen) = (Vec::new(), HashSet::new());
        for r in self.all(|p| self.r.refs_to(to, p))? {
            // A field's identity is its kind's own, so the kind is asked too.
            if of.is_none_or(|f| f == Some(r.field)) && seen.insert(r.from) {
                out.extend(self.get(r.from)?.filter(|row| row.kind == krow.id && row.state != State::Retired));
            }
        }
        Ok(out)
    }

    /// The name of a kind of the root. None: it is a tenant's own, and another tenant may have one
    /// of the same name.
    pub(crate) fn kind_named(&self, kind: Id) -> Result<Option<String>, String> {
        Ok(self.kind_row(kind)?.filter(|k| k.tenant == self.root).map(|k| k.name.clone()))
    }

    /// The tenant below the root that a tenant is in, or the root for the root itself.
    pub(crate) fn lane(&self, tenant: Id) -> Result<Id, String> {
        let mut lanes = self.known.lanes.lock().unwrap_or_else(PoisonError::into_inner);
        if let Some(top) = lanes.get(&tenant) {
            return Ok(*top);
        }
        let mut top = tenant;
        while top != self.root {
            let above = self.get(top)?.ok_or("a tenant is missing")?.tenant;
            if above == self.root {
                break;
            }
            top = above;
        }
        lanes.insert(tenant, top);
        Ok(top)
    }

    /// A controller's declaration as the store holds it. None: the store has none by this name.
    pub(crate) fn declaration(&self, name: &str) -> Result<Option<Arc<Declared>>, String> {
        let Some((krow, def)) = self.kind(CONTROLLER)? else { return Ok(None) };
        self.find(self.root, krow.id, name)?.map(|row| self.declared(&def, &row)).transpose()
    }

    fn declared(&self, def: &KindDef, row: &Row) -> Result<Arc<Declared>, String> {
        let mut known = self.known.declarations.lock().unwrap_or_else(PoisonError::into_inner);
        if let Some(d) = known.get(&(row.id, row.rev)) {
            return Ok(Arc::clone(d));
        }
        let d = Arc::new(Declared::new(row.rev, Declaration::of(&row.name, def, &row.fields)?));
        known.insert((row.id, row.rev), Arc::clone(&d));
        Ok(d)
    }

    /// Every controller's declaration, in the order their reads and writes give.
    pub(crate) fn declarations(&self) -> Result<Vec<Arc<Declared>>, String> {
        let Some((_, def)) = self.kind(CONTROLLER)? else { return Ok(Vec::new()) };
        let all = self.everywhere(CONTROLLER)?.iter().map(|row| self.declared(&def, row)).collect::<Result<Vec<_>, _>>()?;
        let of: Vec<Declaration> = all.iter().map(|d| d.of.clone()).collect();
        let order = ng_kinds::order(&of).map_err(|names| format!("the controllers {} have no order", names.join(", ")))?;
        Ok(order.iter().filter_map(|name| all.iter().find(|d| d.of.name == **name).cloned()).collect())
    }

    /// Whether a kind of the root holds decisions, which are about the object they name.
    pub(crate) fn is_decision(&self, kind: &str) -> Result<bool, String> {
        Ok(self.kind(kind)?.is_some_and(|(_, def)| def.class == Class::Decision))
    }

    /// The live objects of a root kind that refer to an object by this field.
    pub fn referring(&self, to: Id, kind: &str, field: &str) -> Result<Vec<Seen>, String> {
        self.referrers(to, kind, Some(field))?.iter().filter(|row| row.state == State::Live).map(|row| self.seen(row)).collect()
    }

    /// The live placements on a node.
    pub fn placed_on(&self, node: Id) -> Result<Vec<Seen>, String> {
        self.referring(node, "placement", "node")
    }

    /// The live objects of a root kind in every tenant.
    pub fn every(&self, kind: &str) -> Result<Vec<Seen>, String> {
        self.everywhere(kind)?.iter().map(|row| self.seen(row)).collect()
    }

    /// The live objects of a root kind in every tenant, or of every declared kind.
    pub(crate) fn everywhere(&self, kind: &str) -> Result<Vec<Row>, String> {
        self.from(self.root, kind)
    }

    /// The live objects of a root kind in one tenant.
    pub fn within(&self, tenant: Id, kind: &str) -> Result<Vec<Seen>, String> {
        let Some((krow, _)) = self.kind(kind)? else { return Ok(Vec::new()) };
        self.all(|p| self.r.list(tenant, krow.id, p))?.iter().filter(|r| r.state == State::Live).map(|row| self.seen(row)).collect()
    }

    /// The live volumes of a tenant that are being made from a backup or of a copy, and are not whole.
    pub fn restoring(&self, tenant: Id) -> Result<Vec<Id>, String> {
        let mut out = Vec::new();
        for v in self.within(tenant, "volume")?.into_iter().filter(|v| !v.text("from_node").is_empty()) {
            if !self.is_whole(v.id)? {
                out.push(v.id);
            }
        }
        Ok(out)
    }

    /// Whether the store has it that a volume's data is there.
    pub fn is_whole(&self, volume: Id) -> Result<bool, String> {
        Ok(self.decisions(volume)?.iter().any(|r| r.kind == "volume_node" && r.text("contents") == "existing"))
    }

    /// The volume that is to become of a copy that is set aside, and is not made yet. It may be deleted
    /// itself, and its node not have said what became of it.
    pub fn becomes(&self, copy: &Seen) -> Result<Option<Id>, String> {
        let mut all = self.within(copy.tenant, "volume")?;
        for row in self.within(copy.tenant, "volume_node")?.into_iter().filter(|row| row.text("state") == "fixed") {
            all.extend(row.target.map(|id| self.object(id)).transpose()?.flatten().filter(|v| !v.live()));
        }
        let of = id_text(copy.id);
        for v in all.into_iter().filter(|v| v.text("from_copy") == of) {
            if !self.is_whole(v.id)? {
                return Ok(Some(v.id));
            }
        }
        Ok(None)
    }

    /// The volumes that an entry replaced in a tenant, as they were: each ended there, and another of its
    /// name began.
    pub fn replaced(&self, at: Index, tenant: Id) -> Result<Vec<Seen>, String> {
        let (began, ended): (Vec<Seen>, Vec<Seen>) = self.wrote(at)?.into_iter().filter(|v| v.kind == "volume" && v.tenant == tenant).partition(Seen::live);
        Ok(ended.into_iter().filter(|was| began.iter().any(|v| v.rev == 1 && v.name == was.name)).collect())
    }

    /// The entry of a restore that has set the hold of this workload: the one since which it is held also
    /// made a volume from a backup or of a copy, of a name that the workload mounts. None: it is not held, or somebody
    /// else holds it. A hold that stood when a restore came is not that restore's.
    pub fn held_by_restore(&self, w: &Seen) -> Result<Option<Index>, String> {
        if !holds(w) {
            return Ok(None);
        }
        let mut since = w.index;
        self.revisions(w.id, |r| {
            let held = holds(&r);
            since = if held { r.index } else { since };
            held
        })?;
        let mounts = |name: &str| w.value("mounts").as_array().into_iter().flatten().any(|m| m["volume"] == name);
        let made = |v: &Seen| v.kind == "volume" && v.rev == 1 && !v.text("from_node").is_empty() && v.tenant == w.tenant && mounts(&v.name);
        Ok(self.wrote(since)?.iter().any(made).then_some(since))
    }

    /// The live objects of a root kind in a tenant and in those below it.
    pub fn below(&self, top: Id, kind: &str) -> Result<Vec<Seen>, String> {
        self.from(top, kind)?.iter().map(|row| self.seen(row)).collect()
    }

    fn from(&self, top: Id, kind: &str) -> Result<Vec<Row>, String> {
        let any = kind == ANY_KIND;
        let named = if any { Vec::new() } else { self.kind(kind)?.iter().map(|(krow, _)| krow.id).collect() };
        // Each tenant with the kinds it may have objects of: those of the tenants above are its too.
        let (mut out, mut tenants) = (Vec::new(), vec![(top, named)]);
        while let Some((t, mut kinds)) = tenants.pop() {
            if any {
                for k in self.all(|p| self.r.list(t, self.kind_kind, p))?.iter().filter(|k| k.state == State::Live) {
                    if self.def(k)?.class == Class::Declared {
                        kinds.push(k.id);
                    }
                }
            }
            for kind in &kinds {
                out.extend(self.all(|p| self.r.list(t, *kind, p))?.into_iter().filter(|r| r.state == State::Live));
            }
            let below = self.all(|p| self.r.list(t, self.tenant_kind, p))?;
            // The root tenant is an object of its own tenant.
            tenants.extend(below.iter().map(|r| r.id).filter(|id| *id != self.root).map(|id| (id, kinds.clone())));
        }
        Ok(out)
    }

    /// The live secrets of the root whose names are kept for a controller.
    pub(crate) fn own_secrets(&self, controller: &str) -> Result<Vec<Row>, String> {
        let Some((krow, _)) = self.kind("secret")? else { return Ok(Vec::new()) };
        let all = self.all(|p| self.r.list(self.root, krow.id, p))?;
        Ok(all.into_iter().filter(|row| row.state == State::Live && ng_admission::own_secret(&row.name) == Some(controller)).collect())
    }

    /// The gateway that serves a route, or the routes of a tenant that name none
    /// ([`ng_admission::gateway_of`]).
    pub fn gateway_of(&self, of: Id) -> Result<Option<Id>, String> {
        ng_admission::gateway_of(self.r, of)
    }

    /// The tenants whose routes a gateway serves when they name none ([`ng_admission::tenants_of`]).
    pub fn tenants_of(&self, gateway: Id) -> Result<BTreeSet<Id>, String> {
        ng_admission::tenants_of(self.r, gateway)
    }

    /// The persons that routes for members let in.
    pub fn members(&self) -> Result<Members, String> {
        Members::read(self.r)
    }

    /// The live object with a name, of an object's kind and in its tenant.
    pub(crate) fn sibling(&self, of: Id, name: &str) -> Result<Option<Id>, String> {
        let Some(row) = self.get(of)? else { return Ok(None) };
        Ok(self.find(row.tenant, row.kind, name)?.map(|r| r.id))
    }

    /// A tenant and those above it, the nearest first.
    pub fn above(&self, tenant: Id) -> Result<Vec<Id>, String> {
        let mut out = vec![tenant];
        while let Some(at) = out.last().copied().filter(|at| *at != self.root) {
            out.push(self.get(at)?.ok_or("a tenant is missing")?.tenant);
        }
        Ok(out)
    }

    /// A tenant as people write it, `root/a/b`, whatever its state.
    pub fn path(&self, tenant: Id) -> Result<String, String> {
        let mut names = vec!["root".to_owned()];
        let above = self.above(tenant)?;
        for id in above.iter().rev().skip(1) {
            names.extend(self.get(*id)?.map(|t| t.name));
        }
        Ok(names.join("/"))
    }

    /// The definition of an object's kind.
    pub fn defined(&self, of: Id) -> Result<Option<Arc<KindDef>>, String> {
        self.get(of)?.map(|row| Ok(self.kind_of(&row)?.1)).transpose()
    }

    /// The objects that one entry wrote, each as the entry left it.
    pub fn wrote(&self, at: Index) -> Result<Vec<Seen>, String> {
        let Some((changes, _)) = self.part(Index(at.0.saturating_sub(1)))? else { return Err(format!("the changes of index {} are not held any more", at.0)) };
        let mut out = Vec::new();
        for c in changes.iter().filter(|c| c.index == at) {
            self.history(c.id, |row| {
                let its = row.index == at;
                if its {
                    out.push(self.seen(&row)?);
                }
                Ok(!its)
            })?;
        }
        Ok(out)
    }

    /// Whether a tenant and all those above it are there. In one that is not, nothing is written.
    pub(crate) fn lives(&self, tenant: Id) -> Result<bool, String> {
        let mut at = tenant;
        while at != self.root {
            match self.get(at)?.filter(|t| t.state == State::Live) {
                Some(t) => at = t.tenant,
                None => return Ok(false),
            }
        }
        Ok(true)
    }

    /// An object at its revisions, the newest first, until this says that no more are asked for.
    pub(crate) fn history(&self, id: Id, mut more: impl FnMut(Row) -> Result<bool, String>) -> Result<(), String> {
        let mut after = None;
        loop {
            let p = rd(self.r.history(id, Page { after: after.take(), limit: 0 }))?;
            for row in p.items {
                if !more(row)? {
                    return Ok(());
                }
            }
            after = p.next;
            if after.is_none() {
                return Ok(());
            }
        }
    }

    /// Who wrote an entry, and when.
    pub fn written(&self, at: Index) -> Result<Option<Written>, String> {
        let Some(e) = rd(self.r.entry(at))? else { return Ok(None) };
        let (changeset, reason) = match e.body {
            Body::Changeset { id, .. } => (Some(id), None),
            Body::Decision { reason, .. } => (None, Some(reason)),
            Body::Bootstrap { .. } | Body::Finalize { .. } => (None, None),
        };
        let by = self.get(e.actor)?.map(|a| a.name).unwrap_or_default();
        Ok(Some(Written { changeset, reason, by, wall: e.time, running: e.running }))
    }

    /// The decisions stored since a time on the running clock, the oldest first, each with the
    /// actor that made it and what it is about; and the last entry before them.
    pub(crate) fn decided_since(&self, running: i64) -> Result<(Vec<Decided>, Index), String> {
        let (mut out, mut at) = (Vec::new(), self.point.0);
        while at > 0 {
            if let Some(e) = rd(self.r.entry(Index(at)))? {
                if e.running < running {
                    break;
                }
                if let (Body::Decision { target: Some(target), .. }, Verdict::Applied) = (e.body, e.verdict) {
                    out.push(Decided { actor: e.actor, target, running: e.running });
                }
            }
            at -= 1;
        }
        out.reverse();
        Ok((out, Index(at)))
    }

    /// The actor that a controller's decisions are stored under.
    pub(crate) fn actor_of(&self, controller: &str) -> Result<Option<Id>, String> {
        Ok(self.named("actor", &actor_name(controller))?.map(|a| a.id))
    }

    /// The first changes after an index, and whether they are all of them. None: they are not held
    /// any more, so anything may have changed.
    pub(crate) fn part(&self, after: Index) -> Result<Option<(Vec<Change>, bool)>, String> {
        const MOST: u32 = 1_000;
        match self.r.changed(after, MOST) {
            Ok(Changes::All(c)) => Ok(Some((c, true))),
            Ok(Changes::Part(c)) if c.is_empty() => Err("the store gave an empty part of its changes".into()),
            Ok(Changes::Part(c)) => Ok(Some((c, false))),
            Err(ReadError::Reset) => Ok(None),
            Err(e @ (ReadError::Expired | ReadError::Engine(_))) => rd(Err(e)),
        }
    }

    /// The objects that changed after an index, each with its kind's name. None: they are not held
    /// any more, so anything may have.
    pub fn changed(&self, after: Index) -> Result<Option<Vec<(Id, String)>>, String> {
        let (mut out, mut after) = (Vec::new(), after);
        loop {
            let Some((changes, all)) = self.part(after)? else { return Ok(None) };
            for c in &changes {
                out.push((c.id, self.kind_named(c.kind)?.unwrap_or_default()));
                after = c.index;
            }
            if all {
                return Ok(Some(out));
            }
        }
    }
}
