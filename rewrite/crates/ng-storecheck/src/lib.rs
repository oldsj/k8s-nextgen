//! The store's invariants as checks generic over `Store`, run against `ng-memstore` here and
//! against the real store by track S.
//!
//! Each check assumes nothing about the store but the trait: it makes its own identities
//! (tenant, kind, actor and objects), reads every figure relative to the point it starts at,
//! and so runs against a store that holds other data, in any order, and twice. Field values
//! are opaque bytes: the store never decodes one. Reader calls block, so run the checks on a
//! runtime that allows it (a test's multi-thread runtime).
#![forbid(unsafe_code)]

use ng_model::{
    Body, Budget, Caller, Change, Changes, Class, Committed, FieldId, Fields, Gen, Hash, Id, Index, Obligation, Op, Page, Proposal, Raw, Ref, RefSet,
    Request, RowOp, State, Verdict,
};
use ng_storeapi::{Reader, Store, StoreError};
use std::collections::hash_map::RandomState;
use std::hash::{BuildHasher, Hasher};
use std::sync::atomic::{AtomicU64, Ordering};

/// The checks, by name, in the order `run_all` runs them.
pub const CHECKS: &[&str] = &[
    "insert-then-read",
    "update-needs-prev",
    "identity-never-reused",
    "name-taken-then-freed",
    "stale-base-refused",
    "request-replayed-or-refused",
    "entry-whole-or-nothing",
    "read-at-earlier-index",
    "reference-waits-then-resolves",
    "a-name-resolves-for-each-object",
    "tombstone-of-depended-held",
    "entries-counts-and-changes",
    "digest-and-times",
    "finalize-moves-up-once",
    "changes-in-parts",
    "one-name-ends-and-begins-in-one-entry",
];

/// Runs every check against the store and returns each one's result, in `CHECKS` order.
pub async fn run_all<S: Store>(s: &S) -> Vec<(&'static str, Result<(), String>)> {
    vec![
        (CHECKS[0], insert_then_read(s).await),
        (CHECKS[1], update_needs_prev(s).await),
        (CHECKS[2], identity_never_reused(s).await),
        (CHECKS[3], name_taken_then_freed(s).await),
        (CHECKS[4], stale_base_refused(s).await),
        (CHECKS[5], request_replayed_or_refused(s).await),
        (CHECKS[6], entry_whole_or_nothing(s).await),
        (CHECKS[7], read_at_earlier_index(s).await),
        (CHECKS[8], reference_waits_then_resolves(s).await),
        (CHECKS[9], a_name_resolves_for_each_object(s).await),
        (CHECKS[10], tombstone_of_depended_held(s).await),
        (CHECKS[11], entries_counts_and_changes(s).await),
        (CHECKS[12], digest_and_times(s).await),
        (CHECKS[13], finalize_moves_up_once(s).await),
        (CHECKS[14], changes_in_parts(s).await),
        (CHECKS[15], one_name_ends_and_begins(s).await),
    ]
}

static COUNTER: AtomicU64 = AtomicU64::new(0);

/// A fresh identity: random bits from the standard library's seeded hasher and a counter.
fn fresh() -> Id {
    let n = COUNTER.fetch_add(1, Ordering::Relaxed);
    let mut b = [0u8; 16];
    for (i, half) in b.chunks_mut(8).enumerate() {
        let mut h = RandomState::new().build_hasher();
        h.write_u64(n);
        h.write_usize(i);
        half.copy_from_slice(&h.finish().to_le_bytes());
    }
    Id(b)
}

fn ensure(ok: bool, what: impl FnOnce() -> String) -> Result<(), String> {
    if ok { Ok(()) } else { Err(what()) }
}

const BUDGET: Budget = Budget { caller: Caller::System, millis: 5000 };
const F1: FieldId = FieldId(1);

/// One check's own tenant, kind and actor.
struct Ctx {
    tenant: Id,
    kind: Id,
    actor: Id,
}

