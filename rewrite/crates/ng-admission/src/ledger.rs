//! Write budgets in their smallest form (ADR 0022): a tenant's `write_budget` is bytes a minute,
//! held as two levels, its changes and its allowance, each filling at its rate up to ten
//! minutes of it. A person's changeset or approval is charged its bytes and a fixed 1,024 to the
//! nearest tenant at or above its own that has a budget; a refusable one is refused while the
//! changes level is at or below zero (Q0102), and one admission never refuses for that (every
//! change a delete, or only a child tenant's budget changed) is charged to the allowance too and
//! refused while the allowance is spent (Q0104). A budget is shared with the budgets below it:
//! a tenant's own rate is its budget less the budgets of its nearest budgeted descendants.
//!
//! The levels are a fold over the log, kept in memory and carried forward at each turn from the
//! last index folded; opened on a store with entries, the fold starts at the first. The rules
//! follow the Go build's `store/levels.go`. Not built: a refusal before the turn,
//! decision budgets, the levels in `/v1/usage`.

use crate::names::Routes;
use ng_authz::{Catalog, Reply, Sight, come_again};
use ng_kinds::{Value, WRITTEN, decode};
use ng_model::{Body, Change, Changes, FieldId, Id, Index, Op, Page, State, Verdict};
use std::collections::hash_map::Entry;
use std::collections::{BTreeMap, HashMap, HashSet};

/// Units a byte is worth: a rate of R bytes a minute refills R units a millisecond.
const UNIT: i64 = 60_000;
/// A level holds this many minutes of its rate.
const MINUTES: i64 = 10;
/// What every charged entry costs on top of its bytes.
const FIXED: i64 = 1024;
/// When whoever may not read the tenant of a spent budget is told to come again: a minute, since
/// how deep it is spent is a figure of that tenant.
const LOOK_AGAIN: u64 = 60_000;

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub(crate) struct Level {
    pub rate: i64,
    pub level: i64,
    pub running: i64,
}

fn cap_of(rate: i64) -> i64 {
    MINUTES.saturating_mul(rate.max(0)).saturating_mul(UNIT)
}

impl Level {
    fn cap(&self) -> i64 {
        cap_of(self.rate)
    }

    /// The level refilled to the running time `run` (ms), never above its capacity.
    pub fn at(&self, run: i64) -> i64 {
        let c = self.cap();
        let dt = run - self.running;
        if dt <= 0 || self.level >= c || self.rate <= 0 {
            return self.level.min(c);
        }
        let v = i128::from(self.level) + i128::from(self.rate) * i128::from(dt);
        i64::try_from(v.min(i128::from(c))).unwrap_or(c)
    }

    /// How many milliseconds after `run` a level that is spent is above zero again, with nothing
    /// more charged. None: it does not refill.
    pub fn back_in(&self, run: i64) -> Option<u64> {
        let debt = self.at(run).min(0).unsigned_abs();
        u64::try_from(self.rate).ok().filter(|rate| *rate > 0).map(|rate| debt / rate + 1)
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) struct Budget {
    pub changes: Level,
    pub allowance: Level,
}

/// The refusal of a write for the spent level of tenant `of`. The tenant is named, and when it has
/// some again is said, only to an actor that may read it.
pub(crate) fn spent(c: &Catalog<'_>, sight: &Sight, of: Id, code: &str, what: &str, level: Level, run: i64) -> Result<Reply, String> {
    let msg = sight.tell(c, of, |path| format!("the write budget of tenant {path} {what}"), &format!("the write budget of a tenant above this one {what}"))?;
    let retry = if sight.sees(c, of)? { level.back_in(run) } else { None };
    Ok(come_again(code, &msg, retry.unwrap_or(LOOK_AGAIN)))
}

/// The share of a debt a part of a rate takes, rounded toward more debt.
fn debt_share(debt: i64, part: i64, whole: i64) -> i64 {
    if debt >= 0 || part <= 0 || whole <= 0 {
        return 0;
    }
    if part >= whole {
        return debt;
    }
    let n = i128::from(debt) * i128::from(part);
    let w = i128::from(whole);
    i64::try_from(n.div_euclid(w)).unwrap_or(debt)
}

/// One row as the always-admitted test reads it: its op, identity, kind and the fields it sets.
pub(crate) struct Seen<'a> {
    pub op: Op,
    pub id: Id,
    pub kind: Id,
    pub fields: &'a [FieldId],
}

