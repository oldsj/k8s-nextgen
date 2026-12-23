//! Memory quotas (ADR 0022): a tenant's `memory` bounds the declared memory of the live workloads
//! in it and below it, where a tenant below with its own quota counts as that quota. A changeset
//! is checked against the nearest tenant at or above its own that has a quota: workloads that
//! take it past the quota are refused (Q0201), as is a child's quota that takes it past (Q0202),
//! or a quota set below what its tenant already holds (Q0201). The rule follows the Go build's
//! `admission/quota.go`. The root has no quota.
//!
//! Quotas of tenants (ADR 0022): a tenant's `tenants` bounds the live tenants below it by the
//! same rule. Each counts one, and one with a quota of its own that quota too, so its members
//! never meet a limit above it (Q0204). Where no tenant above has one, the store's own limit is
//! the root's quota (P0604).

use crate::eval::each;
use crate::ledger::Ledger;
use ng_authz::Catalog;
use ng_kinds::Value;
use ng_model::{Id, Row};
use std::collections::HashSet;

/// The most live tenants in the whole store, the root among them (P0604): what walks them all is
/// sized to it.
const MAX_TENANTS: i64 = 20_000;

/// A workload the changeset puts or retires in its tenant, with the memory it would hold.
pub(crate) struct Workload {
    pub id: Id,
    pub name: String,
    pub retire: bool,
    pub memory: i64,
}

/// A tenant object the changeset puts in its tenant, and the quota it sets: of memory, or of
/// tenants (0 for none).
pub(crate) struct Quota {
    pub id: Id,
    pub name: String,
    pub insert: bool,
    pub quota: i64,
}

