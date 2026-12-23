//! The store in memory, on the `Store` trait, with the applier's verdicts of PLAN.md.
//!
//! Every revision of every object and every version of every reference is kept with the
//! index range it holds for, so a reader at any applied index sees the store as it was. The
//! applier checks a proposal whole before it writes anything: a request seen before, a stale
//! base, then each row operation in order (`FailedPrev`, `FailedIdentity`, `FailedName`), then
//! the references, then `FailedHeld`. A failed entry is recorded and takes an index; an entry
//! that does not fit the format (a revision that does not follow) halts the store, and every
//! call after it answers `Stopped`.
//!
//! It is the reference the core is built against, and what `ngd --store memory` runs on. It
//! keeps everything; nothing is written to disk.
#![forbid(unsafe_code)]

use ng_model::{
    Body, Budget, Change, Changes, Committed, EntryRow, FieldId, Gen, Hash, Id, Index, Obligation, Op, Page, Paged, Point, Proposal, RefRow,
    RequestRow, Row, State, Verdict,
};
use ng_storeapi::{ReadError, Reader, Store, StoreError};
use sha2::{Digest, Sha256};
use std::collections::{BTreeMap, BTreeSet, HashMap};
use std::sync::{Arc, RwLock, RwLockReadGuard, RwLockWriteGuard};
use std::time::{Instant, SystemTime, UNIX_EPOCH};

/// While a version is current, its end is this.
const OPEN: u64 = u64::MAX;
/// A page with no limit given holds this many items.
const PAGE: usize = 1000;

#[derive(Clone)]
struct Version {
    row: Row,
    from: u64,
    to: u64,
}

#[derive(Clone)]
struct RefVersion {
    row: RefRow,
    until: u64,
}

/// What an insert resolved: the references that waited for its object's name, written after the
/// entry `after` and up to `idx`.
#[derive(Clone)]
struct Resolved {
    after: u64,
    idx: u64,
    target: Id,
}

/// A name in a tenant and kind.
type Name = (Id, Id, String);

#[derive(Default)]
struct Inner {
    halted: Option<String>,
    applied: u64,
    change: u64,
    time: i64,
    running: i64,
    cluster_version: u32,
    objects: HashMap<Id, Vec<Version>>,
    by_name: HashMap<(Id, Id, String), Vec<Id>>,
    by_kind: HashMap<(Id, Id), BTreeSet<Id>>,
    by_target: HashMap<Id, BTreeSet<Id>>,
    refs: Vec<RefVersion>,
    refs_from: HashMap<Id, Vec<usize>>,
    refs_to: HashMap<Id, Vec<usize>>,
    refs_named: HashMap<Name, Vec<usize>>,
    /// By name, in order, and the name each object resolved, if it did.
    resolved: HashMap<Name, Vec<Resolved>>,
    resolved_name: HashMap<Id, Name>,
    requests: HashMap<(Id, Id), RequestRow>,
    entries: Vec<EntryRow>,
    /// The read point after each index; `points[0]` is the empty store.
    points: Vec<Point>,
    changes: Vec<Change>,
}

/// The store in memory. Cheap to clone: clones share one store.
#[derive(Clone)]
pub struct MemStore {
    inner: Arc<RwLock<Inner>>,
    start: Instant,
}

impl Default for MemStore {
    fn default() -> Self {
        Self::new()
    }
}

impl MemStore {
    pub fn new() -> MemStore {
        let inner = Inner { points: vec![Point { generation: Gen(1), index: Index(0), change: Index(0), time: 0, running: 0, cluster_version: 0 }], ..Inner::default() };
        MemStore { inner: Arc::new(RwLock::new(inner)), start: Instant::now() }
    }