impl Ctx {
    fn new() -> Ctx {
        Ctx { tenant: fresh(), kind: fresh(), actor: fresh() }
    }

    fn op(&self, op: Op, id: Id, name: &str, rev: u64, set: &[(u32, u8)]) -> RowOp {
        let set: Fields = set.iter().map(|(f, v)| (FieldId(*f), Raw(vec![*v]))).collect();
        RowOp {
            op,
            id,
            tenant: self.tenant,
            kind: self.kind,
            kind_rev: 1,
            class: Class::Declared,
            name: name.to_owned(),
            rev,
            prev: rev.saturating_sub(1),
            writer: self.actor,
            target: None,
            set,
            old: Fields::new(),
        }
    }

    fn insert(&self, id: Id, name: &str) -> RowOp {
        self.op(Op::Insert, id, name, 1, &[(1, 1)])
    }

    fn proposal(&self, base: Index, rows: Vec<RowOp>) -> Proposal {
        Proposal {
            base: Some(base),
            generation: Gen(1),
            tenant: self.tenant,
            actor: self.actor,
            body: Body::Changeset { id: fresh(), agent: None, diff: Hash([0; 32]), changes: u32::try_from(rows.len()).unwrap_or(0) },
            request: None,
            rows,
            refs: Vec::new(),
        }
    }

    fn dependency(&self, name: &str, target: Option<Id>) -> Ref {
        Ref { pos: 0, kind: self.kind, tenant: self.tenant, name: name.to_owned(), target, obligation: Obligation::Dependency }
    }
}

fn store_err(e: StoreError) -> String {
    format!("store error {e:?}")
}

async fn latest<S: Store>(s: &S) -> Result<S::Reader, String> {
    s.read_latest(BUDGET).await.map_err(store_err)
}

async fn base<S: Store>(s: &S) -> Result<Index, String> {
    Ok(latest(s).await?.point().change)
}

async fn commit<S: Store>(s: &S, p: Proposal) -> Result<Committed, String> {
    s.commit(p).await.map_err(store_err)
}

/// Commits rows at the current base and wants the verdict given.
async fn commit_rows<S: Store>(s: &S, c: &Ctx, rows: Vec<RowOp>, want: Verdict) -> Result<Committed, String> {
    let b = base(s).await?;
    let got = commit(s, c.proposal(b, rows)).await?;
    ensure(got.verdict == want, || format!("verdict {:?} at index {}, want {want:?}", got.verdict, got.index.0))?;
    Ok(got)
}

fn rd<T>(r: Result<T, ng_storeapi::ReadError>) -> Result<T, String> {
    r.map_err(|e| format!("read error {e:?}"))
}

const ALL: Page = Page { after: None, limit: 0 };

async fn insert_then_read<S: Store>(s: &S) -> Result<(), String> {
    let c = Ctx::new();
    let x = fresh();
    let done = commit_rows(s, &c, vec![c.insert(x, "a")], Verdict::Applied).await?;
    let r = latest(s).await?;
    ensure(r.point().change == done.index, || "the point's change is not the entry applied".into())?;
    let row = rd(r.get(x))?.ok_or("get finds nothing")?;
    ensure(row.rev == 1 && row.state == State::Live && row.index == done.index, || format!("row {row:?}"))?;
    ensure(rd(r.find(c.tenant, c.kind, "a"))?.map(|r| r.id) == Some(x), || "find does not find it by name".into())?;
    ensure(rd(r.list(c.tenant, c.kind, ALL))?.items.iter().any(|r| r.id == x), || "list does not hold it".into())?;
    ensure(rd(r.history(x, ALL))?.items.len() == 1, || "history is not one revision".into())
}

