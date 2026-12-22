//! Admission: one function from a read view and a changeset to either what the changeset
//! would write or its rejections. Plan calls it and writes nothing; apply calls it and commits.
//! Every check here reads fields by name from kinds that are data, so most of it is dynamic
//! checking that would look the same in Go.

use crate::authz::{self, Actor};
use crate::kinds::{self, FieldId, Kind, RefUse, Value};
use crate::seed::MUST_RESOLVE;
use crate::store::{ChangesetRow, Entry, Id, ReplyObject, RequestRow, RefRow, Row, Snapshot, Write};
use serde::{Deserialize, Serialize};
use serde_json::{Value as Json, json};
use sha2::{Digest, Sha256};
use std::collections::{BTreeMap, BTreeSet};
use std::sync::Arc;
use uuid::Uuid;

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Request {
    pub tenant: String,
    #[serde(default)]
    pub request_id: Option<Uuid>,
    pub changeset: ChangesetIn,
}

#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub struct ChangesetIn {
    pub changes: Vec<ChangeIn>,
}

/// One change. A key this struct does not name, such as a change's own "tenant", refuses the
/// request: a changeset writes the request's tenant only (conformance case 12).
#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub struct ChangeIn {
    pub op: Op,
    pub kind: String,
    pub name: String,
    #[serde(default)]
    pub fields: BTreeMap<String, Json>,
}

#[derive(Deserialize, Serialize, Clone, Copy, PartialEq, Eq, Debug)]
#[serde(rename_all = "lowercase")]
pub enum Op {
    Put,
    Delete,
}

#[derive(Serialize, Debug)]
pub struct Rejection {
    pub code: &'static str,
    pub object: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub field: Option<String>,
    pub message: String,
}

fn reject(code: &'static str, object: &str, field: Option<String>, message: String) -> Rejection {
    Rejection { code, object: object.to_owned(), field, message }
}

pub const P_TWICE: &str = "P0201";
pub const P_NO_KIND: &str = "P0202";
pub const P_DELETE_MISSING: &str = "P0205";
pub const P_DEPENDED: &str = "P0301";
pub const P_REQUEST_REUSED: &str = "P0701";

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum PlanOp {
    Insert,
    Update,
    Retire,
}

/// What one change would write.
pub struct Planned {
    pub op: PlanOp,
    pub kind: String,
    pub name: String,
    pub id: Id,
    pub prev: Option<Arc<Row>>,
    pub fields: BTreeMap<FieldId, Value>,
    pub refs: Vec<RefRow>,
    pub defaulted: BTreeSet<FieldId>,
}

/// What a changeset would write, whole.
pub struct Admitted {
    pub tenant: Id,
    pub objects: Vec<Planned>,
    /// Waiting references this changeset resolves: holder, field, position, target.
    pub resolves: Vec<(Id, String, usize, Id)>,
    pub diff_hash: String,
    pub changes: usize,
}

fn ref_at(field: &str, pos: usize) -> String {
    match field.split_once('.') {
        Some((f, sub)) => format!("{f}[{pos}].{sub}"),
        None => format!("{field}[{pos}]"),
    }
}

/// Checks one object's fields against its kind and fills defaults: every field of the kind
/// gets its value, its default or absent.
fn validate(kind: &Kind, name: &str, given: &BTreeMap<String, Json>, rej: &mut Vec<Rejection>) -> (BTreeMap<FieldId, Value>, BTreeSet<FieldId>) {
    let mut out = BTreeMap::new();
    let mut defaulted = BTreeSet::new();
    for f in &kind.fields {
        match given.get(&f.name) {
            None | Some(Json::Null) if f.required => {
                rej.push(reject(kinds::P_REQUIRED, name, Some(f.name.clone()), format!("the field {:?} is required", f.name)));
            }
            None | Some(Json::Null) => {
                match &f.default {
                    Some(d) => {
                        out.insert(f.id, d.clone());
                        defaulted.insert(f.id);
                    }
                    None => {
                        out.insert(f.id, Value::Absent);
                    }
                }
            }
            Some(raw) => match kinds::convert(&f.ty, raw) {
                Ok(v) => {
                    out.insert(f.id, v);
                }
                Err(b) => rej.push(reject(b.code, name, Some(f.name.clone()), format!("the field {:?} {}", f.name, b.msg))),
            },
        }
    }
    for k in given.keys().filter(|k| kind.field(k).is_none()) {
        rej.push(reject(kinds::P_UNKNOWN, name, Some(k.clone()), format!("the kind {} has no field {k:?}", kind.name)));
    }
    (out, defaulted)
}

