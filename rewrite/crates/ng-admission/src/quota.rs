//! Memory quotas (ADR 0022): a tenant's `memory` bounds the declared memory of the live workloads
//! in it and below it, where a tenant below with its own quota counts as that quota. A changeset
//! is checked against the nearest tenant at or above its own that has a quota: workloads that
//! take it past the quota are refused (Q0201), as is a child's quota that takes it past (Q0202),
//! or a quota set below what its tenant already holds (Q0201). The rule follows the Go build's
//! `admission/quota.go`. The root has no quota.

use ng_authz::Catalog;
use ng_kinds::Value;
use ng_model::{Id, Page, Row, State};

/// A workload the changeset puts or retires in its tenant, with the memory it would hold.
pub(crate) struct Workload {
    pub id: Id,
    pub name: String,
    pub retire: bool,
    pub memory: i64,
}

/// A tenant object the changeset puts in its tenant whose quota it sets.
pub(crate) struct Quota {
    pub id: Id,
    pub name: String,
    pub insert: bool,
    pub quota: i64,
}

/// A refusal: code, object, message. The field is always `memory`.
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

fn int_field(c: &Catalog<'_>, row: &Row, name: &str) -> Result<i64, String> {
    let (_, def) = c.kind_of(row)?;
    Ok(Catalog::values(&def, row)
        .into_iter()
        .find(|(_, n, _)| n == name)
        .map_or(0, |(_, _, v)| match v {
            Value::Int(n) => n,
            Value::Absent | Value::Str(_) | Value::Bool(_) | Value::List(_) | Value::Map(_) | Value::Record(_) => 0,
        }))
}

fn all(c: &Catalog<'_>, tenant: Id, kind: Id) -> Result<Vec<Row>, String> {
    let mut out = Vec::new();
    let mut after = None;
    loop {
        let p = c.r.list(tenant, kind, Page { after: after.take(), limit: 0 }).map_err(|e| format!("the store's read failed: {e:?}"))?;
        out.extend(p.items);
        match p.next {
            Some(n) => after = Some(n),
            None => return Ok(out),
        }
    }
}

impl Tree<'_, '_> {
    fn quota_of(&self, row: &Row, tenants: bool) -> Result<i64, String> {
        if tenants && let Some(q) = self.quotas.iter().find(|q| q.id == row.id) {
            return Ok(q.quota);
        }
        int_field(self.c, row, "memory")
    }

    /// What a tenant holds: its workloads' memory and, below it, each child's quota or, for a
    /// child without one, what the child holds. `workloads` and `tenants` lay the changeset's
    /// changes over the store.
    fn held(&self, y: Id, workloads: bool, tenants: bool) -> Result<Held, String> {
        let mut h = Held::default();
        for o in all(self.c, y, self.wk)? {
            if o.state != State::Live || y == self.t && workloads && self.wls.iter().any(|w| w.id == o.id) {
                continue;
            }
            h.workloads = h.workloads.saturating_add(int_field(self.c, &o, "memory")?);
        }
        if y == self.t && workloads {
            for w in self.wls.iter().filter(|w| !w.retire) {
                h.workloads = h.workloads.saturating_add(w.memory);
            }
        }
        let mut kids: Vec<(Id, i64, bool)> = Vec::new();
        for k in all(self.c, y, self.c.tenant_kind)? {
            if k.id == y || k.id == self.c.root || k.state != State::Live {
                continue;
            }
            kids.push((k.id, self.quota_of(&k, tenants)?, true));
        }
        if y == self.t && tenants {
            for q in self.quotas.iter().filter(|q| q.insert) {
                kids.push((q.id, q.quota, false));
            }
        }
        for (id, q, stored) in kids {
            if q > 0 {
                h.quotas = h.quotas.saturating_add(q);
            } else if stored {
                let below = self.held(id, workloads, tenants)?;
                h.workloads = h.workloads.saturating_add(below.workloads);
                h.quotas = h.quotas.saturating_add(below.quotas);
            }
        }
        Ok(h)
    }
}

/// Checks a changeset's memory in tenant `t`. `shows` says whether the actor may read a
/// tenant: a refusal gives the figures of the tenant whose quota it passes only then.
pub(crate) fn check(
    c: &Catalog<'_>,
    t: Id,
    wk: Id,
    wls: &[Workload],
    quotas: &[Quota],
    shows: &dyn Fn(Id) -> Result<bool, String>,
) -> Result<Vec<Refusal>, String> {
    let mut out = Vec::new();
    if wls.is_empty() && quotas.is_empty() {
        return Ok(out);
    }
    let tree = Tree { c, t, wk, wls, quotas };
    let mut top = None;
    for y in c.chain(t)? {
        if y == c.root {
            break;
        }
        let row = c.get(y)?.ok_or("a tenant above is missing")?;
        let q = int_field(c, &row, "memory")?;
        if q > 0 {
            top = Some((y, q));
            break;
        }
    }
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
        let msg = if shows(top)? {
            format!("tenant {} has a memory quota of {limit} bytes and holds {} bytes, and this changeset asks {asks} more", c.tenant_path(top)?, before.total())
        } else {
            format!("this changeset asks {asks} bytes more than the memory quota of a tenant above this one has left")
        };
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