async fn update_needs_prev<S: Store>(s: &S) -> Result<(), String> {
    let c = Ctx::new();
    let x = fresh();
    commit_rows(s, &c, vec![c.insert(x, "a")], Verdict::Applied).await?;
    let mut wrong = c.op(Op::Update, x, "a", 2, &[(1, 2)]);
    wrong.prev = 7;
    wrong.rev = 8;
    commit_rows(s, &c, vec![wrong], Verdict::FailedPrev).await?;
    ensure(rd(latest(s).await?.get(x))?.is_some_and(|r| r.rev == 1), || "a failed update changed the row".into())?;
    commit_rows(s, &c, vec![c.op(Op::Update, x, "a", 2, &[(1, 2)])], Verdict::Applied).await?;
    let r = latest(s).await?;
    let h = rd(r.history(x, ALL))?.items;
    ensure(h.iter().map(|r| r.rev).collect::<Vec<_>>() == vec![2, 1], || "history is not newest first".into())?;
    ensure(h[0].fields.get(&F1) == Some(&Raw(vec![2])), || "the update's value is not stored".into())
}

async fn identity_never_reused<S: Store>(s: &S) -> Result<(), String> {
    let c = Ctx::new();
    let x = fresh();
    commit_rows(s, &c, vec![c.insert(x, "a")], Verdict::Applied).await?;
    commit_rows(s, &c, vec![c.op(Op::Tombstone, x, "a", 2, &[])], Verdict::Applied).await?;
    ensure(rd(latest(s).await?.get(x))?.is_some_and(|r| r.state == State::Retired), || "a tombstone does not read retired".into())?;
    commit_rows(s, &c, vec![c.insert(x, "b")], Verdict::FailedIdentity).await?;
    Ok(())
}

async fn name_taken_then_freed<S: Store>(s: &S) -> Result<(), String> {
    let c = Ctx::new();
    let (x, y) = (fresh(), fresh());
    commit_rows(s, &c, vec![c.insert(x, "n")], Verdict::Applied).await?;
    commit_rows(s, &c, vec![c.insert(y, "n")], Verdict::FailedName).await?;
    commit_rows(s, &c, vec![c.op(Op::Retire, x, "n", 2, &[])], Verdict::Applied).await?;
    let r = latest(s).await?;
    ensure(rd(r.find(c.tenant, c.kind, "n"))?.is_none(), || "find still finds a retiring object".into())?;
    ensure(rd(r.list(c.tenant, c.kind, ALL))?.items.iter().any(|r| r.id == x), || "list lost a retiring object".into())?;
    drop(r);
    commit_rows(s, &c, vec![c.insert(y, "n")], Verdict::Applied).await?;
    Ok(())
}

async fn stale_base_refused<S: Store>(s: &S) -> Result<(), String> {
    let c = Ctx::new();
    let (x, y) = (fresh(), fresh());
    let old = base(s).await?;
    let first = commit(s, c.proposal(old, vec![c.insert(x, "a")])).await?;
    ensure(first.verdict == Verdict::Applied, || format!("first verdict {:?}", first.verdict))?;
    let stale = commit(s, c.proposal(old, vec![c.insert(y, "b")])).await?;
    ensure(stale.verdict == Verdict::FailedStale, || format!("a stale base gave {:?}", stale.verdict))?;
    ensure(stale.index > first.index, || "a failed entry took no index".into())?;
    let r = latest(s).await?;
    ensure(r.point().change == first.index, || "a failed entry moved the point's change".into())?;
    ensure(rd(r.get(y))?.is_none(), || "a stale entry wrote its row".into())?;
    let e = rd(r.entry(stale.index))?.ok_or("the failed entry is not recorded")?;
    ensure(e.verdict == Verdict::FailedStale, || format!("the entry is recorded {:?}", e.verdict))
}

