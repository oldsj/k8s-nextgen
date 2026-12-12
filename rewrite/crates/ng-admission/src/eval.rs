//! The evaluation of a changeset at one read point: each change checked against its kind, the
//! references it holds, what deleting depends on, and the row operations, reference sets and
//! resolves the store would apply. It writes nothing. A changeset with any rejection is not
//! proposed; every rejection is found, not only the first.

use crate::canon;
use ng_authz::{Catalog, id_text, rev_text};
use ng_kinds::{KIND_KIND, KindDef, Seed, Value, Writer, check_kind, codes, convert, display, encode, refs as ref_uses, valid_name};
use ng_model::{Class, FieldId, Fields, Hash, Id, Obligation, Op, Page, Ref, RefSet, Resolve, Row, RowOp, State};
use serde::Deserialize;
use serde_json::{Map, Value as Json, json};
use std::collections::{BTreeMap, HashMap, HashSet};
use std::rc::Rc;

/// One change as a person writes it.
#[derive(Clone, Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Change {
    pub op: String,
    pub kind: String,
    pub name: String,
    #[serde(default)]
    pub fields: Option<Map<String, Json>>,
}

#[derive(Clone, Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Changeset {
    pub changes: Vec<Change>,
}

/// One refusal of one object.
#[derive(Clone, Debug)]
pub(crate) struct Rejection {
    pub code: &'static str,
    pub object: String,
    pub kind: String,
    pub field: Option<String>,
    pub message: String,
}

impl Rejection {
    pub fn json(&self) -> Json {
        let mut m = Map::new();
        m.insert("code".into(), json!(self.code));
        m.insert("object".into(), json!(self.object));
        m.insert("kind".into(), json!(self.kind));
        if let Some(f) = &self.field {
            m.insert("field".into(), json!(f));
        }
        let at = match &self.field {
            Some(f) => format!("{} {}.{f}", self.kind, self.object),
            None => format!("{} {}", self.kind, self.object),
        };
        m.insert("message".into(), json!(format!("error[{}] {at}: {}", self.code, self.message)));
        Json::Object(m)
    }
}

/// A put's values: each field's value, and whether its default filled it.
type Values = BTreeMap<FieldId, (Value, bool)>;

enum Action {
    Insert { values: Values },
    Update { cur: Row, values: Values, old: BTreeMap<FieldId, Value>, changed: Vec<FieldId> },
    Unchanged,
    Delete { cur: Row },
}

impl Action {
    fn is_insert(&self) -> bool {
        match self {
            Action::Insert { .. } => true,
            Action::Update { .. } | Action::Unchanged | Action::Delete { .. } => false,
        }
    }

    fn is_delete(&self) -> bool {
        match self {
            Action::Delete { .. } => true,
            Action::Insert { .. } | Action::Update { .. } | Action::Unchanged => false,
        }
    }
}

struct Item {
    kind: String,
    krow: Row,
    def: Rc<KindDef>,
    name: String,
    id: Id,
    action: Action,
}

/// What a changeset would do.
pub(crate) struct Evaluation {
    pub rows: Vec<RowOp>,
    pub refs: Vec<RefSet>,
    pub resolves: Vec<Resolve>,
    pub rejections: Vec<Rejection>,
    /// The plan's objects, the apply reply's objects, and the plan's references.
    pub plan_objects: Vec<Json>,
    pub reply_objects: Vec<Json>,
    pub references: Vec<Json>,
    pub diff: Hash,
    pub changes: u32,
}

impl Evaluation {
    pub fn unchanged(&self) -> bool {
        self.rows.is_empty() && self.refs.is_empty() && self.resolves.is_empty()
    }
}

/// Fresh identities, drawn by the caller so that evaluation stays a function of its inputs.
pub(crate) trait Ids {
    fn fresh(&mut self) -> Id;
}

struct Ctx<'c, 'r> {
    c: &'c Catalog<'r>,
    seed: &'c Seed,
    tenant: Id,
    rejections: Vec<Rejection>,
}

impl Ctx<'_, '_> {
    fn reject(&mut self, code: &'static str, kind: &str, object: &str, field: Option<&str>, message: String) {
        self.rejections.push(Rejection { code, object: object.to_owned(), kind: kind.to_owned(), field: field.map(str::to_owned), message });
    }