pub fn admit(view: &Snapshot, kinds: &BTreeMap<String, Kind>, actor: &Actor, tenant: Id, cs: &ChangesetIn) -> Result<Admitted, Vec<Rejection>> {
    let mut rej = Vec::new();

    // One object named twice is refused before anything else is read.
    let mut seen: BTreeMap<(&str, &str), usize> = BTreeMap::new();
    for (i, c) in cs.changes.iter().enumerate() {
        if let Some(j) = seen.insert((&c.kind, &c.name), i) {
            rej.push(reject(P_TWICE, &c.name, None, format!("named twice in one changeset (changes {} and {})", j + 1, i + 1)));
        }
    }
    if !rej.is_empty() {
        return Err(rej);
    }

    let mut planned: Vec<Planned> = Vec::new();
    for c in &cs.changes {
        let Some(kind) = kinds.get(&c.kind) else {
            rej.push(reject(P_NO_KIND, &c.name, None, format!("there is no kind {}", c.kind)));
            continue;
        };
        if !kinds::valid_name(&c.name) {
            rej.push(reject(kinds::P_NAME, &c.name, None, format!("{:?} is not a valid name", c.name)));
            continue;
        }
        let existing = view.find(tenant, &c.kind, &c.name).cloned();
        match c.op {
            Op::Put => {
                let (fields, defaulted) = validate(kind, &c.name, &c.fields, &mut rej);
                let (op, id) = match &existing {
                    Some(row) if row.fields == fields => continue, // unchanged: writes nothing
                    Some(row) => (PlanOp::Update, row.id),
                    None => (PlanOp::Insert, Uuid::now_v7()),
                };
                planned.push(Planned { op, kind: c.kind.clone(), name: c.name.clone(), id, prev: existing, fields, refs: vec![], defaulted });
            }
            Op::Delete => match existing {
                Some(row) => planned.push(Planned {
                    op: PlanOp::Retire,
                    kind: c.kind.clone(),
                    name: c.name.clone(),
                    id: row.id,
                    prev: Some(row),
                    fields: BTreeMap::new(),
                    refs: vec![],
                    defaulted: BTreeSet::new(),
                }),
                None => rej.push(reject(P_DELETE_MISSING, &c.name, None, format!("there is no live {} {} to delete", c.kind, c.name))),
            },
        }
    }
    if !rej.is_empty() {
        return Err(rej);
    }

    // References: resolve each against this changeset first, then the store. A target this
    // changeset retires does not resolve.
    let resolve = |kind: &str, name: &str, scope: Id| -> Option<Id> {
        if scope == tenant
            && let Some(p) = planned.iter().find(|p| p.kind == kind && p.name == name)
        {
            return (p.op != PlanOp::Retire).then_some(p.id);
        }
        view.find(scope, kind, name).map(|r| r.id)
    };
    let mut refs_of: Vec<Vec<RefRow>> = Vec::with_capacity(planned.len());
    for p in &planned {
        let kind = &kinds[&p.kind];
        let mut uses: Vec<RefUse> = Vec::new();
        for f in &kind.fields {
            if let Some(v) = p.fields.get(&f.id) {
                kinds::refs(&f.name, &f.ty, v, 0, &mut uses);
            }
        }
        let mut rows = Vec::with_capacity(uses.len());
        for u in uses {
            let scope = if kinds.get(&u.kind).is_some_and(|k| k.root_only) { view.root() } else { tenant };
            let target = resolve(&u.kind, &u.name, scope);
            if target.is_none()
                && let Some((_, _, code)) = MUST_RESOLVE.iter().find(|(k, f, _)| *k == p.kind && *f == u.field)
            {
                let path = view.tenant_path(scope).unwrap_or("?");
                rej.push(reject(code, &p.name, Some(ref_at(&u.field, u.pos)), format!("there is no {} {} in tenant {path}", u.kind, u.name)));
            }
            rows.push(RefRow { field: u.field, pos: u.pos, kind: u.kind, name: u.name, scope, target });
        }
        refs_of.push(rows);
    }
    for (p, r) in planned.iter_mut().zip(refs_of) {
        p.refs = r;
    }

    // The reference rule (ADR 0008): a delete is refused while a live object outside this
    // changeset still depends on its target. One changeset writes one tenant, so a referrer in
    // another tenant always refuses it.
    let changed: BTreeSet<Id> = planned.iter().map(|p| p.id).collect();
    #[cfg(not(feature = "break-refcheck"))]
    for p in planned.iter().filter(|p| p.op == PlanOp::Retire) {
        for holder in view.all().filter(|r| !changed.contains(&r.id)) {
            for rr in holder.refs.iter().filter(|rr| rr.target == Some(p.id)) {
                // Name the referrer only to a caller who may read its tenant.
                let who = match authz::may_read_id(actor, view, holder.tenant) {
                    Some(proof) => match view.describe(&proof, holder.id) {
                        Some((k, n)) => format!("{k} {n} {}", holder.id),
                        None => "an object".to_owned(),
                    },
                    None => "an object in a tenant you may not read".to_owned(),
                };
                let fix = if holder.tenant == tenant { "change or delete it in the same changeset" } else { "it is in another tenant, so this changeset cannot change it" };
                rej.push(reject(P_DEPENDED, &p.name, None, format!("{who} depends on it through {}; {fix}", ref_at(&rr.field, rr.pos))));
            }
        }
    }
    #[cfg(feature = "break-refcheck")]
    let _ = actor;
    if !rej.is_empty() {
        return Err(rej);
    }

    // Waiting references elsewhere that an object this changeset makes resolves. No index by
    // target name: a full scan.
    let mut resolves = Vec::new();
    for p in planned.iter().filter(|p| p.op == PlanOp::Insert) {
        for holder in view.all().filter(|r| !changed.contains(&r.id)) {
            for rr in holder.refs.iter().filter(|rr| rr.target.is_none() && rr.scope == tenant && rr.kind == p.kind && rr.name == p.name) {
                resolves.push((holder.id, rr.field.clone(), rr.pos, p.id));
            }
        }
    }

    let diff_hash = hash(&canonical(view, kinds, tenant, &planned, &resolves));
    Ok(Admitted { tenant, objects: planned, resolves, diff_hash, changes: cs.changes.len() })
}