/// A refusal: code, object, message. The field is always the quota's.
pub(crate) type Refusal = (&'static str, String, String);

#[derive(Clone, Copy, Default)]
struct Held {
    workloads: i64,
    quotas: i64,
}

impl Held {
    fn total(self) -> i64 {
        self.workloads.saturating_add(self.quotas)
    }
}

struct Tree<'c, 'r> {
    c: &'c Catalog<'r>,
    t: Id,
    wk: Id,
    wls: &'c [Workload],
    quotas: &'c [Quota],
}

fn memory_of(c: &Catalog<'_>, row: &Row) -> Result<i64, String> {
    let (_, def) = c.kind_of(row)?;
    let stored = |f: &ng_kinds::SubField| def.read(f, row.fields.get(&f.id));
    Ok(if let Some(Value::Int(n)) = def.field("memory").map(stored) { n } else { 0 })
}

impl Tree<'_, '_> {
    /// What a tenant holds: its workloads' memory and, below it, each child's quota or, for a
    /// child without one, what the child holds. `workloads` and `tenants` lay the changeset's
    /// changes over the store. A loop, and no call for each level: how deep tenants nest is
    /// theirs to choose, and a worker's stack is everyone's.
    fn held(&self, y: Id, workloads: bool, tenants: bool) -> Result<Held, String> {
        let c = self.c;
        let mut h = Held::default();
        let mut todo = vec![y];
        while let Some(at) = todo.pop() {
            let laid = at == self.t && workloads;
            each(c, at, self.wk, |o| {
                if !(laid && self.wls.iter().any(|w| w.id == o.id)) {
                    h.workloads = h.workloads.saturating_add(memory_of(c, &o)?);
                }
                Ok(true)
            })?;
            for w in self.wls.iter().filter(|w| laid && !w.retire) {
                h.workloads = h.workloads.saturating_add(w.memory);
            }
            each(c, at, c.tenant_kind, |k| {
                if k.id == c.root {
                    return Ok(true);
                }
                let set = self.quotas.iter().find(|q| tenants && q.id == k.id);
                let quota = set.map_or_else(|| memory_of(c, &k), |q| Ok(q.quota))?;
                if quota > 0 {
                    h.quotas = h.quotas.saturating_add(quota);
                } else {
                    todo.push(k.id);
                }
                Ok(true)
            })?;
            for q in self.quotas.iter().filter(|q| at == self.t && tenants && q.insert) {
                h.quotas = h.quotas.saturating_add(q.quota.max(0));
            }
        }
        Ok(h)
    }
}

/// The nearest tenant at or above `t` with a memory quota, and the quota.
pub(crate) fn nearest(c: &Catalog<'_>, t: Id) -> Result<Option<(Id, i64)>, String> {
    for y in c.chain(t)?.into_iter().take_while(|y| *y != c.root) {
        let q = memory_of(c, &c.get(y)?.ok_or("a tenant above is missing")?)?;
        if q > 0 {
            return Ok(Some((y, q)));
        }
    }
    Ok(None)
}

/// Checks a changeset's memory in tenant `t`. A refusal gives the figures of the tenant whose
/// quota it passes only when the actor may read that tenant (`Sight::tell`).
pub(crate) fn check(
    c: &Catalog<'_>,
    t: Id,
    wk: Id,
    wls: &[Workload],
    quotas: &[Quota],
    sight: &ng_authz::Sight,
) -> Result<Vec<Refusal>, String> {
    let mut out = Vec::new();
    if wls.is_empty() && quotas.is_empty() {
        return Ok(out);
    }
    let tree = Tree { c, t, wk, wls, quotas };
    let top = nearest(c, t)?;
    let mut refused = false;
    for q in quotas.iter().filter(|q| q.quota > 0) {
        let h = if q.insert { Held::default() } else { tree.held(q.id, false, false)? };
        if h.total() > q.quota {
            out.push(("Q0201", q.name.clone(), format!("a memory quota of {} bytes is below the {} bytes the tenant already holds", q.quota, h.total())));
            refused = true;
        }
    }
    let Some((top, limit)) = top else { return Ok(out) };
    if refused {
        return Ok(out);
    }
    let before = tree.held(top, false, false)?;
    let after_w = tree.held(top, true, false)?;
    if after_w.total() > limit && after_w.total() > before.total() {
        let object = wls.iter().find(|w| !w.retire).map_or("workload".to_owned(), |w| w.name.clone());
        let asks = after_w.total() - before.total();
        let msg = sight.tell(
            c,
            top,
            |path| format!("tenant {path} has a memory quota of {limit} bytes and holds {} bytes, and this changeset asks {asks} more", before.total()),
            &format!("this changeset asks {asks} bytes more than the memory quota of a tenant above this one has left"),
        )?;
        out.push(("Q0201", object, msg));
        return Ok(out);
    }
    let after = tree.held(top, true, true)?;
    if after.total() > limit
        && after.total() > after_w.total()
        && let Some(q) = quotas.first()
    {
        out.push(("Q0202", q.name.clone(), format!("a quota of {} bytes is more than the tenant above has left of its own", q.quota)));
    }
    Ok(out)
}

/// Checks the tenants a changeset makes in tenant `t`, and the quotas of tenants it sets there. A
/// tenant it deletes in the same changeset gives no room.
pub(crate) fn check_tenants(c: &Catalog<'_>, t: Id, ledger: &Ledger, puts: &[Quota], sight: &ng_authz::Sight) -> Result<Vec<Refusal>, String> {
    let mut out = Vec::new();
    let Some(first) = puts.first() else { return Ok(out) };
    let sums = ledger.below(c.root, &puts.iter().filter(|q| !q.insert).map(|q| q.id).collect::<HashSet<Id>>());
    let sum = |y: Id| sums.get(&y).copied().unwrap_or(0);
    let above = ledger.quota(t);
    let mut before = sum(above.map_or(c.root, |(y, _)| y));
    let mut asks = 0;
    for q in puts {
        if q.insert {
            asks += 1 + q.quota;
            continue;
        }
        // One without a quota counts what is below it, one with a quota that quota.
        let below = sum(q.id);
        let had = ledger.quota(q.id).filter(|(y, _)| *y == q.id).map(|(_, had)| had);
        if had.is_none() {
            before += below;
        }
        if q.quota > 0 && below > q.quota {
            out.push(("Q0204", q.name.clone(), format!("a quota of {} tenants is below the {below} the tenant already holds", q.quota)));
        }
        asks += if q.quota > 0 { q.quota } else { below } - had.unwrap_or(below);
    }
    if !out.is_empty() || asks <= 0 {
        return Ok(out);
    }
    let whole = "a tenant with a quota of tenants counts as itself and its quota";
    let (code, msg) = match above {
        Some((y, limit)) if before + asks > limit => (
            "Q0204",
            sight.tell(
                c,
                y,
                |path| format!("tenant {path} has a quota of {limit} tenants and holds {before}, and this changeset asks {asks} more; {whole}"),
                &format!("this changeset asks {asks} tenants more than the quota of a tenant above this one has left; {whole}"),
            )?,
        ),
        // The store's count is the cluster's: it is the root's to read. The root counts as one.
        None if 1 + before + asks > MAX_TENANTS => (
            "P0604",
            sight.tell(
                c,
                c.root,
                |_| format!("this changeset asks {asks} tenants; the store holds {} of a budget of {MAX_TENANTS}; {whole}", 1 + before),
                &format!("this changeset asks {asks} tenants, more than the cluster has room for; {whole}"),
            )?,
        ),
        Some(_) | None => return Ok(out),
    };
    out.push((code, first.name.clone(), msg));
    Ok(out)
}
