//! The store behind a trait, kept in memory. Every commit makes a new snapshot that shares
//! unchanged rows with the one before (`Arc`), so a read at any index is that index's snapshot.
//! No log, no disk, no Raft: that is another track. Memory grows with every entry.

use crate::authz::ReadProof;
use crate::kinds::{FieldId, Value};
use std::collections::BTreeMap;
use std::sync::{Arc, RwLock};
use uuid::Uuid;

pub type Id = Uuid;

/// One reference an object holds, with its target once resolved.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct RefRow {
    pub field: String,
    pub pos: usize,
    pub kind: String,
    pub name: String,
    /// The tenant the reference resolves in: the object's own, or the root for a root-only kind.
    pub scope: Id,
    pub target: Option<Id>,
}

/// One live object at one revision.
#[derive(Clone, Debug)]
pub struct Row {
    pub id: Id,
    pub tenant: Id,
    pub kind: String,
    pub name: String,
    pub rev: u64,
    /// The index of the entry that wrote this revision. A reference resolving later moves it not.
    pub index: u64,
    pub changeset: Id,
    pub writer: String,
    pub fields: BTreeMap<FieldId, Value>,
    pub refs: Vec<RefRow>,
}

#[derive(Clone, Debug)]
pub struct ChangesetRow {
    pub id: Id,
    pub tenant: Id,
    pub writer: String,
    pub request_id: Option<Id>,
    pub diff_hash: String,
    pub changes: usize,
    pub outcomes: usize,
    pub index: u64,
}

/// What a request ID was first used for: its content's hash and the reply's objects.
#[derive(Clone, Debug)]
pub struct RequestRow {
    pub id: Id,
    pub content: String,
    pub changeset: Id,
    pub index: u64,
    pub objects: Vec<ReplyObject>,
}

#[derive(Clone, Debug)]
pub struct ReplyObject {
    pub op: &'static str,
    pub kind: String,
    pub name: String,
    pub id: Id,
    pub rev: u64,
}

pub enum Write {
    /// Insert or update. `prev` is the revision replaced, or none for an insert.
    Put { row: Row, prev: Option<u64> },
    /// The object retires and its tombstone is written in the same entry.
    Retire { id: Id, prev: u64 },
    /// A waiting reference resolves, with no new revision of its holder.
    Resolve { id: Id, field: String, pos: usize, target: Id },
}

/// One log entry's worth of change, applied whole or not at all.
pub struct Entry {
    pub index: u64,
    pub writes: Vec<Write>,
    pub changeset: ChangesetRow,
    pub request: Option<RequestRow>,
    /// A tenant made by this entry: its object's identity and its path.
    pub tenants: Vec<(Id, String)>,
}

#[derive(Debug)]
pub enum StoreError {
    WrongIndex { want: u64, got: u64 },
    WrongPrev { id: Id },
    NameTaken { kind: String, name: String },
    Missing { id: Id },
    Dangling { target: Id, holder: Id },
}

pub trait Store: Send + Sync {
    fn last(&self) -> u64;
    fn now(&self) -> Arc<Snapshot>;
    fn at(&self, index: u64) -> Option<Arc<Snapshot>>;
    fn commit(&self, e: Entry) -> Result<u64, StoreError>;
}

/// The store's state at one index: a read view.
#[derive(Clone, Default)]
pub struct Snapshot {
    pub index: u64,
    objects: BTreeMap<Id, Arc<Row>>,
    names: BTreeMap<(Id, String, String), Id>,
    tenants: BTreeMap<String, Id>,
    changesets: BTreeMap<Id, Vec<Arc<ChangesetRow>>>,
    requests: BTreeMap<Id, Arc<RequestRow>>,
    root: Id,
}

impl Snapshot {
    pub fn root(&self) -> Id {
        self.root
    }
    pub fn tenant_id(&self, path: &str) -> Option<Id> {
        self.tenants.get(path).copied()
    }
    pub fn tenant_path(&self, id: Id) -> Option<&str> {
        self.tenants.iter().find(|(_, t)| **t == id).map(|(p, _)| p.as_str())
    }

    // ---- Reads a person's request makes: each needs a proof that the caller may read the
    // tenant, and reads that tenant only. ----

    pub fn object(&self, p: &ReadProof<'_>, kind: &str, name: &str) -> Option<&Arc<Row>> {
        self.find(p.tenant(), kind, name)
    }
    pub fn changesets(&self, p: &ReadProof<'_>) -> &[Arc<ChangesetRow>] {
        self.changesets.get(&p.tenant()).map(|v| v.as_slice()).unwrap_or(&[])
    }
    /// The kind and name of any object, for a refusal that names it.
    pub fn describe(&self, p: &ReadProof<'_>, id: Id) -> Option<(&str, &str)> {
        self.objects.get(&id).filter(|r| r.tenant == p.tenant()).map(|r| (r.kind.as_str(), r.name.as_str()))
    }