async fn request_replayed_or_refused<S: Store>(s: &S) -> Result<(), String> {
    let c = Ctx::new();
    let (x, y, rid) = (fresh(), fresh(), fresh());
    let req = |content: u8| Request { actor: c.actor, id: rid, content: Hash([content; 32]), reply: b"first".to_vec() };
    let b = base(s).await?;
    let mut p = c.proposal(b, vec![c.insert(x, "a")]);
    p.request = Some(req(1));
    let first = commit(s, p).await?;
    ensure(first.verdict == Verdict::Applied, || format!("first verdict {:?}", first.verdict))?;
    let b = base(s).await?;
    let mut p = c.proposal(b, vec![c.insert(y, "b")]);
    p.request = Some(req(1));
    let again = commit(s, p).await?;
    ensure(again.verdict == Verdict::Replayed, || format!("the same request gave {:?}", again.verdict))?;
    ensure(again.reply.as_deref() == Some(b"first".as_slice()), || "a replay does not return the stored reply".into())?;
    let r = latest(s).await?;
    ensure(rd(r.get(y))?.is_none(), || "a replay wrote its rows".into())?;
    let stored = rd(r.request(c.actor, rid))?.ok_or("the request is not stored")?;
    ensure(stored.index == first.index, || "the request is stored at another index".into())?;
    let e = rd(r.entry(first.index))?.ok_or("the entry is not recorded")?;
    ensure(e.request == Some(rid), || "the entry does not name its request ID".into())?;
    drop(r);
    let b = base(s).await?;
    let mut p = c.proposal(b, vec![c.insert(y, "b")]);
    p.request = Some(req(2));
    let other = commit(s, p).await?;
    ensure(other.verdict == Verdict::FailedRequest, || format!("other content under the ID gave {:?}", other.verdict))
}

async fn entry_whole_or_nothing<S: Store>(s: &S) -> Result<(), String> {
    let c = Ctx::new();
    let (x, y) = (fresh(), fresh());
    commit_rows(s, &c, vec![c.insert(x, "a")], Verdict::Applied).await?;
    let before = rd(latest(s).await?.count(c.tenant, false))?;
    let mut bad = c.op(Op::Update, x, "a", 2, &[(1, 3)]);
    bad.prev = 9;
    bad.rev = 10;
    let failed = commit_rows(s, &c, vec![c.insert(y, "b"), bad], Verdict::FailedPrev).await?;
    let r = latest(s).await?;
    ensure(rd(r.get(y))?.is_none(), || "a failed entry wrote its first row".into())?;
    ensure(rd(r.find(c.tenant, c.kind, "b"))?.is_none(), || "a failed entry took a name".into())?;
    ensure(rd(r.count(c.tenant, false))? == before, || "a failed entry counts as applied".into())?;
    let e = rd(r.entry(failed.index))?.ok_or("the failed entry is not recorded")?;
    ensure(e.verdict == Verdict::FailedPrev, || format!("recorded {:?}", e.verdict))
}

async fn read_at_earlier_index<S: Store>(s: &S) -> Result<(), String> {
    let c = Ctx::new();
    let x = fresh();
    let one = commit_rows(s, &c, vec![c.insert(x, "a")], Verdict::Applied).await?;
    let two = commit_rows(s, &c, vec![c.op(Op::Update, x, "a", 2, &[(1, 2)])], Verdict::Applied).await?;
    let r1 = s.read_at(one.index, BUDGET).await.map_err(store_err)?;
    ensure(r1.point().index == one.index, || "read_at names another point".into())?;
    ensure(rd(r1.get(x))?.is_some_and(|r| r.rev == 1 && r.fields.get(&F1) == Some(&Raw(vec![1]))), || "as of then it is not revision 1".into())?;
    drop(r1);
    let r2 = s.read_at(two.index, BUDGET).await.map_err(store_err)?;
    ensure(rd(r2.get(x))?.is_some_and(|r| r.rev == 2), || "as of now it is not revision 2".into())?;
    drop(r2);
    let ahead = Index(two.index.0 + 1_000_000);
    match s.read_at(ahead, BUDGET).await {
        Err(StoreError::NotYet) => Ok(()),
        Ok(_) => Err("a read past the applied index opened".into()),
        Err(e) => Err(format!("a read past the applied index gave {e:?}, want NotYet")),
    }
}