    fn write(&self) -> RwLockWriteGuard<'_, Inner> {
        self.inner.write().unwrap_or_else(std::sync::PoisonError::into_inner)
    }

    fn times(&self, st: &Inner) -> (i64, i64) {
        let wall = SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_millis() as i64).unwrap_or(0);
        let mono = i64::try_from(self.start.elapsed().as_millis()).unwrap_or(i64::MAX);
        (wall.max(st.time), mono.max(st.running))
    }

    fn commit_now(&self, p: Proposal) -> Result<Committed, StoreError> {
        let mut st = self.write();
        if st.halted.is_some() {
            return Err(StoreError::Stopped);
        }
        let index = st.applied + 1;
        let (time, running) = self.times(&st);
        let verdict = match st.verdict(&p) {
            Ok(v) => v,
            Err(why) => {
                st.halted = Some(format!("entry {index}: {why}"));
                return Err(StoreError::Stopped);
            }
        };
        let mut reply = None;
        match verdict {
            Verdict::Applied => st.apply(&p, index),
            Verdict::Replayed => {
                reply = p.request.as_ref().and_then(|r| st.requests.get(&(r.actor, r.id))).map(|r| r.reply.clone());
            }
            Verdict::FailedStale
            | Verdict::FailedRequest
            | Verdict::FailedPrev
            | Verdict::FailedIdentity
            | Verdict::FailedName
            | Verdict::FailedHeld => {}
        }
        let bytes = size(&p);
        let moves = match &p.body {
            Body::Bootstrap { cluster_version } => Some(*cluster_version),
            Body::Finalize { to, .. } => Some(*to),
            Body::Changeset { .. } | Body::Decision { .. } => None,
        };
        let request = p.request.as_ref().map(|r| r.id);
        st.entries.push(EntryRow { index: Index(index), time, running, tenant: p.tenant, actor: p.actor, request, body: p.body, verdict, bytes });
        st.applied = index;
        if verdict == Verdict::Applied {
            st.change = index;
            st.cluster_version = moves.unwrap_or(st.cluster_version);
        }
        st.time = time;
        st.running = running;
        let point = Point { generation: Gen(1), index: Index(index), change: Index(st.change), time, running, cluster_version: st.cluster_version };
        st.points.push(point);
        Ok(Committed { index: Index(index), time, running, verdict, reply })
    }

    fn reader_at(&self, at: u64) -> Result<MemReader, StoreError> {
        let st = self.inner.read().unwrap_or_else(std::sync::PoisonError::into_inner);
        if st.halted.is_some() {
            return Err(StoreError::Stopped);
        }
        if at > st.applied {
            return Err(StoreError::NotYet);
        }
        let point = Point { cluster_version: st.cluster_version, ..st.points[at as usize].clone() };
        Ok(MemReader { inner: self.inner.clone(), at, point })
    }

    /// Why the store halted, if it did.
    pub fn halted(&self) -> Option<String> {
        self.inner.read().unwrap_or_else(std::sync::PoisonError::into_inner).halted.clone()
    }
}

/// An entry's size in bytes, roughly: the encoded values and names it carries.
fn size(p: &Proposal) -> u32 {
    let mut n = 64usize;
    for r in &p.rows {
        n += 96 + r.name.len();
        n += r.set.values().chain(r.old.values()).map(|v| v.0.len() + 4).sum::<usize>();
    }
    for s in &p.refs {
        n += 24 + s.refs.iter().map(|r| 48 + r.name.len()).sum::<usize>();
    }
    n += p.request.as_ref().map_or(0, |r| 64 + r.reply.len());
    u32::try_from(n).unwrap_or(u32::MAX)
}

/// What the applier's check pass knows of one object as the entry would leave it.
#[derive(Clone)]
struct Seen {
    state: State,
    rev: u64,
    tenant: Id,
    kind: Id,
    name: String,
}

impl Inner {
    fn current(&self, id: Id) -> Option<&Version> {
        self.objects.get(&id).and_then(|v| v.last()).filter(|v| v.to == OPEN)
    }

    fn live_name(&self, tenant: Id, kind: Id, name: &str) -> Option<Id> {
        let ids = self.by_name.get(&(tenant, kind, name.to_owned()))?;
        ids.iter().copied().find(|id| self.current(*id).is_some_and(|v| v.row.state == State::Live))
    }

