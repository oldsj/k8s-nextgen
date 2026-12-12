//! Enrolment: the actors and grants the credential file describes, written in the root by the
//! release's actor, the only writer of either (a person's put of one is refused, P0402).
//!
//! - Each line's actor is an actor object whose identity is the line's actor identity, named
//!   by the person, of type person. A person with several lines is one actor.
//! - Each unexpired line is a grant on its tenant, named by `grant_name`, holding the actor's
//!   identity, the tenant's identity and the role. A line whose tenant does not exist yet waits,
//!   and is tried again once the store has moved.
//! - An expired line keeps its actor and loses its grant; a person whose every line is gone is
//!   retired, grants first. A person added again later is a new actor and inherits nothing.
//!
//! Retirements are written in one entry and the rest in the next, so a person removed and
//! added again under one name is never two live actors of one name in one entry.

use crate::{Fresh, field_values};
use ng_authz::{Catalog, Line, grant_name, id_text};
use ng_kinds::{Value, decode};
use ng_model::{Body, Fields, Gen, Id, Op, Page, Proposal, Row, RowOp, State};
use std::collections::{BTreeMap, BTreeSet};

fn all(c: &Catalog<'_>, tenant: Id, kind: Id) -> Result<Vec<Row>, String> {
    let mut out = Vec::new();
    let mut after = None;
    loop {
        let p = c.r.list(tenant, kind, Page { after: after.take(), limit: 0 }).map_err(|e| format!("the store's read failed: {e:?}"))?;
        out.extend(p.items.into_iter().filter(|r| r.state == State::Live));
        match p.next {
            Some(n) => after = Some(n),
            None => return Ok(out),
        }
    }
}

fn text(def: &ng_kinds::KindDef, row: &Row, name: &str) -> Option<String> {
    let f = def.field(name)?;
    match decode(row.fields.get(&f.id)?).ok()? {
        Value::Str(s) => Some(s),
        Value::Absent | Value::Int(_) | Value::Bool(_) | Value::List(_) | Value::Map(_) | Value::Record(_) => None,
    }
}

fn tombstone(row: &Row, release: Id) -> RowOp {
    RowOp {
        op: Op::Tombstone,
        id: row.id,
        tenant: row.tenant,
        kind: row.kind,
        kind_rev: row.kind_rev,
        class: row.class,
        name: row.name.clone(),
        rev: row.rev + 1,
        prev: row.rev,
        writer: release,
        target: None,
        set: Fields::new(),
        old: Fields::new(),
    }
}

/// The next enrolment entry the lines call for at this read point, if any, and whether a line
/// waits for its tenant.
pub(crate) fn next(c: &Catalog<'_>, lines: &[Line], ms: i64) -> Result<(Option<Proposal>, bool), String> {
    let ak = c.find(c.root, c.kind_kind, "actor")?.ok_or("there is no actor kind")?;
    let gk = c.find(c.root, c.kind_kind, "grant")?.ok_or("there is no grant kind")?;
    let (adef, gdef) = (c.def(&ak)?, c.def(&gk)?);
    let release = c.find(c.root, ak.id, "release")?.ok_or("there is no release actor")?.id;

    let wanted: BTreeMap<Id, String> = lines.iter().map(|l| (l.actor, l.person.clone())).collect();
    let actors: Vec<Row> = all(c, c.root, ak.id)?.into_iter().filter(|a| text(&adef, a, "type").as_deref() == Some("person")).collect();
    let mut waiting = false;
    let mut desired: BTreeMap<String, (Id, Id, &'static str)> = BTreeMap::new();
    for l in lines.iter().filter(|l| !l.expired) {
        match c.tenant_id(&l.tenant)? {
            Some(t) => {
                desired.insert(grant_name(l.role, l.actor, t), (l.actor, t, l.role.name()));
            }
            None => waiting = true,
        }
    }
    let grants = all(c, c.root, gk.id)?;

    // Retirements first: grants no line calls for, then actors no line names.
    let mut rows = Vec::new();
    for g in &grants {
        if !desired.contains_key(&g.name) {
            rows.push(tombstone(g, release));
        }
    }
    for a in &actors {
        if !wanted.contains_key(&a.id) {
            rows.push(tombstone(a, release));
        }
    }
    let mut ids = Fresh { ms };
    let entry = |rows: Vec<RowOp>, ids: &mut Fresh| Proposal {
        base: Some(c.r.point().change),
        generation: Gen(1),
        tenant: c.root,
        actor: release,
        body: Body::Decision { id: crate::Ids::fresh(ids), target: None, reason: "enrol".into(), read_at: c.r.point().index },
        request: None,
        rows,
        refs: Vec::new(),
        resolves: Vec::new(),
    };
    if !rows.is_empty() {
        return Ok((Some(entry(rows, &mut ids)), waiting));
    }

    let live: BTreeSet<Id> = actors.iter().map(|a| a.id).collect();
    for (id, person) in &wanted {
        if live.contains(id) {
            continue;
        }
        if c.get(*id)?.is_some() {
            // An identity once retired is not used again: the line names an actor that is gone.
            eprintln!("enrolment: actor {} of {person} was retired; its line is not enrolled", id_text(*id));
            continue;
        }
        let set = field_values(&adef, &[("display", Value::Str(person.clone())), ("type", Value::Str("person".into()))]);
        rows.push(RowOp {
            op: Op::Insert,
            id: *id,
            tenant: c.root,
            kind: ak.id,
            kind_rev: ak.rev,
            class: adef.class,
            name: person.clone(),
            rev: 1,
            prev: 0,
            writer: release,
            target: None,
            set,
            old: Fields::new(),
        });
    }
    let have: BTreeSet<&str> = grants.iter().map(|g| g.name.as_str()).collect();
    for (name, (actor, tenant, role)) in &desired {
        if have.contains(name.as_str()) || c.get(*actor)?.is_some_and(|a| a.state != State::Live) {
            continue;
        }
        let set = field_values(
            &gdef,
            &[("actor", Value::Str(id_text(*actor))), ("tenant", Value::Str(id_text(*tenant))), ("role", Value::Str((*role).into()))],
        );
        rows.push(RowOp {
            op: Op::Insert,
            id: crate::Ids::fresh(&mut ids),
            tenant: c.root,
            kind: gk.id,
            kind_rev: gk.rev,
            class: gdef.class,
            name: name.clone(),
            rev: 1,
            prev: 0,
            writer: release,
            target: None,
            set,
            old: Fields::new(),
        });
    }
    if rows.is_empty() {
        return Ok((None, waiting));
    }
    Ok((Some(entry(rows, &mut ids)), waiting))
}
