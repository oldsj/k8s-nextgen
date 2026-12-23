//! The store as this crate has it: what changed, and its objects by name at one read point. It
//! only reads; a decision is written by `ng-admission`.

use crate::Seen;
use ng_kinds::{CONTROLLER, Declaration, KindDef, SubField, display, kind_kind};
use ng_model::{Budget, Caller, Changes, Committed, Gen, Id, Index, Page, Paged, Proposal, Row, State, Verdict};
use ng_storeapi::{ReadError, Reader, Store, StoreError};
use serde_json::{Map, Value as Json};
use std::collections::HashMap;
use std::pin::Pin;
use std::sync::{Arc, Mutex, PoisonError};
use tokio::sync::watch;

const BUDGET: Budget = Budget { caller: Caller::System, millis: 5000 };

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

impl<S: Store> Store for Watched<S> {
    type Reader = S::Reader;

    async fn commit(&self, p: Proposal) -> Result<Committed, StoreError> {
        let out = self.store.commit(p).await;
        match &out {
            Ok(c) => {
                self.applied.send_if_modified(|at| {
                    let newer = c.verdict == Verdict::Applied && c.index > *at;
                    if newer {
                        *at = c.index;
                    }
                    newer
                });
            }
            // It may still commit, so whoever waits looks.
            Err(_) => self.applied.send_modify(|_| ()),
        }
        out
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
    fn latest(&self) -> Latest<'_>;
    fn now(&self) -> (i64, i64);
    fn term(&self) -> Result<u64, StoreError>;
}

impl<S: Store> Engine for Watched<S> {
    fn latest(&self) -> Latest<'_> {
        Box::pin(async { self.read_latest(BUDGET).await.map(|r| Box::new(r) as Box<dyn Reader>) })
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

#[derive(Default)]
struct Known {
    kinds: Made<KindDef>,
    /// With the revision each is of.
    declarations: Made<(u64, Declaration)>,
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
        let r = self.engine.latest().await.map_err(|e| format!("the store: {e:?}"))?;
        tokio::task::block_in_place(|| f(&Look::open(&*r, &self.known)?))
    }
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
}

impl<'a> Look<'a> {
    fn open(r: &'a dyn Reader, known: &'a Known) -> Result<Look<'a>, String> {
        let missing = "the store has no bootstrap entry";
        // The root's kind is the tenant kind, whose kind is the kind of kinds. The root is found by
        // the bootstrap entry, which is the first that holds a proposal.
        let mut at = 1;
        let point = r.point();
        let root = loop {
            match rd(r.entry(Index(at)))? {
                Some(e) => break e.tenant,
                None if at < point.index.0 => at += 1,
                None => return Err(missing.to_owned()),
            }
        };
        let tenant_kind = rd(r.get(root))?.ok_or(missing)?.kind;
        let kind_kind = rd(r.get(tenant_kind))?.ok_or(missing)?.kind;
        Ok(Look { r, known, root, tenant_kind, kind_kind, point: point.index, generation: point.generation, cluster_version: point.cluster_version })
    }

    pub(crate) fn get(&self, id: Id) -> Result<Option<Row>, String> {
        rd(self.r.get(id))
    }

    fn find(&self, tenant: Id, kind: Id, name: &str) -> Result<Option<Row>, String> {
        rd(self.r.find(tenant, kind, name))
    }

