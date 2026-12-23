//! Which gateway serves a route, and whom a route for members lets in (ADR 0025). Each is said here
//! once: for what a plan judges and tells, and for what a gateway is sent.

use crate::eval::each;
use crate::names::of_row;
use ng_authz::{Catalog, parse_id};
use ng_model::{Id, Row, State};
use ng_storeapi::Reader;
use std::collections::{BTreeSet, HashMap};

/// The gateway that the nearest of these names: a route or a tenant, and the tenants above it in
/// their order. One that is named and not there is no reason to go on to the next.
pub(crate) fn nearest(up: impl IntoIterator<Item = Id>, mut named: impl FnMut(Id) -> Result<Option<String>, String>) -> Result<Option<String>, String> {
    for id in up {
        if let Some(name) = named(id)? {
            return Ok(Some(name));
        }
    }
    Ok(None)
}

fn text(c: &Catalog<'_>, row: &Row, field: &str) -> Result<Option<String>, String> {
    let def = c.kind_of(row)?.1;
    Ok(of_row(&def, row)(field).as_str().map(str::to_owned))
}

/// The gateway of a route, or, given a tenant, of its routes that name none. None: no gateway serves
/// it.
pub fn gateway_of(r: &dyn Reader, of: Id) -> Result<Option<Id>, String> {
    let c = Catalog::open(r)?;
    let kind = c.kind_row(c.root, "gateway")?.ok_or("there is no gateway kind")?.id;
    let missing = "a route or a tenant is missing";
    let up = [of].into_iter().chain(c.chain(c.get(of)?.ok_or(missing)?.tenant)?);
    let Some(name) = nearest(up, |id| text(&c, &c.get(id)?.ok_or(missing)?, "gateway"))? else { return Ok(None) };
    Ok(c.find(c.root, kind, &name)?.map(|g| g.id))
}

/// The tenants whose routes a gateway serves when they name none. It reads each tenant once, however
/// many are below one another.
pub fn tenants_of(r: &dyn Reader, gateway: Id) -> Result<BTreeSet<Id>, String> {
    let c = Catalog::open(r)?;
    let Some(gateway) = c.get(gateway)?.filter(|g| g.state == State::Live) else { return Ok(BTreeSet::new()) };
    let mut all: HashMap<Id, (Id, Option<String>)> = HashMap::new();
    let mut todo = vec![c.root];
    while let Some(at) = todo.pop() {
        each(&c, at, c.tenant_kind, |t| {
            all.insert(t.id, (t.tenant, text(&c, &t, "gateway")?));
            // The root is an object of its own tenant.
            todo.extend((t.id != c.root).then_some(t.id));
            Ok(true)
        })?;
    }
    let up = |t: Id| std::iter::successors(Some(t), |at| all.get(at).map(|(above, _)| *above).filter(|above| above != at));
    let mut out = BTreeSet::new();
    for t in all.keys() {
        if nearest(up(*t), |id| Ok(all.get(&id).and_then(|(_, named)| named.clone())))?.is_some_and(|name| name == gateway.name) {
            out.insert(*t);
        }
    }
    Ok(out)
}

/// The persons with a role, by the tenant that each has it on.
pub struct Members(HashMap<Id, BTreeSet<Id>>);

impl Members {
    pub fn read(r: &dyn Reader) -> Result<Members, String> {
        let c = Catalog::open(r)?;
        let kind = c.kind_row(c.root, "grant")?.ok_or("there is no grant kind")?.id;
        let mut on: HashMap<Id, BTreeSet<Id>> = HashMap::new();
        each(&c, c.root, kind, |g| {
            let id = |field| Ok::<_, String>(text(&c, &g, field)?.and_then(|id| parse_id(&id)));
            if let (Some(actor), Some(tenant)) = (id("actor")?, id("tenant")?)
                && let Some(who) = c.get(actor)?.filter(|a| a.state == State::Live)
                // An agent acts for a person who is a member by a line of their own, or is none.
                && text(&c, &who, "type")?.as_deref() == Some("person")
            {
                on.entry(tenant).or_default().insert(actor);
            }
            Ok(true)
        })?;
        Ok(Members(on))
    }

    /// Those with a role on one tenant.
    pub fn on(&self, tenant: Id) -> impl Iterator<Item = Id> {
        self.0.get(&tenant).into_iter().flatten().copied()
    }

    /// Whom a route for members lets in, given its tenant and those above it.
    pub fn of(&self, up: impl IntoIterator<Item = Id>) -> BTreeSet<Id> {
        up.into_iter().flat_map(|t| self.on(t)).collect()
    }
}