    /// The verdict of a proposal, or why it does not fit the format.
    fn verdict(&self, p: &Proposal) -> Result<Verdict, String> {
        if let Some(r) = &p.request
            && let Some(row) = self.requests.get(&(r.actor, r.id))
        {
            return Ok(if row.content == r.content { Verdict::Replayed } else { Verdict::FailedRequest });
        }
        if let Some(b) = p.base
            && b.0 != self.change
        {
            return Ok(Verdict::FailedStale);
        }
        // A finalize goes up, from the version the store is at.
        if let Body::Finalize { from, to } = &p.body
            && (*from != self.cluster_version || to <= from)
        {
            return Ok(Verdict::FailedStale);
        }
        let mut seen: HashMap<Id, Seen> = HashMap::new();
        let mut names: HashMap<(Id, Id, String), Option<Id>> = HashMap::new();
        let mut tombstoned: BTreeSet<Id> = BTreeSet::new();
        for op in &p.rows {
            let cur = seen.get(&op.id).cloned().or_else(|| {
                self.current(op.id).map(|v| Seen {
                    state: v.row.state,
                    rev: v.row.rev,
                    tenant: v.row.tenant,
                    kind: v.row.kind,
                    name: v.row.name.clone(),
                })
            });
            let key = (op.tenant, op.kind, op.name.clone());
            match op.op {
                Op::Insert => {
                    if cur.is_some() || self.objects.contains_key(&op.id) {
                        return Ok(Verdict::FailedIdentity);
                    }
                    if op.rev != 1 || op.prev != 0 {
                        return Err(format!("insert of {:?} at revision {} after {}", op.id, op.rev, op.prev));
                    }
                    let taken = match names.get(&key) {
                        Some(holder) => holder.is_some(),
                        None => self.live_name(op.tenant, op.kind, &op.name).is_some(),
                    };
                    if taken {
                        return Ok(Verdict::FailedName);
                    }
                    names.insert(key, Some(op.id));
                    seen.insert(op.id, Seen { state: State::Live, rev: 1, tenant: op.tenant, kind: op.kind, name: op.name.clone() });
                }
                Op::Update | Op::Retire | Op::Tombstone => {
                    let Some(c) = cur else { return Ok(Verdict::FailedPrev) };
                    if c.state == State::Retired || c.rev != op.prev {
                        return Ok(Verdict::FailedPrev);
                    }
                    if op.rev != op.prev + 1 {
                        return Err(format!("{:?} at revision {} after {}", op.id, op.rev, op.prev));
                    }
                    if c.tenant != op.tenant || c.kind != op.kind || c.name != op.name {
                        return Err(format!("{:?} changes its tenant, kind or name", op.id));
                    }
                    let state = match op.op {
                        Op::Update => c.state,
                        Op::Retire => State::Retiring,
                        Op::Tombstone | Op::Insert => State::Retired,
                    };
                    if state != State::Live && c.state == State::Live {
                        names.insert(key, None);
                    }
                    if op.op == Op::Tombstone {
                        tombstoned.insert(op.id);
                    }
                    seen.insert(op.id, Seen { state, rev: op.rev, ..c });
                }
            }
        }
        let exists = |id: Id| seen.contains_key(&id) || self.current(id).is_some();
        let mut replaced: BTreeSet<(Id, FieldId)> = BTreeSet::new();
        for s in &p.refs {
            if !exists(s.from) {
                return Err(format!("references from {:?}, which does not exist", s.from));
            }
            replaced.insert((s.from, s.field));
        }
        // A tombstone of an object still the target of a dependency, as the entry leaves it.
        for t in &tombstoned {
            let kept = self.referrers(*t).any(|v| {
                v.until == OPEN
                    && self.as_of(&v.row, OPEN).r.target == Some(*t)
                    && v.row.r.obligation == Obligation::Dependency
                    && !tombstoned.contains(&v.row.from)
                    && !replaced.contains(&(v.row.from, v.row.field))
            });
            let added = p.refs.iter().filter(|s| !tombstoned.contains(&s.from)).any(|s| {
                s.refs.iter().any(|r| r.target == Some(*t) && r.obligation == Obligation::Dependency)
            });
            if kept || added {
                return Ok(Verdict::FailedHeld);
            }
        }
        Ok(Verdict::Applied)
    }

    /// A reference as of an index: one written waiting has the first object that took its name
    /// since.
    fn as_of(&self, row: &RefRow, at: u64) -> RefRow {
        let mut row = row.clone();
        if row.r.target.is_none()
            && let Some(by) = self.resolved.get(&(row.r.tenant, row.r.kind, row.r.name.clone()))
            && let Some(r) = by.iter().find(|r| r.after < row.since.0 && row.since.0 <= r.idx && r.idx <= at)
        {
            (row.r.target, row.since) = (Some(r.target), Index(r.idx));
        }
        row
    }