    /// A kind of the root, by name.
    pub(crate) fn kind(&self, name: &str) -> Result<Option<(Row, Arc<KindDef>)>, String> {
        let Some(row) = self.find(self.root, self.kind_kind, name)? else { return Ok(None) };
        let def = self.def(&row)?;
        Ok(Some((row, def)))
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

    pub(crate) fn kind_of(&self, row: &Row) -> Result<(Row, Arc<KindDef>), String> {
        let krow = self.get(row.kind)?.ok_or_else(|| format!("the kind of {} is missing", row.name))?;
        let def = self.def(&krow)?;
        Ok((krow, def))
    }

    /// An object with every field its kind has.
    pub fn seen(&self, row: &Row) -> Result<Seen, String> {
        self.with(row, |_| true)
    }

    /// An object with those of its kind's fields that a controller declared.
    pub(crate) fn with(&self, row: &Row, declared: impl Fn(&str) -> bool) -> Result<Seen, String> {
        let (krow, def) = self.kind_of(row)?;
        let shown = |f: &SubField| display(&f.ty, &def.read(f, row.fields.get(&f.id)));
        let fields: Map<String, Json> = def.fields.iter().filter(|f| declared(&f.name)).map(|f| (f.name.clone(), shown(f))).collect();
        Ok(Seen {
            id: row.id,
            tenant: row.tenant,
            kind: krow.name,
            name: row.name.clone(),
            state: row.state,
            rev: row.rev,
            index: row.index,
            target: row.target,
            fields,
        })
    }

    pub fn object(&self, id: Id) -> Result<Option<Seen>, String> {
        self.get(id)?.map(|r| self.seen(&r)).transpose()
    }

    /// A live object of the root tenant.
    pub fn named(&self, kind: &str, name: &str) -> Result<Option<Seen>, String> {
        let Some((krow, _)) = self.kind(kind)? else { return Ok(None) };
        self.find(self.root, krow.id, name)?.map(|r| self.seen(&r)).transpose()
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

    /// The live decisions about an object.
    pub(crate) fn about(&self, target: Id) -> Result<Vec<Row>, String> {
        Ok(self.all(|p| self.r.about(target, p))?.into_iter().filter(|r| r.state == State::Live).collect())
    }

    /// A controller's declaration as the store holds it, with its revision.
    pub(crate) fn declaration(&self, name: &str) -> Result<Arc<(u64, Declaration)>, String> {
        let missing = || format!("there is no controller {name}");
        let (krow, def) = self.kind(CONTROLLER)?.ok_or_else(missing)?;
        let row = self.find(self.root, krow.id, name)?.ok_or_else(missing)?;
        let mut known = self.known.declarations.lock().unwrap_or_else(PoisonError::into_inner);
        if let Some(d) = known.get(&(row.id, row.rev)) {
            return Ok(Arc::clone(d));
        }
        let d = Arc::new((row.rev, Declaration::of(name, &def, &row.fields)?));
        known.insert((row.id, row.rev), Arc::clone(&d));
        Ok(d)
    }

    /// The live placements on a node.
    pub fn placed_on(&self, node: Id) -> Result<Vec<Seen>, String> {
        let Some((krow, _)) = self.kind("placement")? else { return Ok(Vec::new()) };
        let mut out = Vec::new();
        for from in self.all(|p| self.r.refs_to(node, p))? {
            if let Some(row) = self.get(from.from)?.filter(|r| r.kind == krow.id && r.state == State::Live) {
                out.push(self.seen(&row)?);
            }
        }
        Ok(out)
    }

    /// The live objects of a root kind in every tenant.
    pub(crate) fn everywhere(&self, kind: &str) -> Result<Vec<Row>, String> {
        let Some((krow, _)) = self.kind(kind)? else { return Ok(Vec::new()) };
        let (mut out, mut tenants) = (Vec::new(), vec![self.root]);
        while let Some(t) = tenants.pop() {
            out.extend(self.all(|p| self.r.list(t, krow.id, p))?.into_iter().filter(|r| r.state == State::Live));
            let below = self.all(|p| self.r.list(t, self.tenant_kind, p))?;
            // The root tenant is an object of its own tenant.
            tenants.extend(below.iter().map(|r| r.id).filter(|id| *id != self.root));
        }
        Ok(out)
    }

    /// The objects that changed after an index, with their kinds' names. `None`: too many to follow
    /// one by one, or not held any more, so anything may have.
    pub fn changed(&self, after: Index) -> Result<Option<Vec<(Id, String)>>, String> {
        const MOST: u32 = 1_000;
        let changes = match self.r.changed(after, MOST) {
            Ok(Changes::All(c)) => c,
            Ok(Changes::Part(_)) | Err(ReadError::Reset) => return Ok(None),
            Err(e @ (ReadError::Expired | ReadError::Engine(_))) => return rd(Err(e)),
        };
        let named = |c: &ng_model::Change| Ok((c.id, self.get(c.kind)?.map(|k| k.name).unwrap_or_default()));
        changes.iter().map(named).collect::<Result<_, String>>().map(Some)
    }
}