    /// The tenants below a tenant, all the way down.
    fn below(&self, t: Id) -> Result<Vec<Id>, String> {
        let mut out = Vec::new();
        let mut todo = vec![t];
        while let Some(at) = todo.pop() {
            let mut after = None;
            loop {
                let p = self
                    .c
                    .r
                    .list(at, self.c.tenant_kind, Page { after: after.take(), limit: 0 })
                    .map_err(|e| format!("the store's read failed: {e:?}"))?;
                for row in p.items {
                    if row.id != self.c.root && row.state == State::Live {
                        out.push(row.id);
                        todo.push(row.id);
                    }
                }
                match p.next {
                    Some(n) => after = Some(n),
                    None => break,
                }
            }
        }
        Ok(out)
    }
}

/// A put's values in a kind: each field converted, a missing one taking its default; every
/// field that does not fit is rejected.
fn convert_fields(cx: &mut Ctx<'_, '_>, kind: &str, name: &str, def: &KindDef, authored: &Map<String, Json>) -> Option<Values> {
    let mut ok = true;
    for k in authored.keys() {
        if def.field(k).is_none() {
            cx.reject(codes::UNKNOWN, kind, name, Some(k), format!("the kind {kind} has no field {k:?}"));
            ok = false;
        }
    }
    let mut out = BTreeMap::new();
    for f in &def.fields {
        match authored.get(&f.name) {
            None | Some(Json::Null) => {
                if f.required {
                    cx.reject(codes::REQUIRED, kind, name, Some(&f.name), "the field is required".into());
                    ok = false;
                    continue;
                }
                match &f.default {
                    Some(d) => out.insert(f.id, (d.clone(), true)),
                    None => out.insert(f.id, (Value::Absent, false)),
                };
            }
            Some(x) => match convert(&f.ty, x) {
                Ok(v) => {
                    out.insert(f.id, (v, false));
                }
                Err(b) => {
                    cx.reject(b.code, kind, name, Some(&f.name), b.msg);
                    ok = false;
                }
            },
        }
    }
    ok.then_some(out)
}

fn class_text(c: Class) -> &'static str {
    match c {
        Class::Declared => "declared",
        Class::Decision => "decision",
    }
}

