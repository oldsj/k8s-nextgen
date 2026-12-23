//! Enrolment: the actors and grants the credential file describes, written in the root by the
//! release's actor, the only writer of either (a person's put of one is refused, P0402).
//!
//! - Each line's actor is an actor object whose identity is the line's actor identity, named
//!   by the person, of type person. A person with several lines is one actor.
//! - Each unexpired line is a grant on its tenant, named by `grant_name`, holding the actor's
//!   identity, the tenant's identity and the role. A line whose tenant does not exist yet waits,
//!   and is tried again once the store has moved.
//! - A line is bound to the tenant its path named when it was first enrolled: the actor's
//!   `lines` maps the line's key to that tenant's identity, and a token reaches only the tenant
//!   its line is bound to (`ng-authz`). A line whose tenant is gone is dead, even when a new
//!   tenant has its path: it gets no grant, and enrolment says so each time it runs.
//! - An expired line keeps its actor and loses its grant; a person whose every own line is gone
//!   is retired, grants first. A person added again later is a new actor and inherits nothing.
//! - A line with an agent makes an actor of its own, of type agent, named `agent-<identity>`,
//!   shown as "PERSON via AGENT", with `for` holding the person's identity. The line's binding
//!   and grant are the agent's; a request holds the lower of them and the person's own
//!   (`ng-authz`). An agent ends with its person: its line gives nothing once the person has no
//!   line of their own, also when one of the same name is added again, and enrolment says so.
//!
//! Retirements are written in one entry and the rest in the next, so a person removed and
//! added again under one name is never two live actors of one name in one entry.

use crate::Fresh;
use crate::eval::listed;
use ng_authz::{Catalog, Line, grant_name, id_text, parse_id};
use ng_kinds::{Value, decode, encode, insert_fields};
use ng_model::{Body, Fields, Gen, Id, Op, Proposal, Row, RowOp, State};
use std::collections::{BTreeMap, BTreeSet};

fn text(def: &ng_kinds::KindDef, row: &Row, name: &str) -> Option<String> {
    let f = def.field(name)?;
    match decode(row.fields.get(&f.id)?).ok()? {
        Value::Str(s) => Some(s),
        Value::Absent | Value::Int(_) | Value::Bool(_) | Value::List(_) | Value::Map(_) | Value::Record(_) => None,
    }
}

/// An actor's `lines`: each enrolled line's key, as text, and the tenant it is bound to.
fn bindings(def: &ng_kinds::KindDef, row: &Row) -> BTreeMap<String, Value> {
    let Some(f) = def.field("lines") else { return BTreeMap::new() };
    match row.fields.get(&f.id).map(decode) {
        Some(Ok(Value::Map(m))) => m,
        Some(Ok(Value::Absent | Value::Int(_) | Value::Bool(_) | Value::Str(_) | Value::List(_) | Value::Record(_))) | Some(Err(_)) | None => {
            BTreeMap::new()
        }
    }
}

fn bound_to(lines: &BTreeMap<String, Value>, key: &str) -> Option<Id> {
    match lines.get(key) {
        Some(Value::Str(t)) => parse_id(t),
        Some(Value::Absent | Value::Int(_) | Value::Bool(_) | Value::List(_) | Value::Map(_) | Value::Record(_)) | None => None,
    }
}

/// The end of an object nothing refers to.
pub(crate) fn tombstone(row: &Row, writer: Id) -> RowOp {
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
        writer,
        target: None,
        set: Fields::new(),
        old: Fields::new(),
    }
}

/// What one enrolment pass finds: the next entry the lines call for at this read point, if
/// any; whether a line waits for its tenant; and what enrolment says of lines it cannot enrol.
pub(crate) struct Next {
    pub proposal: Option<Proposal>,
    pub waiting: bool,
    pub notes: Vec<String>,
}