/// The diff a person approves, in a canonical form: what the plan and the apply both hash.
fn canonical(view: &Snapshot, kinds: &BTreeMap<String, Kind>, tenant: Id, planned: &[Planned], resolves: &[(Id, String, usize, Id)]) -> Json {
    let objects: Vec<Json> = planned
        .iter()
        .map(|p| {
            let kind = &kinds[&p.kind];
            let mut fields = serde_json::Map::new();
            for f in &kind.fields {
                let new = p.fields.get(&f.id);
                let old = p.prev.as_ref().and_then(|r| r.fields.get(&f.id));
                if p.op != PlanOp::Retire && new != old {
                    let mut d = serde_json::Map::new();
                    if let Some(o) = old {
                        d.insert("old".into(), kinds::canonical(o));
                    }
                    d.insert("new".into(), new.map(kinds::canonical).unwrap_or(Json::Null));
                    fields.insert(f.id.to_string(), Json::Object(d));
                }
            }
            let refs: Vec<Json> = p.refs.iter().map(|r| json!([r.field, r.pos, r.kind, r.name, r.target.map(|t| t.to_string())])).collect();
            json!({
                "op": format!("{:?}", p.op).to_lowercase(),
                "kind": p.kind, "name": p.name,
                "id": if p.op == PlanOp::Insert { "new".to_owned() } else { p.id.to_string() },
                "tenant": view.tenant_path(tenant), "fields": fields, "refs": refs,
            })
        })
        .collect();
    let resolves: Vec<Json> = resolves.iter().map(|(h, f, pos, _)| json!([h.to_string(), f, pos])).collect();
    json!({"objects": objects, "resolves": resolves})
}

fn hash(j: &Json) -> String {
    // serde_json's map keeps keys sorted, so the text is canonical.
    let digest = Sha256::digest(j.to_string().as_bytes());
    let hex: String = digest.iter().map(|b| format!("{b:02x}")).collect();
    format!("sha256:{hex}")
}

/// The hash a request ID is bound to: the tenant and the changeset as sent.
pub fn content_hash(req: &Request) -> String {
    hash(&json!({"tenant": req.tenant, "changeset": serde_json::to_value(&req.changeset).unwrap_or(Json::Null)}))
}