async fn reference_waits_then_resolves<S: Store>(s: &S) -> Result<(), String> {
    let c = Ctx::new();
    let (x, y) = (fresh(), fresh());
    let b = base(s).await?;
    let mut p = c.proposal(b, vec![c.insert(x, "from")]);
    p.refs = vec![RefSet { from: x, field: F1, refs: vec![c.dependency("target", None)] }];
    let one = commit(s, p).await?;
    ensure(one.verdict == Verdict::Applied, || format!("verdict {:?}", one.verdict))?;
    let r = latest(s).await?;
    let waits = |refs: Vec<ng_model::RefRow>| refs.len() == 1 && refs[0].r.target.is_none();
    ensure(waits(rd(r.refs_from(x))?), || "the reference does not wait".into())?;
    let waiting = |r: &S::Reader| rd(r.waiting(c.tenant, c.kind, "target", ALL)).map(|p| p.items.iter().map(|t| t.from).collect::<Vec<_>>());
    ensure(waiting(&r)? == [x], || "waiting does not find it by the name".into())?;
    drop(r);
    // The insert alone resolves it: its entry says nothing of who waits.
    let two = commit(s, c.proposal(base(s).await?, vec![c.insert(y, "target")])).await?;
    ensure(two.verdict == Verdict::Applied, || format!("verdict {:?}", two.verdict))?;
    let r = latest(s).await?;
    ensure(rd(r.refs_to(y, ALL))?.items.iter().any(|t| t.from == x), || "refs_to does not find the referrer".into())?;
    let now = rd(r.refs_from(x))?;
    ensure(now.len() == 1 && now[0].r.target == Some(y) && now[0].since == two.index, || format!("the reference reads {now:?}"))?;
    ensure(waiting(&r)?.is_empty(), || "a reference that is resolved waits".into())?;
    ensure(rd(r.get(x))?.is_some_and(|r| r.rev == 1), || "a resolve made a revision of the referrer".into())?;
    drop(r);
    let then = s.read_at(one.index, BUDGET).await.map_err(store_err)?;
    ensure(waits(rd(then.refs_from(x))?) && waiting(&then)? == [x], || "as of before, the reference does not read waiting".into())?;
    ensure(rd(then.refs_to(y, ALL))?.items.is_empty(), || "as of before, the target has a referrer".into())
}