    /// The references that may have an object as their target: those written with it, and those
    /// that wait or waited for its name.
    fn referrers(&self, target: Id) -> impl Iterator<Item = &RefVersion> {
        let named = self.resolved_name.get(&target).and_then(|n| self.refs_named.get(n));
        let direct = self.refs_to.get(&target);
        let waited = named.into_iter().flatten().filter(|i| self.refs[**i].row.r.target.is_none());
        direct.into_iter().flatten().chain(waited).map(|i| &self.refs[*i])
    }

    /// The references that wait for the name an insert took are now its object's. They stay as
    /// they were written.
    fn resolve(&mut self, op: &ng_model::RowOp, index: u64) {
        let name = (op.tenant, op.kind, op.name.clone());
        let live = self.current(op.id).is_some_and(|v| v.row.state == State::Live);
        let waits = self.refs_named.get(&name).is_some_and(|ix| ix.iter().map(|i| &self.refs[*i]).any(|v| v.until == OPEN && v.row.r.target.is_none()));
        if live && waits {
            let by = self.resolved.entry(name.clone()).or_default();
            by.push(Resolved { after: by.last().map_or(0, |r| r.idx), idx: index, target: op.id });
            self.resolved_name.insert(op.id, name);
        }
    }

    fn push_ref(&mut self, row: RefRow) {
        let i = self.refs.len();
        self.refs_from.entry(row.from).or_default().push(i);
        if let Some(t) = row.r.target {
            self.refs_to.entry(t).or_default().push(i);
        }
        self.refs_named.entry((row.r.tenant, row.r.kind, row.r.name.clone())).or_default().push(i);
        self.refs.push(RefVersion { row, until: OPEN });
    }

    fn end_refs(&mut self, from: Id, field: Option<FieldId>, index: u64) {
        let ix = self.refs_from.get(&from).cloned().unwrap_or_default();
        for i in ix {
            let v = &mut self.refs[i];
            if v.until == OPEN && field.is_none_or(|f| v.row.field == f) {
                v.until = index;
            }
        }
    }

    /// Writes an entry the check pass found Applied.
    fn apply(&mut self, p: &Proposal, index: u64) {
        for op in &p.rows {
            let prev = self.current(op.id).map(|v| v.row.clone());
            let row = match (op.op, prev) {
                (Op::Insert, _) | (Op::Update | Op::Retire | Op::Tombstone, None) => {
                    self.by_name.entry((op.tenant, op.kind, op.name.clone())).or_default().push(op.id);
                    self.by_kind.entry((op.tenant, op.kind)).or_default().insert(op.id);
                    if let Some(t) = op.target {
                        self.by_target.entry(t).or_default().insert(op.id);
                    }
                    Row {
                        id: op.id,
                        tenant: op.tenant,
                        kind: op.kind,
                        kind_rev: op.kind_rev,
                        class: op.class,
                        state: State::Live,
                        name: op.name.clone(),
                        rev: op.rev,
                        index: Index(index),
                        writer: op.writer,
                        target: op.target,
                        fields: op.set.clone(),
                    }
                }
                (Op::Update | Op::Retire | Op::Tombstone, Some(mut r)) => {
                    for (k, v) in &op.set {
                        r.fields.insert(*k, v.clone());
                    }
                    r.state = match op.op {
                        Op::Update => r.state,
                        Op::Retire => State::Retiring,
                        Op::Tombstone | Op::Insert => State::Retired,
                    };
                    r.kind_rev = op.kind_rev;
                    r.class = op.class;
                    r.rev = op.rev;
                    r.index = Index(index);
                    r.writer = op.writer;
                    r.target = op.target;
                    if let Some(v) = self.objects.get_mut(&op.id).and_then(|v| v.last_mut()) {
                        v.to = index;
                    }
                    r
                }
            };
            self.objects.entry(op.id).or_default().push(Version { row, from: index, to: OPEN });
            if op.op == Op::Tombstone {
                self.end_refs(op.id, None, index);
            }
            self.changes.push(Change {
                index: Index(index),
                op: op.op,
                id: op.id,
                tenant: op.tenant,
                kind: op.kind,
                fields: op.set.keys().copied().collect(),
            });
        }
        for s in &p.refs {
            self.end_refs(s.from, Some(s.field), index);
            for r in &s.refs {
                self.push_ref(RefRow { from: s.from, field: s.field, r: r.clone(), since: Index(index) });
            }
        }
        for op in p.rows.iter().filter(|op| op.op == Op::Insert) {
            self.resolve(op, index);
        }
        if let Some(r) = &p.request {
            self.requests.insert((r.actor, r.id), RequestRow { content: r.content, index: Index(index), reply: r.reply.clone() });
        }
    }
}