/// The next enrolment entry the lines call for at this read point.
pub(crate) fn next(c: &Catalog<'_>, lines: &[Line], ms: i64) -> Result<Next, String> {
    let ak = c.find(c.root, c.kind_kind, "actor")?.ok_or("there is no actor kind")?;
    let gk = c.find(c.root, c.kind_kind, "grant")?.ok_or("there is no grant kind")?;
    let (adef, gdef) = (c.def(&ak)?, c.def(&gk)?);
    let release = c.find(c.root, ak.id, "release")?.ok_or("there is no release actor")?.id;

    let mut notes = Vec::new();
    // The persons who have a line of their own, and each actor the lines name: its name, what it
    // shows, its type and whom it acts for.
    let persons: BTreeSet<Id> = lines.iter().filter(|l| l.agent.is_none()).map(|l| l.actor).collect();
    let mut wanted: BTreeMap<Id, (String, String, &'static str, Option<Id>)> = BTreeMap::new();
    for l in lines {
        match &l.agent {
            None => wanted.insert(l.actor, (l.person.clone(), l.person.clone(), "person", None)),
            Some(a) if persons.contains(&l.actor) => {
                wanted.insert(a.actor, (format!("agent-{}", id_text(a.actor)), format!("{} via {}", l.person, a.name), "agent", Some(l.actor)))
            }
            Some(a) => {
                notes.push(format!(
                    "enrolment: the line of agent {} for {} on {} is dead: the person it acts for has no line of their own",
                    a.name, l.person, l.tenant
                ));
                None
            }
        };
    }
    let actors: Vec<Row> =
        listed(c, c.root, ak.id)?.into_iter().filter(|a| matches!(text(&adef, a, "type").as_deref(), Some("person" | "agent"))).collect();
    let held: BTreeMap<Id, BTreeMap<String, Value>> = actors.iter().map(|a| (a.id, bindings(&adef, a))).collect();
    let mut waiting = false;
    let mut desired: BTreeMap<String, (Id, Id, &'static str)> = BTreeMap::new();
    // Bindings to write: an actor's new line keys and the tenants they are bound to.
    let mut binds: BTreeMap<Id, BTreeMap<String, Value>> = BTreeMap::new();
    for l in lines.iter().filter(|l| !l.expired && persons.contains(&l.actor)) {
        let key = id_text(l.key);
        // The actor the line's role is granted to: its agent, if it has one.
        let grantee = l.agent.as_ref().map_or(l.actor, |a| a.actor);
        let bound = held.get(&grantee).and_then(|m| bound_to(m, &key));
        match (bound, c.tenant_id(&l.tenant)?) {
            (Some(b), Some(t)) if b == t => {
                desired.insert(grant_name(l.role, grantee, t), (grantee, t, l.role.name()));
            }
            (Some(b), Some(_) | None) => notes.push(format!(
                "enrolment: the {} line of {} for {} was enrolled on tenant {}, which is gone; the line is dead and gets no grant",
                l.role.name(),
                l.person,
                l.tenant,
                id_text(b)
            )),
            (None, Some(t)) => {
                desired.insert(grant_name(l.role, grantee, t), (grantee, t, l.role.name()));
                binds.entry(grantee).or_default().insert(key, Value::Str(id_text(t)));
            }
            (None, None) => waiting = true,
        }
    }
    let grants = listed(c, c.root, gk.id)?;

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
        base: Some(c.reader().point().change),
        generation: Gen(1),
        tenant: c.root,
        actor: release,
        body: Body::Decision { id: crate::Ids::fresh(ids), target: None, reason: "enrol".into(), read_at: c.reader().point().index, reads: Vec::new(), declared: 0 },
        request: None,
        rows,
        refs: Vec::new(),
    };
    if !rows.is_empty() {
        return Ok(Next { proposal: Some(entry(rows, &mut ids)), waiting, notes });
    }

    let lines_field = adef.field("lines").ok_or("the actor kind has no field lines")?.id;
    for a in &actors {
        let Some(new) = binds.get(&a.id) else { continue };
        let mut merged = held.get(&a.id).cloned().unwrap_or_default();
        merged.extend(new.clone());
        let mut set = Fields::new();
        set.insert(lines_field, encode(&Value::Map(merged)));
        let mut old = Fields::new();
        if let Some(raw) = a.fields.get(&lines_field) {
            old.insert(lines_field, raw.clone());
        }
        rows.push(RowOp {
            op: Op::Update,
            id: a.id,
            tenant: a.tenant,
            kind: a.kind,
            kind_rev: a.kind_rev,
            class: a.class,
            name: a.name.clone(),
            rev: a.rev + 1,
            prev: a.rev,
            writer: release,
            target: None,
            set,
            old,
        });
    }
    let live: BTreeSet<Id> = actors.iter().map(|a| a.id).collect();
    for (id, (name, display, ty, of)) in &wanted {
        if live.contains(id) {
            continue;
        }
        if c.get(*id)?.is_some() {
            // An identity once retired is not used again: the line names an actor that is gone.
            notes.push(format!("enrolment: actor {} of {display} was retired; its line is not enrolled", id_text(*id)));
            continue;
        }
        let new = Value::Map(binds.get(id).cloned().unwrap_or_default());
        let mut values = vec![("display", Value::Str(display.clone())), ("type", Value::Str((*ty).into())), ("lines", new)];
        if let Some(p) = of {
            values.push(("for", Value::Str(id_text(*p))));
        }
        let set = insert_fields(&adef, &values);
        rows.push(RowOp {
            op: Op::Insert,
            id: *id,
            tenant: c.root,
            kind: ak.id,
            kind_rev: ak.rev,
            class: adef.class,
            name: name.clone(),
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
        let set = insert_fields(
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
        return Ok(Next { proposal: None, waiting, notes });
    }
    Ok(Next { proposal: Some(entry(rows, &mut ids)), waiting, notes })
}