/// Whether a changeset in `tenant` is never refused for a spent changes level, by its rows
/// alone: each row a retirement, or an update of another tenant's object that changes its
/// write budget and nothing else. An empty one, or one with references, is not.
pub(crate) fn always_admitted(tenant: Id, tenant_kind: Id, budget_field: Option<FieldId>, rows: &[Seen<'_>]) -> bool {
    !rows.is_empty()
        && rows.iter().all(|r| match r.op {
            Op::Retire | Op::Tombstone => true,
            // A budget set for the first time also leaves the object's list of defaulted fields.
            Op::Update => {
                r.kind == tenant_kind
                    && r.id != tenant
                    && r.fields.iter().any(|f| Some(*f) == budget_field)
                    && r.fields.iter().all(|f| Some(*f) == budget_field || *f == WRITTEN)
            }
            Op::Insert => false,
        })
}

/// Whether an entry is charged: a person's changeset or approval, which is a decision no
/// controller's declaration stands behind.
fn charged(body: &Body) -> bool {
    match body {
        Body::Changeset { .. } => true,
        Body::Decision { reason, declared, .. } => reason == "approval" && *declared == 0,
        Body::Bootstrap { .. } | Body::Finalize { .. } => false,
    }
}

pub(crate) fn budget_field(c: &Catalog<'_>) -> Result<Option<FieldId>, String> {
    let tk = c.get(c.tenant_kind)?.ok_or("the tenant kind is missing")?;
    Ok(c.def(&tk)?.field("write_budget").map(|f| f.id))
}

/// The field of a tenant's quota of tenants.
fn quota_field(c: &Catalog<'_>) -> Result<Option<FieldId>, String> {
    let tk = c.get(c.tenant_kind)?.ok_or("the tenant kind is missing")?;
    Ok(c.def(&tk)?.field("tenants").map(|f| f.id))
}

/// The levels, and the tree they are on. A tenant never moves, so its parent is kept from the
/// entry that made it: a budget's change walks up from every other budget, and a read of the
/// store for each step would hold the turn for seconds in a store of many tenants.
pub(crate) struct Ledger {
    folded: Index,
    budgets: HashMap<Id, Budget>,
    /// The tenant each tenant is in, a deleted one's too: its budget stays where it was.
    parents: HashMap<Id, Id>,
    live: HashSet<Id>,
    /// The live tenants with a quota of tenants, and the quota.
    quotas: HashMap<Id, i64>,
    /// The live routes by host, which follow the log as the levels do.
    pub routes: Routes,
}

impl Default for Ledger {
    fn default() -> Ledger {
        Ledger { folded: Index(0), budgets: HashMap::new(), parents: HashMap::new(), live: HashSet::new(), quotas: HashMap::new(), routes: Routes::default() }
    }
}

impl Ledger {
    /// A tenant and those above it, nearest first. The root is in itself.
    pub fn up(&self, t: Id) -> impl Iterator<Item = Id> {
        std::iter::successors(Some(t), |at| self.parents.get(at).copied().filter(|p| p != at))
    }

    /// The nearest tenant at or above `t` with a budget.
    pub fn nearest(&self, t: Id) -> Option<Id> {
        self.up(t).find(|y| self.budgets.contains_key(y))
    }

    /// The nearest tenant strictly above `y` with a budget.
    fn above(&self, y: Id) -> Option<Id> {
        self.up(y).skip(1).find(|a| self.budgets.contains_key(a))
    }

    /// What the budgets of `y`'s nearest budgeted descendants hold.
    pub fn held_below(&self, y: Id) -> i64 {
        self.budgets.iter().filter(|(z, _)| **z != y && self.above(**z) == Some(y)).fold(0, |sum, (_, b)| sum.saturating_add(b.allowance.rate))
    }

    /// The nearest tenant at or above `t` with a quota of tenants, and the quota.
    pub fn quota(&self, t: Id) -> Option<(Id, i64)> {
        self.up(t).find_map(|y| self.quotas.get(&y).map(|q| (y, *q)))
    }

    /// What the live tenants below each tenant come to: each counts one, and one with a quota of
    /// tenants its quota too and nothing below it. The sums are of the tenants with a quota, the
    /// root and those in `also`, each of them counted for the nearest of them above it. One pass
    /// over the tenants, whatever their depth: each finds its own nearest once.
    pub fn below(&self, root: Id, also: &HashSet<Id>) -> HashMap<Id, i64> {
        let mut over: HashMap<Id, Id> = HashMap::new();
        let mut sums = HashMap::new();
        for t in self.live.iter().filter(|t| **t != root) {
            let mut passed = Vec::new();
            let mut at = *t;
            let top = loop {
                if let Some(top) = over.get(&at) {
                    break *top;
                }
                passed.push(at);
                at = self.parents.get(&at).copied().unwrap_or(root);
                if at == root || self.quotas.contains_key(&at) || also.contains(&at) {
                    break at;
                }
            };
            over.extend(passed.into_iter().map(|p| (p, top)));
            *sums.entry(top).or_insert(0) += 1 + self.quotas.get(t).copied().unwrap_or(0);
        }
        sums
    }

    pub fn get(&self, t: Id) -> Option<Budget> {
        self.budgets.get(&t).copied()
    }

    /// Carries the levels forward to the reader's point.
    pub fn fold(&mut self, c: &Catalog<'_>, release: Id) -> Result<(), String> {
        let to = c.reader().point().index;
        if to.0 <= self.folded.0 {
            return Ok(());
        }
        let rd = |e| format!("the store's read failed: {e:?}");
        let (wb, tq) = (budget_field(c)?, quota_field(c)?);
        // Every row change after the last index folded, by index.
        let mut rows: BTreeMap<u64, Vec<Change>> = BTreeMap::new();
        let mut after = Some(self.folded);
        while let Some(at) = after {
            let (batch, more) = match c.reader().changed(at, 1000).map_err(rd)? {
                Changes::All(batch) => (batch, false),
                Changes::Part(batch) => (batch, true),
            };
            after = batch.last().map(|ch| ch.index).filter(|_| more);
            for ch in batch {
                rows.entry(ch.index.0).or_default().push(ch);
            }
        }
        let mut set: HashMap<Id, HashMap<u64, i64>> = HashMap::new();
        // All that is read is read before a level moves. The store may end the reader at any call,
        // and what was charged by then would be charged again by the next fold.
        let mut entries = Vec::new();
        for i in self.folded.0 + 1..=to.0 {
            entries.extend(c.reader().entry(Index(i)).map_err(rd)?.filter(|e| e.verdict == Verdict::Applied).map(|e| (i, e)));
        }
        let mut quotas: HashMap<Id, i64> = HashMap::new();
        for ch in rows.values().flatten().filter(|ch| ch.kind == c.tenant_kind && ch.id != c.root) {
            if wb.is_some_and(|f| ch.fields.contains(&f))
                && let Entry::Vacant(e) = set.entry(ch.id)
            {
                e.insert(budgets_since(c, ch.id, self.folded, wb)?);
            }
            let gone = match ch.op {
                Op::Retire | Op::Tombstone => true,
                Op::Insert | Op::Update => false,
            };
            // A quota counts as it is now, so only its newest value is read.
            if (gone || tq.is_some_and(|f| ch.fields.contains(&f)))
                && let Entry::Vacant(e) = quotas.entry(ch.id)
            {
                let row = c.get(ch.id)?.filter(|r| r.state == State::Live);
                let q = row.as_ref().and_then(|r| r.fields.get(&tq?)).map(decode);
                e.insert(if let Some(Ok(Value::Int(q))) = q { q } else { 0 });
            }
        }
        let routes = Routes::read(c, rows.values().flatten())?;
        for (i, e) in entries {
            let rs = rows.get(&i).map(Vec::as_slice).unwrap_or(&[]);
            let run = e.running;
            if charged(&e.body)
                && e.actor != release
                && let Some(h) = self.nearest(e.tenant)
            {
                let seen: Vec<Seen<'_>> = rs.iter().map(|ch| Seen { op: ch.op, id: ch.id, kind: ch.kind, fields: &ch.fields }).collect();
                let always = match &e.body {
                    Body::Changeset { .. } => always_admitted(e.tenant, c.tenant_kind, wb, &seen),
                    Body::Decision { .. } | Body::Bootstrap { .. } | Body::Finalize { .. } => false,
                };
                self.charge(h, i64::from(e.bytes), always, run);
            }
            for ch in rs.iter().filter(|ch| ch.kind == c.tenant_kind) {
                match ch.op {
                    Op::Insert => {
                        self.parents.insert(ch.id, ch.tenant);
                        self.live.insert(ch.id);
                    }
                    Op::Retire | Op::Tombstone => {
                        self.live.remove(&ch.id);
                    }
                    Op::Update => {}
                }
                let budget_set = wb.is_some_and(|f| ch.fields.contains(&f));
                let put = match ch.op {
                    Op::Insert | Op::Update => true,
                    Op::Retire | Op::Tombstone => false,
                };
                if !put || !budget_set || ch.id == c.root {
                    continue;
                }
                let b = set.get(&ch.id).and_then(|revs| revs.get(&i)).copied().unwrap_or(0).max(0);
                let inserted = match ch.op {
                    Op::Insert => true,
                    Op::Update | Op::Retire | Op::Tombstone => false,
                };
                self.budget(ch.id, b, run, inserted);
            }
        }
        for (id, q) in quotas {
            if q > 0 {
                self.quotas.insert(id, q);
            } else {
                self.quotas.remove(&id);
            }
        }
        self.routes.follow(routes);
        self.folded = to;
        Ok(())
    }

    fn charge(&mut self, h: Id, bytes: i64, always: bool, run: i64) {
        let Some(b) = self.budgets.get_mut(&h) else { return };
        let charge = bytes.saturating_add(FIXED).saturating_mul(UNIT);
        let before = b.changes.at(run);
        let mut after = before.saturating_sub(charge);
        if always {
            after = after.max(before.min(-b.changes.cap()));
        }
        b.changes = Level { rate: b.changes.rate, level: after, running: run.max(b.changes.running) };
        if always {
            let ab = b.allowance.at(run);
            b.allowance = Level { rate: b.allowance.rate, level: ab.saturating_sub(charge), running: run.max(b.allowance.running) };
        }
    }

    /// Moves the levels for tenant `y`'s write budget set to `b` at running time `run`.
    fn budget(&mut self, y: Id, b: i64, run: i64, inserted: bool) {
        let had = self.budgets.get(&y).copied();
        match had {
            None if b == 0 => return,
            Some(h) if h.allowance.rate == b => return,
            None | Some(_) => {}
        }
        let above = self.above(y);
        let a_now = above.and_then(|a| self.budgets.get(&a).copied());
        let own_old = had.map_or(0, |h| h.changes.rate);
        let mut own_new = 0;
        if b > 0 {
            let held = match had {
                Some(h) => h.allowance.rate - h.changes.rate,
                None if inserted => 0,
                None => self.held_below(y),
            };
            own_new = b - held;
        }
        let set_a = |budgets: &mut HashMap<Id, Budget>, mav: i64, aav: i64| {
            if let (Some(a), Some(ab)) = (above, a_now) {
                let rate = ab.changes.rate - (own_new - own_old);
                budgets.insert(
                    a,
                    Budget {
                        changes: Level { rate, level: mav.min(cap_of(rate)), running: run.max(ab.changes.running) },
                        allowance: Level { rate: ab.allowance.rate, level: aav.min(ab.allowance.cap()), running: run.max(ab.allowance.running) },
                    },
                );
            }
        };
        match had {
            Some(my) if b == 0 => {
                let (mv, av) = (my.changes.at(run), my.allowance.at(run));
                self.budgets.remove(&y);
                if let Some(ab) = a_now {
                    set_a(&mut self.budgets, ab.changes.at(run) + mv, ab.allowance.at(run) + av.min(0));
                }
            }
            None => {
                let mut ny = Level { rate: own_new, level: 0, running: run };
                let mut na = Level { rate: b, level: 0, running: run };
                match a_now {
                    Some(ab) => {
                        let (mav, aav) = (ab.changes.at(run), ab.allowance.at(run));
                        ny.level = mav.min(ny.cap()).max(0);
                        if mav <= 0 {
                            ny.level = debt_share(mav, own_new, ab.changes.rate);
                        }
                        na.level = aav.min(na.cap()).max(0);
                        self.budgets.insert(y, Budget { changes: ny, allowance: na });
                        set_a(&mut self.budgets, mav - ny.level, aav - na.level);
                    }
                    None => {
                        ny.level = ny.cap();
                        na.level = na.cap();
                        self.budgets.insert(y, Budget { changes: ny, allowance: na });
                    }
                }
            }
            Some(my) => {
                let mut ny = Level { rate: own_new, level: my.changes.at(run), running: run.max(my.changes.running) };
                let mut na = Level { rate: b, level: my.allowance.at(run), running: run.max(my.allowance.running) };
                if a_now.is_some() {
                    ny.level = ny.level.min(ny.cap());
                    na.level = na.level.min(na.cap());
                } else {
                    ny.level = ny.level.min(ny.cap()).max(-ny.cap());
                    na.level = na.level.min(na.cap()).max(-na.cap());
                }
                self.budgets.insert(y, Budget { changes: ny, allowance: na });
                if let Some(ab) = a_now {
                    set_a(&mut self.budgets, ab.changes.at(run), ab.allowance.at(run));
                }
            }
        }
    }
}

/// The write budget in each revision of a tenant written after an index, by the revision's own
/// index. A fold reads a tenant's history once: read again for each change, a budget changed n
/// times would cost the next start n² revisions.
fn budgets_since(c: &Catalog<'_>, id: Id, folded: Index, wb: Option<FieldId>) -> Result<HashMap<u64, i64>, String> {
    let mut out = HashMap::new();
    let mut after = None;
    loop {
        let p = c.reader().history(id, Page { after: after.take(), limit: 0 }).map_err(|e| format!("the store's read failed: {e:?}"))?;
        for row in &p.items {
            if row.index <= folded {
                return Ok(out);
            }
            let raw = wb.and_then(|f| row.fields.get(&f));
            out.insert(row.index.0, if let Some(Ok(Value::Int(n))) = raw.map(decode) { n } else { 0 });
        }
        match p.next {
            Some(n) => after = Some(n),
            None => return Ok(out),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_level_refills_to_its_capacity() {
        let l = Level { rate: 1, level: -10, running: 0 };
        assert_eq!(l.at(5), -5);
        assert_eq!(l.at(10_000_000), cap_of(1));
        assert_eq!(debt_share(-7, 1, 2), -4);
    }
}