impl Store for MemStore {
    type Reader = MemReader;

    async fn commit(&self, p: Proposal) -> Result<Committed, StoreError> {
        self.commit_now(p)
    }

    async fn read_latest(&self, _b: Budget) -> Result<MemReader, StoreError> {
        let at = self.inner.read().unwrap_or_else(std::sync::PoisonError::into_inner).applied;
        self.reader_at(at)
    }

    async fn read_at(&self, at: Index, _b: Budget) -> Result<MemReader, StoreError> {
        self.reader_at(at.0)
    }

    fn now(&self) -> (i64, i64) {
        let st = self.inner.read().unwrap_or_else(std::sync::PoisonError::into_inner);
        self.times(&st)
    }

    fn term(&self) -> Result<u64, StoreError> {
        Ok(1)
    }
}

/// The store at one read point.
pub struct MemReader {
    inner: Arc<RwLock<Inner>>,
    at: u64,
    point: Point,
}

fn paged<T, K: Ord + Clone>(mut items: Vec<(K, T)>, page: &Page, key: impl Fn(&K) -> Vec<u8>) -> Paged<T> {
    items.sort_by(|a, b| a.0.cmp(&b.0));
    let start = match &page.after {
        Some(after) => items.iter().position(|(k, _)| key(k).as_slice() > after.as_slice()).unwrap_or(items.len()),
        None => 0,
    };
    let limit = if page.limit == 0 { PAGE } else { page.limit as usize };
    let rest: Vec<(K, T)> = items.into_iter().skip(start).collect();
    let more = rest.len() > limit;
    let mut out = Vec::new();
    let mut last = None;
    for (k, t) in rest.into_iter().take(limit) {
        last = Some(key(&k));
        out.push(t);
    }
    Paged { items: out, next: if more { last } else { None } }
}

fn refs_page(rows: impl Iterator<Item = RefRow>, page: &Page) -> Paged<RefRow> {
    let items: Vec<((u8, Id, u32, u32), RefRow)> = rows.map(|r| ((obligation_byte(r.r.obligation), r.from, r.field.0, r.r.pos), r)).collect();
    paged(items, page, |k| {
        let mut v = vec![k.0];
        v.extend_from_slice(&k.1.0);
        v.extend_from_slice(&k.2.to_be_bytes());
        v.extend_from_slice(&k.3.to_be_bytes());
        v
    })
}

fn name_key(k: &(String, Id)) -> Vec<u8> {
    let mut v = k.0.as_bytes().to_vec();
    v.push(0);
    v.extend_from_slice(&k.1.0);
    v
}

impl MemReader {
    fn st(&self) -> RwLockReadGuard<'_, Inner> {
        self.inner.read().unwrap_or_else(std::sync::PoisonError::into_inner)
    }

    fn version<'a>(&self, st: &'a Inner, id: Id) -> Option<&'a Version> {
        st.objects.get(&id)?.iter().find(|v| v.from <= self.at && self.at < v.to)
    }

    fn held<'a>(&self, st: &'a Inner, refs: impl Iterator<Item = &'a RefVersion>) -> impl Iterator<Item = RefRow> {
        refs.filter(|v| v.row.since.0 <= self.at && self.at < v.until).map(|v| st.as_of(&v.row, self.at))
    }
}

impl Reader for MemReader {
    fn point(&self) -> Point {
        self.point.clone()
    }

    fn get(&self, id: Id) -> Result<Option<Row>, ReadError> {
        let st = self.st();
        Ok(self.version(&st, id).map(|v| v.row.clone()))
    }

    fn find(&self, tenant: Id, kind: Id, name: &str) -> Result<Option<Row>, ReadError> {
        let st = self.st();
        let Some(ids) = st.by_name.get(&(tenant, kind, name.to_owned())) else { return Ok(None) };
        Ok(ids.iter().filter_map(|id| self.version(&st, *id)).find(|v| v.row.state == State::Live).map(|v| v.row.clone()))
    }

