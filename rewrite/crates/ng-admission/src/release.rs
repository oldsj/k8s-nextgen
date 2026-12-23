//! What a release writes of itself: the bootstrap entry of an empty store, and the finalize entry
//! that brings an older one to it (ADR 0020). Both hold the seed's kinds, its controllers'
//! declarations and an actor for each controller.
//!
//! A store is judged at one read point, whole, before anything is written: every refusal is found,
//! with its code. The finalize is one entry with that point as its base, so it brings all of what
//! was judged, or nothing.

use crate::eval::{below, listed};
use crate::{Fresh, Ids};
use ng_authz::Catalog;
use ng_kinds::{CONTROLLER, Declaration, KIND_KIND, KindDef, Seed, Value, carry, codes, display, encode, insert_fields, kind_kind};
use ng_model::{Body, Class, Fields, Gen, Id, Op, Page, Proposal, Row, RowOp, State};
use ng_storeapi::Reader;
use std::collections::HashMap;

/// The store is at a later release's cluster version.
const NEWER: &str = "P0506";
/// The store is at this release's version and holds another seed.
const OTHER_BUILD: &str = "P0507";
/// The store is more than one release behind.
const OLDER: &str = "P0527";
/// A declaration would leave rows no controller may end.
const LEFT_ROWS: &str = "P0522";

/// What a release has to write in a store before it serves it.
pub(crate) enum Due {
    Nothing,
    Bootstrap,
    /// The finalize entry, and what it brings, a line each.
    Finalize { entry: Box<Proposal>, plan: Vec<String> },
}

/// The name of a controller's actor. No person's name holds a colon.
pub(crate) fn actor_name(controller: &str) -> String {
    format!("controller:{controller}")
}

fn insert(id: Id, tenant: Id, kind: (Id, u64), class: Class, name: &str, writer: Id, set: Fields) -> RowOp {
    RowOp {
        op: Op::Insert,
        id,
        tenant,
        kind: kind.0,
        kind_rev: kind.1,
        class,
        name: name.to_owned(),
        rev: 1,
        prev: 0,
        writer,
        target: None,
        set,
        old: Fields::new(),
    }
}

/// An update of a row by the release: the values that differ, a value it no longer has among them.
fn update(row: &Row, kind_rev: u64, release: Id, want: &Fields) -> RowOp {
    let mut set: Fields = want.iter().filter(|(id, v)| row.fields.get(id) != Some(v)).map(|(id, v)| (*id, v.clone())).collect();
    set.extend(row.fields.keys().filter(|id| !want.contains_key(id)).map(|id| (*id, encode(&Value::Absent))));
    let old = set.keys().map(|id| (*id, row.fields.get(id).cloned().unwrap_or_else(|| encode(&Value::Absent)))).collect();
    RowOp {
        op: Op::Update,
        id: row.id,
        tenant: row.tenant,
        kind: row.kind,
        kind_rev,
        class: row.class,
        name: row.name.clone(),
        rev: row.rev + 1,
        prev: row.rev,
        writer: release,
        target: row.target,
        set,
        old,
    }
}

fn actor_fields(def: &KindDef, name: &str, kind: &str) -> Fields {
    insert_fields(def, &[("display", Value::Str(name.into())), ("type", Value::Str(kind.into()))])
}

fn seed_def<'s>(seed: &'s Seed, name: &str) -> Result<&'s KindDef, String> {
    Ok(&seed.kind(name).ok_or_else(|| format!("the seed has no {name} kind"))?.def)
}

/// The first entry of an empty store.
pub(crate) fn bootstrap(seed: &Seed, ms: i64) -> Result<Proposal, String> {
    let mut ids = Fresh { ms };
    let (root, kk, release) = (ids.fresh(), ids.fresh(), ids.fresh());
    let one = |id: Id, kind: Id, name: &str, set: Fields| insert(id, root, (kind, 1), Class::Declared, name, release, set);
    let mut rows = vec![one(kk, kk, KIND_KIND, kind_kind().to_fields())];
    let mut kinds = HashMap::new();
    for k in &seed.kinds {
        let id = ids.fresh();
        kinds.insert(k.name.as_str(), id);
        rows.push(one(id, kk, &k.name, k.def.to_fields()));
    }
    rows.push(one(root, kinds["tenant"], "root", insert_fields(seed_def(seed, "tenant")?, &[])));
    let actor = seed_def(seed, "actor")?;
    rows.push(one(release, kinds["actor"], "release", actor_fields(actor, "release", "release")));
    for c in &seed.controllers {
        let name = actor_name(&c.declaration.name);
        rows.push(one(ids.fresh(), kinds["actor"], &name, actor_fields(actor, &name, "controller")));
        rows.push(one(ids.fresh(), kinds[CONTROLLER], &c.declaration.name, c.fields.clone()));
    }
    Ok(entry(None, root, release, Body::Bootstrap { cluster_version: seed.cluster_version }, rows))
}