/// Evaluates a changeset in a tenant as an actor.
pub(crate) fn evaluate(c: &Catalog<'_>, seed: &Seed, tenant: Id, actor: Id, cs: &Changeset, ids: &mut dyn Ids) -> Result<Evaluation, String> {
    let mut cx = Ctx { c, seed, tenant, rejections: Vec::new() };
    let mut items: Vec<Item> = Vec::new();
    let mut seen: HashSet<(String, String)> = HashSet::new();
    for ch in &cs.changes {
        let (kind, name) = (ch.kind.as_str(), ch.name.as_str());
        if !seen.insert((ch.kind.clone(), ch.name.clone())) {
            cx.reject(codes::TWICE, kind, name, None, "the changeset names this object twice".into());
            continue;
        }
        if !valid_name(name) {
            cx.reject(codes::NAME, kind, name, None, "an object's name is lowercase letters, digits and hyphens, 1 to 63 bytes".into());
            continue;
        }
        let Some(krow) = c.kind_row(tenant, kind)? else {
            cx.reject("P0202", kind, name, None, format!("there is no kind {kind:?} in this tenant at the read point"));
            continue;
        };
        let def = c.def(&krow)?;
        if def.class == Class::Decision {
            cx.reject("P0206", kind, name, None, format!("{kind} is a {} kind: only its controller writes one", class_text(def.class)));
            continue;
        }
        if def.root_only && tenant != c.root {
            cx.reject("P0209", kind, name, None, format!("objects of the kind {kind} live only in the root tenant"));
            continue;
        }
        let cur = c.find(tenant, krow.id, name)?;
        match ch.op.as_str() {
            "delete" => {
                let Some(cur) = cur else {
                    cx.reject("P0205", kind, name, None, "there is no such object to delete".into());
                    continue;
                };
                if kind == KIND_KIND {
                    cx.reject(codes::KIND_DELETE, kind, name, None, "a kind is not deleted in this release".into());
                    continue;
                }
                items.push(Item { kind: kind.into(), krow, def, name: name.into(), id: cur.id, action: Action::Delete { cur } });
            }
            "put" => {
                let empty = Map::new();
                let authored = ch.fields.as_ref().unwrap_or(&empty);
                let values = if kind == KIND_KIND {
                    match kind_values(&mut cx, name, authored, cur.as_ref())? {
                        Some(v) => v,
                        None => continue,
                    }
                } else {
                    match convert_fields(&mut cx, kind, name, &def, authored) {
                        Some(v) => v,
                        None => continue,
                    }
                };
                let (id, action) = match cur {
                    None => (ids.fresh(), Action::Insert { values }),
                    Some(cur) => {
                        let old: BTreeMap<FieldId, Value> = Catalog::values(&def, &cur).into_iter().map(|(id, _, v)| (id, v)).collect();
                        let changed: Vec<FieldId> =
                            values.iter().filter(|(id, (v, _))| old.get(id).is_none_or(|o| o != v)).map(|(id, _)| *id).collect();
                        if changed.is_empty() {
                            (cur.id, Action::Unchanged)
                        } else {
                            (cur.id, Action::Update { cur, values, old, changed })
                        }
                    }
                };
                items.push(Item { kind: kind.into(), krow, def, name: name.into(), id, action });
            }
            other => cx.reject("P0203", kind, name, None, format!("op {other:?}: put or delete")),
        }
    }

    // References: each put's, resolved at the read point or to an object this changeset makes.
    let made: HashMap<(Id, Id, String), Id> = items
        .iter()
        .filter(|i| i.action.is_insert())
        .map(|i| ((tenant, i.krow.id, i.name.clone()), i.id))
        .collect();
    let deleted: HashSet<Id> = items.iter().filter(|i| i.action.is_delete()).map(|i| i.id).collect();
    let mut refsets: Vec<RefSet> = Vec::new();
    let mut references: Vec<Json> = Vec::new();
    for it in &items {
        let (values, existing) = match &it.action {
            Action::Insert { values } => (values, None),
            Action::Update { values, cur, .. } => (values, Some(cur)),
            Action::Unchanged | Action::Delete { .. } => continue,
        };
        let old_refs = match existing {
            Some(cur) => c.r.refs_from(cur.id).map_err(|e| format!("the store's read failed: {e:?}"))?,
            None => Vec::new(),
        };
        for f in &it.def.fields {
            let mut paths = Vec::new();
            ng_kinds::ref_paths(&f.ty, "", &mut paths);
            let Some(path) = paths.first() else { continue };
            let field_name = format!("{}{path}", f.name);
            let mut uses = Vec::new();
            if let Some((v, _)) = values.get(&f.id) {
                ref_uses(&f.ty, v, 0, &mut uses);
            }
            let mut list = Vec::new();
            let mut bad = false;
            for u in uses {
                let Some(tk) = c.kind_row(tenant, &u.kind)? else {
                    cx.reject("P0202", &it.kind, &it.name, Some(&f.name), format!("refers to the kind {:?}, which does not exist here", u.kind));
                    bad = true;
                    continue;
                };
                let scope = c.ref_scope(tenant, &tk)?;
                let target = match made.get(&(scope, tk.id, u.name.clone())) {
                    Some(id) => Some(*id),
                    None => c.find(scope, tk.id, &u.name)?.map(|r| r.id),
                };
                let state = match (target, made.contains_key(&(scope, tk.id, u.name.clone()))) {
                    (Some(_), true) => "new",
                    (Some(_), false) => "resolved",
                    (None, true | false) => "unresolved",
                };
                if target.is_none()
                    && let Some(rule) = seed.must_resolve.iter().find(|m| m.kind == it.kind && m.field == field_name)
                    && c.kind_row(c.root, &it.kind)?.is_some_and(|k| k.id == it.krow.id)
                {
                    let code = match rule.code.as_str() {
                        "P0501" => "P0501",
                        "P0502" => "P0502",
                        _ => "P0501",
                    };
                    cx.reject(code, &it.kind, &it.name, Some(&f.name), format!("refers to {} {:?}, which must exist when the object is written", u.kind, u.name));
                    bad = true;
                }
                let mut r = json!({"object": it.name, "field": field_name, "pos": u.pos, "target": u.name, "state": state});
                if let (Some(t), Json::Object(m)) = (target, &mut r)
                    && state == "resolved"
                {
                    m.insert("id".into(), json!(id_text(t)));
                }
                references.push(r);
                list.push(Ref { pos: u.pos, kind: tk.id, tenant: scope, name: u.name, target, obligation: Obligation::Dependency });
            }
            if bad {
                continue;
            }
            let before: Vec<&Ref> = old_refs.iter().filter(|r| r.field == f.id).map(|r| &r.r).collect();
            let same = before.len() == list.len() && before.iter().zip(&list).all(|(a, b)| **a == *b);
            if existing.is_none() && list.is_empty() || existing.is_some() && same {
                continue;
            }
            refsets.push(RefSet { from: it.id, field: f.id, refs: list });
        }
    }
    let replaced: HashSet<(Id, FieldId)> = refsets.iter().map(|s| (s.from, s.field)).collect();

    // Deleting an object a live reference depends on is refused, unless the changeset deletes
    // the referrer or changes the reference away. The break `break-refcheck` takes this out,
    // leaving the store's FailedHeld as the only guard.
    #[cfg(not(feature = "break-refcheck"))]
    for it in &items {
        if !it.action.is_delete() {
            continue;
        }
        let mut after = None;
        loop {
            let p = c.r.refs_to(it.id, Page { after: after.take(), limit: 0 }).map_err(|e| format!("the store's read failed: {e:?}"))?;
            for rr in p.items {
                if rr.r.obligation != Obligation::Dependency || deleted.contains(&rr.from) || replaced.contains(&(rr.from, rr.field)) {
                    continue;
                }
                let from = c.get(rr.from)?;
                let what = match &from {
                    Some(f) => {
                        let (k, d) = c.kind_of(f)?;
                        format!("{} {} through {}", k.name, f.name, Catalog::through(&d, rr.field, rr.r.pos))
                    }
                    None => id_text(rr.from),
                };
                cx.reject("P0301", &it.kind, &it.name, None, format!("{what} depends on it"));
            }
            match p.next {
                Some(n) => after = Some(n),
                None => break,
            }
        }
        for s in refsets.iter().filter(|s| !deleted.contains(&s.from)) {
            if s.refs.iter().any(|r| r.target == Some(it.id)) {
                cx.reject("P0301", &it.kind, &it.name, None, "an object this changeset writes depends on it".into());
            }
        }
    }

    // Resolves: references waiting for an object this changeset makes.
    let mut resolves = Vec::new();
    for it in items.iter().filter(|i| i.action.is_insert()) {
        let waiting = c.r.refs_waiting(tenant, it.krow.id, &it.name).map_err(|e| format!("the store's read failed: {e:?}"))?;
        for w in waiting {
            if deleted.contains(&w.from) || replaced.contains(&(w.from, w.field)) {
                continue;
            }
            resolves.push(Resolve { from: w.from, field: w.field, pos: w.r.pos, target: it.id });
        }
    }

    // Rows, replies and the canonical diff.
    let mut rows = Vec::new();
    let mut plan_objects = Vec::new();
    let mut reply_objects = Vec::new();
    let mut canon_objs = Vec::new();
    let mut new_names: HashMap<Id, String> = HashMap::new();
    for it in &items {
        let field_json = |id: &FieldId| it.def.by_id(*id);
        match &it.action {
            Action::Insert { values } => {
                new_names.insert(it.id, format!("new:{}/{}", it.kind, it.name));
                let set: Fields = values.iter().filter(|(_, (v, _))| *v != Value::Absent).map(|(id, (v, _))| (*id, encode(v))).collect();
                let fields: Vec<Json> = values
                    .iter()
                    .filter(|(_, (v, _))| *v != Value::Absent)
                    .filter_map(|(id, (v, dflt))| {
                        let f = field_json(id)?;
                        let mut m = Map::new();
                        m.insert("id".into(), json!(id.0));
                        m.insert("name".into(), json!(f.name));
                        m.insert("new".into(), display(&f.ty, v));
                        if *dflt {
                            m.insert("default".into(), json!(true));
                        }
                        Some(Json::Object(m))
                    })
                    .collect();
                canon_objs.push(canon::Obj {
                    op: "insert",
                    kind: it.kind.clone(),
                    name: it.name.clone(),
                    id: it.id,
                    prev: 0,
                    fields: set.iter().map(|(k, v)| (k.0, None, v.clone())).collect(),
                });
                rows.push(row_op(Op::Insert, it, tenant, actor, 1, 0, set, Fields::new()));
                plan_objects.push(json!({"op": "insert", "kind": it.kind, "name": it.name, "fields": fields}));
                reply_objects.push(json!({"op": "insert", "kind": it.kind, "name": it.name, "id": id_text(it.id), "rev": rev_text(1)}));
            }
            Action::Update { cur, values, old, changed } => {
                let mut set = Fields::new();
                let mut olds = Fields::new();
                let mut fields = Vec::new();
                for id in changed {
                    let (v, _) = &values[id];
                    let o = old.get(id).cloned().unwrap_or(Value::Absent);
                    set.insert(*id, encode(v));
                    olds.insert(*id, encode(&o));
                    if let Some(f) = field_json(id) {
                        fields.push(json!({"id": id.0, "name": f.name, "old": display(&f.ty, &o), "new": display(&f.ty, v)}));
                    }
                }
                canon_objs.push(canon::Obj {
                    op: "update",
                    kind: it.kind.clone(),
                    name: it.name.clone(),
                    id: it.id,
                    prev: cur.rev,
                    fields: set.iter().map(|(k, v)| (k.0, olds.get(k).cloned(), v.clone())).collect(),
                });
                rows.push(row_op(Op::Update, it, tenant, actor, cur.rev + 1, cur.rev, set, olds));
                plan_objects.push(json!({"op": "update", "kind": it.kind, "name": it.name, "id": id_text(it.id), "fields": fields}));
                reply_objects.push(json!({"op": "update", "kind": it.kind, "name": it.name, "id": id_text(it.id), "rev": rev_text(cur.rev + 1)}));
            }
            Action::Delete { cur } => {
                canon_objs.push(canon::Obj { op: "retire", kind: it.kind.clone(), name: it.name.clone(), id: it.id, prev: cur.rev, fields: Vec::new() });
                rows.push(row_op(Op::Tombstone, it, tenant, actor, cur.rev + 1, cur.rev, Fields::new(), Fields::new()));
                plan_objects.push(json!({"op": "retire", "kind": it.kind, "name": it.name, "id": id_text(it.id), "fields": []}));
                reply_objects.push(json!({"op": "retired", "kind": it.kind, "name": it.name, "id": id_text(it.id), "rev": rev_text(cur.rev + 1)}));
            }
            Action::Unchanged => {}
        }
    }
    let canon_refs: Vec<canon::RefSet> = refsets
        .iter()
        .map(|s| canon::RefSet { from: s.from, field: s.field.0, refs: s.refs.iter().map(|r| (r.pos, r.kind, r.tenant, r.name.clone(), r.target)).collect() })
        .collect();
    let canon_res: Vec<canon::Resolve> =
        resolves.iter().map(|r| canon::Resolve { from: r.from, field: r.field.0, pos: r.pos, target: r.target }).collect();
    let (_, diff) = canon::canonical(&canon_objs, &canon_refs, &canon_res, &new_names);
    Ok(Evaluation {
        rows,
        refs: refsets,
        resolves,
        rejections: cx.rejections,
        plan_objects,
        reply_objects,
        references,
        diff,
        changes: u32::try_from(cs.changes.len()).unwrap_or(u32::MAX),
    })
}