    fn list(&self, tenant: Id, kind: Id, page: Page) -> Result<Paged<Row>, ReadError> {
        let st = self.st();
        let items: Vec<((String, Id), Row)> = st
            .by_kind
            .get(&(tenant, kind))
            .map(|ids| {
                ids.iter()
                    .filter_map(|id| self.version(&st, *id))
                    .filter(|v| v.row.state != State::Retired)
                    .map(|v| ((v.row.name.clone(), v.row.id), v.row.clone()))
                    .collect()
            })
            .unwrap_or_default();
        Ok(paged(items, &page, name_key))
    }

    fn history(&self, id: Id, page: Page) -> Result<Paged<Row>, ReadError> {
        let st = self.st();
        let items: Vec<(std::cmp::Reverse<u64>, Row)> = st
            .objects
            .get(&id)
            .map(|vs| vs.iter().filter(|v| v.from <= self.at).map(|v| (std::cmp::Reverse(v.row.rev), v.row.clone())).collect())
            .unwrap_or_default();
        Ok(paged(items, &page, |k| (u64::MAX - k.0).to_be_bytes().to_vec()))
    }

    fn about(&self, target: Id, page: Page) -> Result<Paged<Row>, ReadError> {
        let st = self.st();
        let items: Vec<((String, Id), Row)> = st
            .by_target
            .get(&target)
            .map(|ids| {
                ids.iter()
                    .filter_map(|id| self.version(&st, *id))
                    .filter(|v| v.row.state != State::Retired && v.row.target == Some(target))
                    .map(|v| ((v.row.name.clone(), v.row.id), v.row.clone()))
                    .collect()
            })
            .unwrap_or_default();
        Ok(paged(items, &page, name_key))
    }

    fn refs_from(&self, from: Id) -> Result<Vec<RefRow>, ReadError> {
        let st = self.st();
        let ix = st.refs_from.get(&from).into_iter().flatten();
        let mut out: Vec<RefRow> = self.held(&st, ix.map(|i| &st.refs[*i])).collect();
        out.sort_by_key(|a| (a.field, a.r.pos));
        Ok(out)
    }

    fn refs_to(&self, target: Id, page: Page) -> Result<Paged<RefRow>, ReadError> {
        let st = self.st();
        Ok(refs_page(self.held(&st, st.referrers(target)).filter(|r| r.r.target == Some(target)), &page))
    }

    fn waiting(&self, tenant: Id, kind: Id, name: &str, page: Page) -> Result<Paged<RefRow>, ReadError> {
        let st = self.st();
        let named = st.refs_named.get(&(tenant, kind, name.to_owned())).into_iter().flatten();
        Ok(refs_page(self.held(&st, named.map(|i| &st.refs[*i])).filter(|r| r.r.target.is_none()), &page))
    }

    fn request(&self, actor: Id, id: Id) -> Result<Option<RequestRow>, ReadError> {
        let st = self.st();
        Ok(st.requests.get(&(actor, id)).filter(|r| r.index.0 <= self.at).cloned())
    }

    fn entry(&self, at: Index) -> Result<Option<EntryRow>, ReadError> {
        if at.0 == 0 || at.0 > self.at {
            return Ok(None);
        }
        let st = self.st();
        Ok(st.entries.get((at.0 - 1) as usize).cloned())
    }

    fn count(&self, tenant: Id, changesets_only: bool) -> Result<u64, ReadError> {
        let st = self.st();
        let n = st
            .entries
            .iter()
            .take(self.at as usize)
            .filter(|e| e.tenant == tenant && e.verdict == Verdict::Applied)
            .filter(|e| !changesets_only || is_changeset(&e.body))
            .count();
        Ok(n as u64)
    }

    fn index_at(&self, time: i64) -> Result<Option<Index>, ReadError> {
        let st = self.st();
        Ok(st.entries.iter().take(self.at as usize).rfind(|e| e.time <= time).map(|e| e.index))
    }

    fn changed(&self, after: Index, limit: u32) -> Result<Changes, ReadError> {
        let st = self.st();
        let up_to = |at: u64| st.changes.partition_point(|c| c.index.0 <= at);
        let found = &st.changes[up_to(after.0)..up_to(self.at)];
        // The disk store's limit, so that what is wrong with a part is wrong here too.
        let most = if limit == 0 { PAGE } else { PAGE.min(limit as usize) };
        let Some(next) = found.get(most).map(|c| c.index.0) else { return Ok(Changes::All(found.to_vec())) };
        let whole = match found.partition_point(|c| c.index.0 < next) {
            0 => found.partition_point(|c| c.index.0 <= next),
            n => n,
        };
        Ok(Changes::Part(found[..whole].to_vec()))
    }