fn entry(base: Option<ng_model::Index>, root: Id, release: Id, body: Body, rows: Vec<RowOp>) -> Proposal {
    Proposal { base, generation: Gen(1), tenant: root, actor: release, body, request: None, rows, refs: Vec::new(), resolves: Vec::new() }
}

/// What a release has to write in the store at a read point, or every reason it may not serve
/// it, each with its code. It writes nothing.
pub(crate) fn judge(r: &dyn Reader, seed: &Seed, ms: i64) -> Result<Due, String> {
    // Empty: no entry carries a proposal. A store on disk writes entries of its own (its
    // membership, and a blank entry each time a leader starts) at indexes that hold no entry a
    // reader sees, so the store's index is not the test.
    if r.index_at(i64::MAX).map_err(|e| format!("the store: {e:?}"))?.is_none() {
        return Ok(Due::Bootstrap);
    }
    let point = r.point();
    let (from, to) = (point.cluster_version, seed.cluster_version);
    if from > to {
        return Err(format!("{NEWER}: the store is at cluster version {from}, above this release's, {to}: start release {from} or later"));
    }
    if from + 1 < to {
        return Err(format!("{OLDER}: the store is at cluster version {from}, more than one below this release's, {to}: start release {} first", from + 1));
    }
    let c = Catalog::open(r)?;
    let brought = bring(&c, seed, ms)?;
    if from == to {
        return match brought.plan.is_empty() {
            true => Ok(Due::Nothing),
            false => Err(format!("{OTHER_BUILD}: the store was made by another build of release {to}: {}", brought.plan.join("; "))),
        };
    }
    let entry = entry(Some(point.change), c.root, brought.release, Body::Finalize { from, to }, brought.rows);
    Ok(Due::Finalize { entry: Box::new(entry), plan: brought.plan })
}

struct Brought {
    release: Id,
    rows: Vec<RowOp>,
    plan: Vec<String>,
}

/// The rows that take the store's kinds and declarations to the seed's.
fn bring(c: &Catalog<'_>, seed: &Seed, ms: i64) -> Result<Brought, String> {
    let ak = c.kind_row(c.root, "actor")?.ok_or("there is no actor kind")?;
    let release = c.find(c.root, ak.id, "release")?.ok_or("there is no release actor")?.id;
    let mut ids = Fresh { ms };
    let mut out = Brought { release, rows: Vec::new(), plan: Vec::new() };
    let mut bad: Vec<String> = Vec::new();

    let kk = c.get(c.kind_kind)?.ok_or("the kind that describes kinds is missing")?;
    let mut kk_rev = kk.rev;
    let row = update(&kk, kk.rev, release, &kind_kind().to_fields());
    if !row.set.is_empty() {
        out.plan.push("the kind that describes kinds changes".into());
        kk_rev = row.rev;
        out.rows.push(row);
    }
    let stored = listed(c, c.root, c.kind_kind)?;
    let tenants = below(c, c.root)?;
    // Each seed kind's identity and revision once the entry is applied.
    let mut kinds: HashMap<&str, (Id, u64)> = HashMap::new();
    for k in &seed.kinds {
        let row = stored.iter().find(|r| r.name == k.name);
        let wrote = match row {
            Some(row) => last_by(c, row, release)?,
            None => None,
        };
        match (row, wrote) {
            (Some(row), Some(wrote)) => match carry(&k.def, &wrote, &*c.def(row)?) {
                Ok(None) => {
                    kinds.insert(&k.name, (row.id, row.rev));
                }
                Ok(Some(def)) => {
                    out.plan.push(format!("kind {} changes: {}", k.name, difference(&*c.def(row)?, &def)));
                    let row = update(row, kk_rev, release, &def.to_fields());
                    kinds.insert(&k.name, (row.id, row.rev));
                    out.rows.push(row);
                }
                Err(bads) => bad.extend(bads.iter().map(|b| format!("{}: kind {}, {}: {}", b.code, k.name, b.field.as_deref().unwrap_or("its shape"), b.msg))),
            },
            // The release never wrote it: a person declared a kind of this name, here or below.
            (Some(_), None) => bad.push(format!("{}: the root declared a kind {} of its own", codes::KIND_TAKEN, k.name)),
            (None, _) => {
                for t in &tenants {
                    if c.find(*t, c.kind_kind, &k.name)?.is_some() {
                        bad.push(format!("{}: tenant {} declared a kind {} of its own", codes::KIND_TAKEN, c.tenant_path(*t)?, k.name));
                    }
                }
                let id = ids.fresh();
                out.plan.push(format!("kind {} is new", k.name));
                out.rows.push(insert(id, c.root, (c.kind_kind, kk_rev), Class::Declared, &k.name, release, k.def.to_fields()));
                kinds.insert(&k.name, (id, 1));
            }
        }
    }
    for row in stored.iter().filter(|r| r.id != c.kind_kind && seed.kind(&r.name).is_none()) {
        if last_by(c, row, release)?.is_some() {
            bad.push(format!("{}: kind {}: a release does not remove a kind", codes::KIND_REMOVED, row.name));
        }
    }
    if bad.is_empty() {
        controllers(c, seed, &kinds, &tenants, &mut ids, &mut out, &mut bad)?;
    }
    if bad.is_empty() { Ok(out) } else { Err(bad.join("; ")) }
}