/// A name taken twice: what waited before the first object is that object's for good, and what
/// waited after its name was free again is the second's. Each object's referrers are paged whole
/// and once, those that waited and those written with it together, and all of them hold it.
async fn a_name_resolves_for_each_object<S: Store>(s: &S) -> Result<(), String> {
    let c = Ctx::new();
    let (one, two) = (fresh(), fresh());
    let mut referrers = Vec::new();
    for (target, turn) in [(one, "one"), (two, "two")] {
        let mut from = Vec::new();
        for n in 0..6 {
            // Three that wait, the object, then two written with it.
            let done = if n == 3 {
                commit(s, c.proposal(base(s).await?, vec![c.insert(target, "taken")])).await?
            } else {
                let id = fresh();
                let mut p = c.proposal(base(s).await?, vec![c.insert(id, &format!("{turn}-{n}"))]);
                p.refs = vec![RefSet { from: id, field: F1, refs: vec![c.dependency("taken", (n > 3).then_some(target))] }];
                from.push(id);
                commit(s, p).await?
            };
            ensure(done.verdict == Verdict::Applied, || format!("{turn}, write {n}: {:?}", done.verdict))?;
        }
        from.sort();
        referrers.push((target, from));
        if target == one {
            // Its referrers keep it; its name is free.
            commit_rows(s, &c, vec![c.op(Op::Retire, one, "taken", 2, &[])], Verdict::Applied).await?;
        }
    }
    let r = latest(s).await?;
    for (target, from) in &referrers {
        let (mut found, mut after) = (Vec::new(), None);
        loop {
            let p = rd(r.refs_to(*target, Page { after: after.take(), limit: 2 }))?;
            ensure(p.items.iter().all(|t| t.r.target == Some(*target)), || format!("{:?} names another object", p.items))?;
            found.extend(p.items.iter().map(|t| t.from));
            match p.next {
                Some(n) => after = Some(n),
                None => break,
            }
        }
        ensure(found == *from, || format!("the referrers of {target:?} are {found:?}, not {from:?}"))?;
    }
    drop(r);
    // The last to hold an object are those that waited for it.
    let mut waited = Vec::new();
    let mut with_it = Vec::new();
    for id in &referrers[0].1 {
        let row = rd(latest(s).await?.get(*id))?.ok_or("a referrer is gone")?;
        let end = c.op(Op::Tombstone, *id, &row.name, 2, &[]);
        if ["one-4", "one-5"].contains(&row.name.as_str()) { with_it.push(end) } else { waited.push(end) }
    }
    commit_rows(s, &c, with_it, Verdict::Applied).await?;
    let end = c.op(Op::Tombstone, one, "taken", 3, &[]);
    commit_rows(s, &c, vec![end.clone()], Verdict::FailedHeld).await?;
    waited.push(end);
    commit_rows(s, &c, waited, Verdict::Applied).await?;
    Ok(())
}

async fn tombstone_of_depended_held<S: Store>(s: &S) -> Result<(), String> {
    let c = Ctx::new();
    let (x, y) = (fresh(), fresh());
    commit_rows(s, &c, vec![c.insert(y, "target")], Verdict::Applied).await?;
    let b = base(s).await?;
    let mut p = c.proposal(b, vec![c.insert(x, "from")]);
    p.refs = vec![RefSet { from: x, field: F1, refs: vec![c.dependency("target", Some(y))] }];
    let done = commit(s, p).await?;
    ensure(done.verdict == Verdict::Applied, || format!("verdict {:?}", done.verdict))?;
    commit_rows(s, &c, vec![c.op(Op::Tombstone, y, "target", 2, &[])], Verdict::FailedHeld).await?;
    ensure(rd(latest(s).await?.get(y))?.is_some_and(|r| r.state == State::Live), || "a held tombstone changed the target".into())?;
    let b = base(s).await?;
    let mut p = c.proposal(b, vec![c.op(Op::Tombstone, y, "target", 2, &[])]);
    p.refs = vec![RefSet { from: x, field: F1, refs: Vec::new() }];
    let freed = commit(s, p).await?;
    ensure(freed.verdict == Verdict::Applied, || format!("with the reference cleared, verdict {:?}", freed.verdict))
}