    fn digest(&self) -> Result<Hash, ReadError> {
        let st = self.st();
        let mut h = Sha256::new();
        let objects: BTreeMap<Id, &Row> = st.objects.keys().filter_map(|id| self.version(&st, *id).map(|v| (*id, &v.row))).collect();
        for row in objects.values() {
            h.update(b"o");
            h.update(row.id.0);
            h.update(row.tenant.0);
            h.update(row.kind.0);
            h.update(row.kind_rev.to_be_bytes());
            h.update([class_byte(row.class), state_byte(row.state)]);
            h.update((row.name.len() as u64).to_be_bytes());
            h.update(row.name.as_bytes());
            h.update(row.rev.to_be_bytes());
            h.update(row.index.0.to_be_bytes());
            h.update(row.writer.0);
            h.update(row.target.map_or([0u8; 16], |t| t.0));
            for (k, v) in &row.fields {
                h.update(k.0.to_be_bytes());
                h.update((v.0.len() as u64).to_be_bytes());
                h.update(&v.0);
            }
        }
        let mut refs: Vec<&RefRow> = st.refs.iter().filter(|v| v.row.since.0 <= self.at && self.at < v.until).map(|v| &v.row).collect();
        refs.sort_by_key(|a| (a.from, a.field, a.r.pos));
        for r in refs {
            h.update(b"r");
            h.update(r.from.0);
            h.update(r.field.0.to_be_bytes());
            h.update(r.r.pos.to_be_bytes());
            h.update(r.r.kind.0);
            h.update(r.r.tenant.0);
            h.update((r.r.name.len() as u64).to_be_bytes());
            h.update(r.r.name.as_bytes());
            h.update(r.r.target.map_or([0u8; 16], |t| t.0));
            h.update([obligation_byte(r.r.obligation)]);
            h.update(r.since.0.to_be_bytes());
        }
        let names: BTreeMap<&Name, &Vec<Resolved>> = st.resolved.iter().collect();
        for ((tenant, kind, name), by) in names {
            for r in by.iter().filter(|r| r.idx <= self.at) {
                h.update(b"n");
                h.update(tenant.0);
                h.update(kind.0);
                h.update((name.len() as u64).to_be_bytes());
                h.update(name.as_bytes());
                h.update(r.after.to_be_bytes());
                h.update(r.idx.to_be_bytes());
                h.update(r.target.0);
            }
        }
        let requests: BTreeMap<(Id, Id), &RequestRow> =
            st.requests.iter().filter(|(_, r)| r.index.0 <= self.at).map(|(k, r)| (*k, r)).collect();
        for ((actor, id), r) in requests {
            h.update(b"q");
            h.update(actor.0);
            h.update(id.0);
            h.update(r.content.0);
            h.update(r.index.0.to_be_bytes());
            h.update((r.reply.len() as u64).to_be_bytes());
            h.update(&r.reply);
        }
        Ok(Hash(h.finalize().into()))
    }
}

fn is_changeset(b: &Body) -> bool {
    match b {
        Body::Changeset { .. } => true,
        Body::Bootstrap { .. } | Body::Decision { .. } | Body::Finalize { .. } => false,
    }
}

fn class_byte(c: ng_model::Class) -> u8 {
    match c {
        ng_model::Class::Declared => 0,
        ng_model::Class::Decision => 1,
    }
}

fn state_byte(s: State) -> u8 {
    match s {
        State::Live => 0,
        State::Retiring => 1,
        State::Retired => 2,
    }
}

fn obligation_byte(o: Obligation) -> u8 {
    match o {
        Obligation::Dependency => 0,
        Obligation::BelongsTo => 1,
        Obligation::Evidence => 2,
    }
}

#[cfg(test)]
mod tests {
    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn storecheck_passes() {
        let s = super::MemStore::new();
        let results = ng_storecheck::run_all(&s).await;
        let mut failed = Vec::new();
        for (name, r) in &results {
            if let Err(e) = r {
                failed.push(format!("{name}: {e}"));
            }
        }
        assert!(failed.is_empty(), "{failed:?}");
        assert_eq!(results.len(), ng_storecheck::CHECKS.len());
    }
}