    // ---- Reads admission makes under the store's own rules, across tenants. ----

    pub fn find(&self, tenant: Id, kind: &str, name: &str) -> Option<&Arc<Row>> {
        self.names.get(&(tenant, kind.to_owned(), name.to_owned())).and_then(|id| self.objects.get(id))
    }
    pub fn get(&self, id: Id) -> Option<&Arc<Row>> {
        self.objects.get(&id)
    }
    /// Every live object, for the reference rule's scans. No index by target: a full scan.
    pub fn all(&self) -> impl Iterator<Item = &Arc<Row>> {
        self.objects.values()
    }
    pub fn request(&self, id: Id) -> Option<&Arc<RequestRow>> {
        self.requests.get(&id)
    }

    fn apply(&self, e: &Entry) -> Result<Snapshot, StoreError> {
        let mut s = self.clone();
        s.index = e.index;
        for w in &e.writes {
            match w {
                Write::Put { row, prev } => {
                    let cur = s.objects.get(&row.id).map(|r| r.rev);
                    if cur != *prev {
                        return Err(StoreError::WrongPrev { id: row.id });
                    }
                    let key = (row.tenant, row.kind.clone(), row.name.clone());
                    if prev.is_none() && s.names.contains_key(&key) {
                        return Err(StoreError::NameTaken { kind: row.kind.clone(), name: row.name.clone() });
                    }
                    s.names.insert(key, row.id);
                    let mut row = row.clone();
                    row.index = e.index;
                    s.objects.insert(row.id, Arc::new(row));
                }
                Write::Retire { id, prev } => {
                    let row = s.objects.remove(id).ok_or(StoreError::Missing { id: *id })?;
                    if row.rev != *prev {
                        return Err(StoreError::WrongPrev { id: *id });
                    }
                    s.names.remove(&(row.tenant, row.kind.clone(), row.name.clone()));
                    if row.kind == "tenant" {
                        s.tenants.retain(|_, t| *t != row.id);
                    }
                }
                Write::Resolve { id, field, pos, target } => {
                    let row = s.objects.get_mut(id).ok_or(StoreError::Missing { id: *id })?;
                    let r = Arc::make_mut(row);
                    for rr in r.refs.iter_mut().filter(|rr| &rr.field == field && rr.pos == *pos) {
                        rr.target = Some(*target);
                    }
                }
            }
        }
        // The store's own rule (ADR 0008): no tombstone of an object a reference still resolves to.
        #[cfg(not(feature = "break-refcheck"))]
        for w in &e.writes {
            if let Write::Retire { id, .. } = w
                && let Some(holder) = s.objects.values().find(|r| r.refs.iter().any(|rr| rr.target == Some(*id)))
            {
                return Err(StoreError::Dangling { target: *id, holder: holder.id });
            }
        }
        for (id, path) in &e.tenants {
            s.tenants.insert(path.clone(), *id);
        }
        s.changesets.entry(e.changeset.tenant).or_default().push(Arc::new(e.changeset.clone()));
        if let Some(r) = &e.request {
            s.requests.insert(r.id, Arc::new(r.clone()));
        }
        Ok(s)
    }
}

/// The store kept in memory: every snapshot, by index.
pub struct MemStore {
    snaps: RwLock<Vec<Arc<Snapshot>>>,
}

impl MemStore {
    /// A store whose first entry, index 1, holds the root tenant.
    pub fn new() -> MemStore {
        let root = Uuid::now_v7();
        let mut s = Snapshot { index: 1, root, ..Default::default() };
        s.tenants.insert("root".to_owned(), root);
        // Index 0 is no index: nothing is there.
        let zero = Snapshot { index: 0, root, ..Default::default() };
        MemStore { snaps: RwLock::new(vec![Arc::new(zero), Arc::new(s)]) }
    }
}

impl Default for MemStore {
    fn default() -> Self {
        Self::new()
    }
}

impl Store for MemStore {
    fn last(&self) -> u64 {
        self.snaps.read().unwrap().len() as u64 - 1
    }
    fn now(&self) -> Arc<Snapshot> {
        self.snaps.read().unwrap().last().unwrap().clone()
    }
    fn at(&self, index: u64) -> Option<Arc<Snapshot>> {
        self.snaps.read().unwrap().get(index as usize).cloned()
    }
    fn commit(&self, e: Entry) -> Result<u64, StoreError> {
        let mut snaps = self.snaps.write().unwrap();
        let want = snaps.len() as u64;
        if e.index != want {
            return Err(StoreError::WrongIndex { want, got: e.index });
        }
        let next = snaps.last().unwrap().apply(&e)?;
        snaps.push(Arc::new(next));
        Ok(want)
    }
}