/// An object that ends and another of its name that begins, in one entry: whole, in the rows' order,
/// and only if nothing refers to the first at the end.
async fn one_name_ends_and_begins<S: Store>(s: &S) -> Result<(), String> {
    let c = Ctx::new();
    let (from, old, new) = (fresh(), fresh(), fresh());
    commit_rows(s, &c, vec![c.insert(old, "n")], Verdict::Applied).await?;
    let mut p = c.proposal(base(s).await?, vec![c.insert(from, "from")]);
    p.refs = vec![RefSet { from, field: F1, refs: vec![c.dependency("n", Some(old))] }];
    let made = commit(s, p).await?;
    ensure(made.verdict == Verdict::Applied, || format!("verdict {:?}", made.verdict))?;
    let (ends, begins) = (c.op(Op::Tombstone, old, "n", 2, &[]), c.insert(new, "n"));
    commit_rows(s, &c, vec![begins.clone(), ends.clone()], Verdict::FailedName).await?;
    commit_rows(s, &c, vec![ends.clone(), begins.clone()], Verdict::FailedHeld).await?;
    ensure(rd(latest(s).await?.find(c.tenant, c.kind, "n"))?.is_some_and(|r| r.id == old), || "a replace that failed changed whose the name is".into())?;
    // The referrer is written again beside it, with nothing else of it changed.
    let mut p = c.proposal(base(s).await?, vec![ends, begins, c.op(Op::Update, from, "from", 2, &[])]);
    p.refs = vec![RefSet { from, field: F1, refs: vec![c.dependency("n", Some(new))] }];
    let done = commit(s, p).await?;
    ensure(done.verdict == Verdict::Applied, || format!("with the reference moved, verdict {:?}", done.verdict))?;
    let r = latest(s).await?;
    ensure(rd(r.find(c.tenant, c.kind, "n"))?.is_some_and(|r| r.id == new), || "the name is not the new object's".into())?;
    ensure(rd(r.refs_from(from))?.iter().all(|f| f.r.target == Some(new)), || "the reference is not to the new object".into())?;
    let mut kept = Vec::new();
    for h in rd(r.history(old, ALL))?.items {
        kept.push(h.state);
    }
    ensure(kept.first().is_some_and(|s| *s != State::Live) && kept.len() == 2, || format!("the history of the first is {kept:?}"))
}

async fn entries_counts_and_changes<S: Store>(s: &S) -> Result<(), String> {
    let c = Ctx::new();
    let x = fresh();
    let start = latest(s).await?.point().index;
    ensure(rd(latest(s).await?.count(c.tenant, true))? == 0, || "a fresh tenant counts entries".into())?;
    let done = commit_rows(s, &c, vec![c.insert(x, "a")], Verdict::Applied).await?;
    let mut bad = c.op(Op::Update, x, "a", 2, &[]);
    bad.prev = 5;
    bad.rev = 6;
    let failed = commit_rows(s, &c, vec![bad], Verdict::FailedPrev).await?;
    let r = latest(s).await?;
    ensure(rd(r.count(c.tenant, true))? == 1, || "count is not the one applied changeset".into())?;
    let e = rd(r.entry(done.index))?.ok_or("the entry is not recorded")?;
    ensure(e.tenant == c.tenant && e.actor == c.actor && e.verdict == Verdict::Applied, || format!("entry {e:?}"))?;
    ensure(e.time == done.time, || "the entry's time is not the commit's".into())?;
    let changes = changes_from(&r, start, 0)?.concat();
    ensure(changes.iter().any(|ch| ch.id == x && ch.op == Op::Insert && ch.index == done.index), || "the change feed lacks the insert".into())?;
    ensure(!changes.iter().any(|ch| ch.index == failed.index), || "the change feed holds a failed entry".into())?;
    ensure(changes.windows(2).all(|w| w[0].index <= w[1].index), || "the change feed is not in commit order".into())?;
    let at = rd(r.index_at(done.time))?.ok_or("index_at finds nothing at the commit's time")?;
    ensure(at >= done.index, || "index_at is before the entry".into())
}

/// Every change after an index, part after part.
fn changes_from(r: &dyn Reader, mut after: Index, limit: u32) -> Result<Vec<Vec<Change>>, String> {
    let mut parts = Vec::new();
    loop {
        match rd(r.changed(after, limit))? {
            Changes::All(rest) => {
                parts.push(rest);
                return Ok(parts);
            }
            Changes::Part(part) => {
                let last = part.last().ok_or("a part with nothing in it")?.index;
                ensure(last > after, || "a part that does not go on".into())?;
                after = last;
                parts.push(part);
            }
        }
    }
}