#[allow(clippy::too_many_arguments)]
fn row_op(op: Op, it: &Item, tenant: Id, actor: Id, rev: u64, prev: u64, set: Fields, old: Fields) -> RowOp {
    RowOp {
        op,
        id: it.id,
        tenant,
        kind: it.krow.id,
        kind_rev: it.krow.rev,
        class: it.def.class,
        name: it.name.clone(),
        rev,
        prev,
        writer: actor,
        target: None,
        set,
        old,
    }
}

/// A kind object's values: the definition checked as the kind that describes kinds would,
/// shadowing refused above and below, the release's fields kept.
fn kind_values(cx: &mut Ctx<'_, '_>, name: &str, authored: &Map<String, Json>, cur: Option<&Row>) -> Result<Option<Values>, String> {
    let c = cx.c;
    let prev = match cur {
        Some(row) => Some(c.def(row)?),
        None => None,
    };
    if cur.is_none() && name != KIND_KIND {
        let mut shadow = false;
        for t in c.chain(cx.tenant)?.into_iter().skip(1) {
            if c.find(t, c.kind_kind, name)?.is_some() {
                shadow = true;
                break;
            }
        }
        if !shadow {
            for t in cx.below(cx.tenant)? {
                if c.find(t, c.kind_kind, name)?.is_some() {
                    shadow = true;
                    break;
                }
            }
        }
        if shadow {
            cx.reject("P0207", KIND_KIND, name, None, format!("a tenant above or below already has a kind named {name}"));
            return Ok(None);
        }
    }
    let reads = if cx.tenant == c.root { cx.seed.kind(name).map(|k| k.reads.as_slice()) } else { None };
    match check_kind(name, authored, prev.as_deref(), Writer::Person { reads }) {
        Ok(def) => Ok(Some(def.to_values().into_iter().map(|(k, v)| (k, (v, false))).collect())),
        Err(bads) => {
            for b in bads {
                cx.reject(b.code, KIND_KIND, name, b.field.as_deref(), b.msg);
            }
            Ok(None)
        }
    }
}