/// The plan's answer: what would be written, with defaults marked, or the rejections.
pub fn plan_reply(view: &Snapshot, kinds: &BTreeMap<String, Kind>, r: &Result<Admitted, Vec<Rejection>>) -> Json {
    let read_at = format!("1.{}", view.index);
    match r {
        Err(rej) => json!({"read_at": read_at, "objects": [], "references": [], "rejections": rej, "diff_hash": ""}),
        Ok(a) => {
            let objects: Vec<Json> = a
                .objects
                .iter()
                .map(|p| {
                    let kind = &kinds[&p.kind];
                    let mut fields = Vec::new();
                    for f in &kind.fields {
                        let new = p.fields.get(&f.id);
                        let old = p.prev.as_ref().and_then(|r| r.fields.get(&f.id));
                        match p.op {
                            PlanOp::Insert => {
                                let mut x = json!({"id": f.id, "name": f.name, "new": kinds::display(&f.ty, new.unwrap_or(&Value::Absent))});
                                if p.defaulted.contains(&f.id) {
                                    x["default"] = json!(true);
                                }
                                fields.push(x);
                            }
                            PlanOp::Update if new != old => fields.push(json!({"id": f.id, "name": f.name,
                                "old": kinds::display(&f.ty, old.unwrap_or(&Value::Absent)),
                                "new": kinds::display(&f.ty, new.unwrap_or(&Value::Absent))})),
                            PlanOp::Update | PlanOp::Retire => {}
                        }
                    }
                    let mut o = json!({"op": format!("{:?}", p.op).to_lowercase(), "kind": p.kind, "name": p.name, "fields": fields});
                    if p.op != PlanOp::Insert {
                        o["id"] = json!(p.id);
                    }
                    o
                })
                .collect();
            json!({"read_at": read_at, "objects": objects, "references": [], "rejections": [], "diff_hash": a.diff_hash})
        }
    }
}

/// The entry an admitted changeset commits as, at `index`, and the reply's objects.
pub fn entry(a: &Admitted, index: u64, writer: &str, request: Option<(Id, String)>, tenant_path: &str) -> (Entry, Vec<ReplyObject>) {
    let cs = Uuid::now_v7();
    let mut writes = Vec::new();
    let mut objects = Vec::new();
    let mut tenants = Vec::new();
    for p in &a.objects {
        let prev = p.prev.as_ref().map(|r| r.rev);
        let rev = prev.unwrap_or(0) + 1;
        match p.op {
            PlanOp::Retire => writes.push(Write::Retire { id: p.id, prev: prev.unwrap_or(0) }),
            PlanOp::Insert | PlanOp::Update => {
                let row = Row {
                    id: p.id,
                    tenant: a.tenant,
                    kind: p.kind.clone(),
                    name: p.name.clone(),
                    rev,
                    index,
                    changeset: cs,
                    writer: writer.to_owned(),
                    fields: p.fields.clone(),
                    refs: p.refs.clone(),
                };
                writes.push(Write::Put { row, prev });
                if p.kind == "tenant" && p.op == PlanOp::Insert {
                    tenants.push((p.id, format!("{tenant_path}/{}", p.name)));
                }
            }
        }
        let op = match p.op {
            PlanOp::Insert => "insert",
            PlanOp::Update => "update",
            PlanOp::Retire => "retired",
        };
        objects.push(ReplyObject { op, kind: p.kind.clone(), name: p.name.clone(), id: p.id, rev });
    }
    for (id, field, pos, target) in &a.resolves {
        writes.push(Write::Resolve { id: *id, field: field.clone(), pos: *pos, target: *target });
    }
    let changeset = ChangesetRow {
        id: cs,
        tenant: a.tenant,
        writer: writer.to_owned(),
        request_id: request.as_ref().map(|(id, _)| *id),
        diff_hash: a.diff_hash.clone(),
        changes: a.changes,
        outcomes: a.objects.len(),
        index,
    };
    let request = request.map(|(id, content)| RequestRow { id, content, changeset: cs, index, objects: objects.clone() });
    (Entry { index, writes, changeset, request, tenants }, objects)
}

pub fn apply_reply(changeset: Id, index: u64, objects: &[ReplyObject], replayed: bool) -> Json {
    let objs: Vec<Json> = objects
        .iter()
        .map(|o| json!({"op": o.op, "kind": o.kind, "name": o.name, "id": o.id, "rev": format!("1.{}", o.rev)}))
        .collect();
    let mut r = json!({"changeset": changeset, "index": format!("1.{index}"), "objects": objs, "outcomes": objects.len()});
    if replayed {
        r["replayed"] = json!(true);
    }
    r
}