/// A list of changes that was cut says so, whatever cut it: the caller's limit or the store's own.
/// No entry is split over two parts, and the parts together are every change.
async fn changes_in_parts<S: Store>(s: &S) -> Result<(), String> {
    let c = Ctx::new();
    let start = latest(s).await?.point().index;
    // The third entry is larger than any store gives at once.
    let sizes = [2, 2, 1100, 1];
    for (e, size) in sizes.iter().enumerate() {
        let rows = (0..*size).map(|n| c.insert(fresh(), &format!("e{e}-{n}"))).collect();
        commit_rows(s, &c, rows, Verdict::Applied).await?;
    }
    let r = latest(s).await?;
    for limit in [1, 3, 4, 1000, 10_000, u32::MAX] {
        let parts = changes_from(&r, start, limit)?;
        let got: usize = parts.iter().map(Vec::len).sum();
        ensure(got == sizes.iter().sum::<usize>(), || format!("{got} changes in {} parts with a limit of {limit}", parts.len()))?;
        let split = parts.windows(2).any(|p| p[0].last().map(|c| c.index) == p[1].first().map(|c| c.index));
        ensure(!split, || format!("an entry is split with a limit of {limit}"))?;
    }
    ensure(changes_from(&r, start, 4)?.first().map(Vec::len) == Some(4), || "a limit two entries fill gives them".into())
}

/// A finalize takes the store from the version it is at to a later one, and one from any other
/// version is stale and writes nothing. The store is taken to version 1 when it is at 0: a
/// later version may be above the release the store runs, which then halts.
async fn finalize_moves_up_once<S: Store>(s: &S) -> Result<(), String> {
    let c = Ctx::new();
    let mut n = 0;
    let mut finalize = async |from: u32, to: u32, want: Verdict| -> Result<(), String> {
        n += 1;
        let id = fresh();
        let mut p = c.proposal(base(s).await?, vec![c.insert(id, &format!("finalize-{n}"))]);
        p.body = Body::Finalize { from, to };
        let got = commit(s, p).await?;
        ensure(got.verdict == want, || format!("finalize {from} to {to}: verdict {:?}, want {want:?}", got.verdict))?;
        let r = latest(s).await?;
        let there = rd(r.get(id))?.is_some();
        ensure(there == (want == Verdict::Applied), || format!("finalize {from} to {to}: its row is there: {there}"))?;
        let v = r.point().cluster_version;
        ensure(want != Verdict::Applied || v == to, || format!("the store is at version {v} after a finalize to {to}"))
    };
    if latest(s).await?.point().cluster_version == 0 {
        finalize(0, 1, Verdict::Applied).await?;
    }
    let v = latest(s).await?.point().cluster_version;
    finalize(v - 1, v, Verdict::FailedStale).await?;
    finalize(v, v, Verdict::FailedStale).await?;
    ensure(latest(s).await?.point().cluster_version == v, || "a stale finalize moved the version".into())
}

async fn digest_and_times<S: Store>(s: &S) -> Result<(), String> {
    let c = Ctx::new();
    let x = fresh();
    let first = commit_rows(s, &c, vec![c.insert(x, "a")], Verdict::Applied).await?;
    let d0 = rd(latest(s).await?.digest())?;
    let mut bad = c.op(Op::Update, x, "a", 2, &[]);
    bad.prev = 3;
    bad.rev = 4;
    let failed = commit_rows(s, &c, vec![bad], Verdict::FailedPrev).await?;
    let d1 = rd(latest(s).await?.digest())?;
    ensure(d0 == d1, || "a failed entry changed the digest".into())?;
    let last = commit_rows(s, &c, vec![c.op(Op::Update, x, "a", 2, &[(1, 9)])], Verdict::Applied).await?;
    let d2 = rd(latest(s).await?.digest())?;
    ensure(d2 != d1, || "an applied entry left the digest".into())?;
    let times = [&first, &failed, &last];
    ensure(times.windows(2).all(|w| w[0].time <= w[1].time && w[0].running <= w[1].running), || "a commit time went back".into())
}