/// The declarations a release brings: its own, each with an actor, and the end of one it no
/// longer has.
fn controllers(
    c: &Catalog<'_>,
    seed: &Seed,
    kinds: &HashMap<&str, (Id, u64)>,
    tenants: &[Id],
    ids: &mut Fresh,
    out: &mut Brought,
    bad: &mut Vec<String>,
) -> Result<(), String> {
    let held = match c.kind_row(c.root, CONTROLLER)? {
        Some(k) => listed(c, c.root, k.id)?,
        None => Vec::new(),
    };
    for ctl in &seed.controllers {
        let def = seed_def(seed, CONTROLLER)?;
        let (name, want) = (&ctl.declaration.name, &ctl.fields);
        let Some(row) = held.iter().find(|r| r.name == *name) else {
            out.plan.push(format!("controller {name} is new"));
            out.rows.push(insert(ids.fresh(), c.root, kinds[CONTROLLER], Class::Declared, name, out.release, want.clone()));
            let name = actor_name(name);
            if c.find(c.root, kinds["actor"].0, &name)?.is_none() {
                out.rows.push(insert(ids.fresh(), c.root, kinds["actor"], Class::Declared, &name, out.release, actor_fields(seed_def(seed, "actor")?, &name, "controller")));
            }
            continue;
        };
        // A field a later kind added reads its default, so it is compared as it reads.
        let reads = |f: &Fields| def.fields.iter().map(|s| def.read(s, f.get(&s.id))).collect::<Vec<_>>();
        if reads(&row.fields) == reads(want) {
            continue;
        }
        let (_, had) = c.kind_of(row)?;
        let mut gone = Declaration::of(name, &had, &row.fields)?.writes;
        gone.retain(|w| !ctl.declaration.writes.contains(w));
        left(c, name, &gone, tenants, bad)?;
        out.plan.push(format!("the declaration of controller {name} changes"));
        out.rows.push(update(row, kinds[CONTROLLER].1, out.release, want));
    }
    for row in held.iter().filter(|r| !seed.controllers.iter().any(|s| s.declaration.name == r.name)) {
        let (_, def) = c.kind_of(row)?;
        left(c, &row.name, &Declaration::of(&row.name, &def, &row.fields)?.writes, tenants, bad)?;
        out.plan.push(format!("controller {} is gone", row.name));
        out.rows.push(RowOp { op: Op::Tombstone, set: Fields::new(), old: Fields::new(), ..update(row, row.kind_rev, out.release, &Fields::new()) });
    }
    Ok(())
}

/// Refuses a declaration that stops writing a kind while rows of it the controller wrote are
/// live: no other controller may change or end them.
fn left(c: &Catalog<'_>, name: &str, gone: &[String], tenants: &[Id], bad: &mut Vec<String>) -> Result<(), String> {
    let ak = c.kind_row(c.root, "actor")?.ok_or("there is no actor kind")?;
    let Some(actor) = c.find(c.root, ak.id, &actor_name(name))? else { return Ok(()) };
    for kind in gone {
        let Some(k) = c.kind_row(c.root, kind)? else { continue };
        for t in std::iter::once(&c.root).chain(tenants) {
            if listed(c, *t, k.id)?.iter().any(|r| r.writer == actor.id) {
                bad.push(format!("{LEFT_ROWS}: controller {name} no longer writes {kind}, and rows of it that it wrote are there, which no controller could end"));
                break;
            }
        }
    }
    Ok(())
}

/// The definition a release last wrote of a kind object, if one did.
fn last_by(c: &Catalog<'_>, row: &Row, release: Id) -> Result<Option<std::rc::Rc<KindDef>>, String> {
    let mut after = None;
    loop {
        let p = c.reader().history(row.id, Page { after: after.take(), limit: 0 }).map_err(|e| format!("the store's read failed: {e:?}"))?;
        if let Some(r) = p.items.iter().find(|r| r.writer == release && r.state == State::Live) {
            return c.def(r).map(Some);
        }
        match p.next {
            Some(n) => after = Some(n),
            None => return Ok(None),
        }
    }
}

/// What a kind's change is, for the plan: the fields new to it and those that differ.
fn difference(old: &KindDef, new: &KindDef) -> String {
    let mut parts = Vec::new();
    for f in &new.fields {
        match old.by_id(f.id) {
            None => parts.push(format!("field {} is new", f.name)),
            Some(o) if o.default != f.default => {
                let shown = |s: &ng_kinds::SubField| s.default.as_ref().map_or("none".into(), |d| display(&s.ty, d).to_string());
                parts.push(format!("the default of {} changes from {} to {}, and objects keep their values", f.name, shown(o), shown(f)));
            }
            Some(o) if o != f => parts.push(format!("field {} widens", f.name)),
            Some(_) => {}
        }
    }
    if parts.is_empty() { "its diagnoses".into() } else { parts.join(", ") }
}
