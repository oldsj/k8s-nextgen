//! The evaluation of a changeset at one read point: each change checked against its kind, the
//! references it holds, what deleting depends on, and the row operations, reference sets and
//! resolves the store would apply. It writes nothing. A changeset with any rejection is not
//! proposed; every rejection is found, not only the first.

use crate::ledger::Ledger;
use crate::{canon, files, quota};
use ng_authz::{Catalog, Sight, id_text, rev_text};
use ng_kinds::{KIND_KIND, KindDef, Seed, Type, Value, Writer, check_kind, codes, convert, decode, display, encode, migration_steps, refs as ref_uses, valid_name};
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
pub(crate) type Values = BTreeMap<FieldId, (Value, bool)>;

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
    /// For a kind object changed with convert steps: its definition before and after, and the
    /// steps.
    convert: Option<(Rc<KindDef>, KindDef, Vec<ng_kinds::Convert>)>,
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
    /// Objects a kind's convert step rewrote in this entry.
    pub rewritten: usize,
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
                    .reader()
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

/// Who a changeset is evaluated for: the actor, what it may see, the release's actor, and
/// whether the changeset comes from `secret set`, the one writer of secret objects.
pub(crate) struct Who<'s, 'a> {
    pub actor: Id,
    pub sight: &'s Sight<'a>,
    pub release: Id,
    pub secret_set: bool,
}

/// Evaluates a changeset in a tenant as an actor.
pub(crate) fn evaluate(
    c: &Catalog<'_>,
    seed: &Seed,
    tenant: Id,
    who: &Who<'_, '_>,
    ledger: &Ledger,
    cs: &Changeset,
    ids: &mut dyn Ids,
) -> Result<Evaluation, String> {
    let actor = who.actor;
    let mut cx = Ctx { c, seed, tenant, rejections: Vec::new() };
    let mut items: Vec<Item> = Vec::new();
    let mut seen: HashSet<(String, String)> = HashSet::new();
    // A changeset that changes a kind writes no object of it (P0518, ADR 0002): the change
    // rewrites every object of the kind as it stands at the read point.
    let mut changing: HashSet<Id> = HashSet::new();
    for ch in cs.changes.iter().filter(|ch| ch.kind == KIND_KIND && ch.op == "put") {
        let Some(cur) = c.find(tenant, c.kind_kind, &ch.name)? else { continue };
        let prev = c.def(&cur)?;
        let empty = Map::new();
        let seed = if tenant == c.root { seed.kind(&ch.name) } else { None };
        if check_kind(&ch.name, ch.fields.as_ref().unwrap_or(&empty), Some(&prev), Writer::Person { seed }).is_ok_and(|def| def != *prev) {
            changing.insert(cur.id);
        }
    }
    // The contents of the files the workloads put declare, each with its workload.
    let mut declared: Vec<(String, files::Content)> = Vec::new();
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
        if kind != KIND_KIND && changing.contains(&krow.id) {
            cx.reject(codes::KIND_AND_OBJECT, kind, name, None, format!("this changeset changes kind {kind}; write its objects in another changeset"));
            continue;
        }
        let def = c.def(&krow)?;
        // Actors and grants are written by enrolment only, from the credential file: a token
        // cannot widen its own rights through the API.
        if krow.tenant == c.root && (kind == "actor" || kind == "grant") {
            cx.reject("P0402", kind, name, None, format!("{kind} objects are written by enrolment only, from the credential file"));
            continue;
        }
        if krow.tenant == c.root && kind == "secret" && !who.secret_set {
            cx.reject("P0403", kind, name, None, "secret objects are written by secret set only".into());
            continue;
        }
        if krow.tenant == c.root && kind == files::KIND {
            cx.reject(files::WRITER, kind, name, None, "a file_content is written from a workload's declared files and removed with its last use, never by a person".into());
            continue;
        }
        if def.class == Class::Decision {
            cx.reject("P0206", kind, name, None, format!("{kind} is a {} kind: only its controller writes one", class_text(def.class)));
            continue;
        }
        if def.root_only && tenant != c.root {
            cx.reject("P0209", kind, name, None, format!("objects of the kind {kind} live only in the root tenant"));
            continue;
        }
        let cur = c.find(tenant, krow.id, name)?;
        // One writer per object (ADR 0004): another actor's object is refused, a kind included,
        // except a kind the release declared, which a person may extend and then writes.
        if let Some(cur) = &cur {
            let release_kind = kind == KIND_KIND && cur.writer == who.release;
            if cur.writer != actor && !release_kind {
                let w = c.get(cur.writer)?.map(|w| w.name).unwrap_or_default();
                cx.reject("P0401", kind, name, None, format!("its writer is {w}"));
                continue;
            }
        }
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
                items.push(Item { kind: kind.into(), krow, def, name: name.into(), id: cur.id, action: Action::Delete { cur }, convert: None });
            }
            "put" => {
                let empty = Map::new();
                let authored = ch.fields.as_ref().unwrap_or(&empty);
                let mut convert_steps = None;
                let mut values = if kind == KIND_KIND {
                    match kind_values(&mut cx, name, authored, cur.as_ref())? {
                        Some((v, new_def)) => {
                            let steps = migration_steps(authored).unwrap_or_default();
                            if let (Some(row), false) = (&cur, steps.is_empty()) {
                                convert_steps = Some((c.def(row)?, new_def, steps));
                            }
                            v
                        }
                        None => continue,
                    }
                } else {
                    match convert_fields(&mut cx, kind, name, &def, authored) {
                        Some(v) => v,
                        None => continue,
                    }
                };
                if krow.tenant == c.root && kind == "workload" {
                    let mut bad = files::check(&def, &values);
                    bad.extend(cut_off(&def, &values));
                    if !bad.is_empty() {
                        for (code, field, msg) in bad {
                            cx.reject(code, kind, name, Some(&field), msg);
                        }
                        continue;
                    }
                    declared.extend(files::refer(&def, &mut values)?.into_iter().map(|content| (name.to_owned(), content)));
                }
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
                items.push(Item { kind: kind.into(), krow, def, name: name.into(), id, action, convert: convert_steps });
            }
            other => cx.reject("P0203", kind, name, None, format!("op {other:?}: put or delete")),
        }
    }

    // Declared files stored once, and the contents the changeset leaves with no use removed.
    let mut used = HashSet::new();
    let mut moved = HashSet::new();
    for it in &items {
        let values = match &it.action {
            Action::Insert { values } => values,
            Action::Update { values, .. } => {
                moved.insert(it.id);
                values
            }
            Action::Delete { .. } => {
                moved.insert(it.id);
                continue;
            }
            Action::Unchanged => continue,
        };
        for f in &it.def.fields {
            let mut uses = Vec::new();
            if let Some((v, _)) = values.get(&f.id) {
                ref_uses(&f.ty, v, 0, &mut uses);
            }
            used.extend(uses.into_iter().filter(|u| u.kind == files::KIND).map(|u| u.name));
        }
    }
    let settled = files::settle(c, tenant, declared, &used, &moved)?;
    // Counted only for a changeset with nothing else refused, as the memory quota is.
    if let (Some((workload, msg)), true) = (settled.over, cx.rejections.is_empty()) {
        cx.reject("Q0203", "workload", &workload, Some("files"), msg);
    }
    let content_def = c.def(&settled.kind)?;
    let content_item = |name: String, id: Id, action: Action| Item { kind: files::KIND.into(), krow: settled.kind.clone(), def: content_def.clone(), name, id, action, convert: None };
    for n in &settled.new {
        items.push(content_item(n.name.clone(), ids.fresh(), Action::Insert { values: files::object(&content_def, n) }));
    }
    for cur in settled.remove {
        items.push(content_item(cur.name.clone(), cur.id, Action::Delete { cur }));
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
            Some(cur) => c.reader().refs_from(cur.id).map_err(|e| format!("the store's read failed: {e:?}"))?,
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
                // The root's actors and grants are its own: a reference to one from a tenant
                // below is refused whether it exists or not, so it cannot probe who has a token.
                if scope == c.root && tenant != c.root && tk.tenant == c.root && (u.kind == "actor" || u.kind == "grant") {
                    cx.reject("P0402", &it.kind, &it.name, Some(&f.name), format!("refers to the root's {} objects, which a tenant does not reference", u.kind));
                    bad = true;
                    continue;
                }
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
                    // Another tenant's object is named, its identity withheld, unless the actor
                    // may read it.
                    if who.sight.sees(c, scope)? && who.sight.sees_kind(c, tk.id)? {
                        m.insert("id".into(), json!(id_text(t)));
                    } else {
                        m.insert("tenant".into(), json!(c.tenant_path(scope)?));
                        m.insert("withheld".into(), json!(true));
                    }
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
            let p = c.reader().refs_to(it.id, Page { after: after.take(), limit: 0 }).map_err(|e| format!("the store's read failed: {e:?}"))?;
            for rr in p.items {
                if rr.r.obligation != Obligation::Dependency || deleted.contains(&rr.from) || replaced.contains(&(rr.from, rr.field)) {
                    continue;
                }
                let from = c.get(rr.from)?.filter(|f| who.sight.sees(c, f.tenant).unwrap_or(false));
                let what = match &from {
                    Some(f) => {
                        let (k, d) = c.kind_of(f)?;
                        format!("{} {} through {}", k.name, f.name, Catalog::through(&d, rr.field, rr.r.pos))
                    }
                    None => "an object in a tenant this token may not read".into(),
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
        let waiting = c.reader().refs_waiting(tenant, it.krow.id, &it.name).map_err(|e| format!("the store's read failed: {e:?}"))?;
        for w in waiting {
            if deleted.contains(&w.from) || replaced.contains(&(w.from, w.field)) {
                continue;
            }
            resolves.push(Resolve { from: w.from, field: w.field, pos: w.r.pos, target: it.id });
        }
    }

    // Memory quotas and the write budget's tree, over the puts and deletes that pass.
    if cx.rejections.is_empty() {
        limits(&mut cx, &items, ledger, who.sight)?;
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
                        m.insert("new".into(), planned(it, c.root, &f.name, display(&f.ty, v)));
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
                    let (v, dflt) = &values[id];
                    let o = old.get(id).cloned().unwrap_or(Value::Absent);
                    set.insert(*id, encode(v));
                    olds.insert(*id, encode(&o));
                    if let Some(f) = field_json(id) {
                        let mut m = json!({"id": id.0, "name": f.name, "old": display(&f.ty, &o), "new": display(&f.ty, v)});
                        if *dflt {
                            m["default"] = json!(true);
                        }
                        fields.push(m);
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
                let set = if it.krow.id == settled.kind.id { files::emptied(&it.def) } else { Fields::new() };
                rows.push(row_op(Op::Tombstone, it, tenant, actor, cur.rev + 1, cur.rev, set, Fields::new()));
                plan_objects.push(json!({"op": "retire", "kind": it.kind, "name": it.name, "id": id_text(it.id), "fields": []}));
                reply_objects.push(json!({"op": "retired", "kind": it.kind, "name": it.name, "id": id_text(it.id), "rev": rev_text(cur.rev + 1)}));
            }
            Action::Unchanged => {}
        }
    }
    // A kind changed with convert steps rewrites every live object of the kind, in its tenant
    // and the tenants below that see it, in this entry: each takes a new revision in the new
    // kind revision with the converted value, and keeps its writer.
    let mut rewritten = 0;
    for it in &items {
        let (Some((old_def, new_def, steps)), Action::Update { cur, .. }) = (&it.convert, &it.action) else { continue };
        let mut tenants = vec![tenant];
        tenants.extend(cx.below(tenant)?);
        for t in tenants {
            if c.kind_row(t, &it.name)?.is_none_or(|k| k.id != it.id) {
                continue;
            }
            let mut after = None;
            loop {
                let p = c.reader().list(t, it.id, Page { after: after.take(), limit: 0 }).map_err(|e| format!("the store's read failed: {e:?}"))?;
                for obj in p.items.iter().filter(|o| o.state == State::Live) {
                    let mut set = Fields::new();
                    let mut olds = Fields::new();
                    for step in steps {
                        let (Some(of), Some(nf)) = (old_def.field(&step.field), new_def.field(&step.field)) else { continue };
                        let old = obj.fields.get(&of.id).and_then(|raw| decode(raw).ok()).or_else(|| of.default.clone()).unwrap_or(Value::Absent);
                        let new = convert_value(&of.ty, &nf.ty, &old, &step.fallback);
                        if new != old {
                            set.insert(nf.id, encode(&new));
                            olds.insert(of.id, encode(&old));
                        }
                    }
                    if set.is_empty() {
                        continue;
                    }
                    canon_objs.push(canon::Obj {
                        op: "update",
                        kind: it.name.clone(),
                        name: obj.name.clone(),
                        id: obj.id,
                        prev: obj.rev,
                        fields: set.iter().map(|(k, v)| (k.0, olds.get(k).cloned(), v.clone())).collect(),
                    });
                    rows.push(RowOp {
                        op: Op::Update,
                        id: obj.id,
                        tenant: obj.tenant,
                        kind: it.id,
                        kind_rev: cur.rev + 1,
                        class: obj.class,
                        name: obj.name.clone(),
                        rev: obj.rev + 1,
                        prev: obj.rev,
                        writer: obj.writer,
                        target: obj.target,
                        set,
                        old: olds,
                    });
                    rewritten += 1;
                }
                match p.next {
                    Some(n) => after = Some(n),
                    None => break,
                }
            }
        }
    }
    let canon_refs: Vec<canon::RefSet> = refsets
        .iter()
        .map(|s| canon::RefSet { from: s.from, field: s.field.0, refs: s.refs.iter().map(|r| (r.pos, r.kind, r.tenant, r.name.clone(), r.target)).collect() })
        .collect();
    let canon_res: Vec<canon::Resolve> =
        resolves.iter().map(|r| canon::Resolve { from: r.from, field: r.field.0, pos: r.pos, target: r.target }).collect();
    let (_, diff) = canon::canonical(&canon_objs, &canon_refs, &canon_res, &new_names);
    // The objects the changeset changes, the contents it stores and removes among them.
    let changes = u32::try_from(rows.len() - rewritten).unwrap_or(u32::MAX);
    Ok(Evaluation {
        rows,
        refs: refsets,
        resolves,
        rejections: cx.rejections,
        plan_objects,
        reply_objects,
        references,
        diff,
        changes,
        rewritten,
    })
}

/// A new object's field as a plan shows it: a file content's bytes by their length alone.
fn planned(it: &Item, root: Id, field: &str, shown: Json) -> Json {
    if it.kind != files::KIND || it.krow.tenant != root || !matches!(field, "text" | "base64") {
        return shown;
    }
    match shown.as_str() {
        Some(s) if !s.is_empty() => json!(format!("{} characters, not shown", s.chars().count())),
        Some(_) | None => shown,
    }
}

/// `cut_off: replace-now` places a workload elsewhere while its node is silent, which one that
/// mounts a volume cannot be: its volume stays on that node (ADR 0019).
fn cut_off(def: &KindDef, values: &Values) -> Option<files::Refusal> {
    let value = |name: &str| def.field(name).and_then(|f| values.get(&f.id)).map(|(v, _)| v);
    let mounts = if let Some(Value::List(m)) = value("mounts") { !m.is_empty() } else { false };
    let now = value("cut_off") == Some(&Value::Str("replace-now".into()));
    (now && mounts).then(|| ("P0108", "cut_off".into(), "the workload mounts a volume, which stays on its node, so it cannot be placed on another while that node is silent: leave cut_off at stay".into()))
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
fn kind_values(cx: &mut Ctx<'_, '_>, name: &str, authored: &Map<String, Json>, cur: Option<&Row>) -> Result<Option<(Values, KindDef)>, String> {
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
    let seed = if cx.tenant == c.root { cx.seed.kind(name) } else { None };
    match check_kind(name, authored, prev.as_deref(), Writer::Person { seed }) {
        Ok(def) => Ok(Some((def.to_values().into_iter().map(|(k, v)| (k, (v, false))).collect(), def))),
        Err(bads) => {
            for b in bads {
                cx.reject(b.code, KIND_KIND, name, b.field.as_deref(), b.msg);
            }
            Ok(None)
        }
    }
}

/// A value converted to a field's new type by a convert step: a number or boolean to its text,
/// a text to a number, else the JSON form converted as written, else the step's fallback.
fn convert_value(old_ty: &Type, new_ty: &Type, old: &Value, fallback: &Json) -> Value {
    if *old == Value::Absent {
        return Value::Absent;
    }
    let shown = display(old_ty, old);
    let base = ng_kinds::type_json(new_ty);
    let (to_text, to_int) = (base["base"] == "string", base["base"] == "int");
    let attempt = if let (Json::Number(n), true) = (&shown, to_text) {
        convert(new_ty, &Json::String(n.to_string())).ok()
    } else if let (Json::Bool(b), true) = (&shown, to_text) {
        convert(new_ty, &Json::String(b.to_string())).ok()
    } else if let (Json::String(s), true) = (&shown, to_int) {
        s.trim().parse::<i64>().ok().and_then(|n| convert(new_ty, &json!(n)).ok())
    } else {
        None
    };
    attempt.or_else(|| convert(new_ty, &shown).ok()).or_else(|| convert(new_ty, fallback).ok()).unwrap_or(Value::Absent)
}

/// The memory quota and write budget checks of a changeset's puts and deletes.
fn limits(cx: &mut Ctx<'_, '_>, items: &[Item], ledger: &Ledger, sight: &Sight<'_>) -> Result<(), String> {
    let c = cx.c;
    let tenant = cx.tenant;
    let wk = c.kind_row(c.root, "workload")?.map(|k| k.id);
    let mut wls = Vec::new();
    let mut quotas = Vec::new();
    let mut budgets: Vec<(bool, Id, String, i64)> = Vec::new();
    for it in items {
        let field = |name: &str| it.def.field(name).map(|f| f.id);
        let value = |values: &Values, name: &str| -> Option<i64> {
            let id = field(name)?;
            match values.get(&id).map(|(v, _)| v) {
                Some(Value::Int(n)) => Some(*n),
                Some(Value::Absent | Value::Str(_) | Value::Bool(_) | Value::List(_) | Value::Map(_) | Value::Record(_)) | None => Some(0),
            }
        };
        let is_workload = Some(it.krow.id) == wk;
        let is_tenant = it.krow.id == c.tenant_kind && it.id != c.root;
        match &it.action {
            Action::Insert { values } => {
                if is_workload {
                    wls.push(quota::Workload { id: it.id, name: it.name.clone(), retire: false, memory: value(values, "memory").unwrap_or(0) });
                }
                if is_tenant {
                    let q = value(values, "memory").unwrap_or(0);
                    if q > 0 {
                        quotas.push(quota::Quota { id: it.id, name: it.name.clone(), insert: true, quota: q });
                    }
                    let b = value(values, "write_budget").unwrap_or(0);
                    if b != 0 {
                        budgets.push((true, it.id, it.name.clone(), b));
                    }
                }
            }
            Action::Update { values, changed, .. } => {
                let set = |name: &str| field(name).is_some_and(|f| changed.contains(&f));
                if is_workload && set("memory") {
                    wls.push(quota::Workload { id: it.id, name: it.name.clone(), retire: false, memory: value(values, "memory").unwrap_or(0) });
                }
                if is_tenant && set("memory") {
                    quotas.push(quota::Quota { id: it.id, name: it.name.clone(), insert: false, quota: value(values, "memory").unwrap_or(0) });
                }
                if is_tenant && set("write_budget") {
                    budgets.push((false, it.id, it.name.clone(), value(values, "write_budget").unwrap_or(0)));
                }
            }
            Action::Delete { .. } => {
                if is_workload {
                    wls.push(quota::Workload { id: it.id, name: it.name.clone(), retire: true, memory: 0 });
                }
            }
            Action::Unchanged => {}
        }
    }
    if let Some(wk) = wk {
        for (code, object, msg) in quota::check(c, tenant, wk, &wls, &quotas, sight)? {
            cx.reject(code, if code == "Q0201" && wls.iter().any(|w| w.name == object) { "workload" } else { "tenant" }, &object, Some("memory"), msg);
        }
    }
    // The write budget's tree (P0605): a budget below what the budgets under it hold, or
    // budgets below the nearest budgeted tenant that would total more than its own.
    let mut delta = 0i64;
    let mut moved = false;
    for (insert, y, name, b) in &budgets {
        let (mut own_old, mut held) = (0, 0);
        if !insert {
            match ledger.get(*y) {
                Some(bg) => {
                    own_old = bg.changes.rate;
                    held = bg.allowance.rate - own_old;
                }
                None if *b > 0 => held = ledger.held_below(c, *y)?,
                None => {}
            }
        }
        if *b > 0 && held > *b {
            cx.reject("P0605", "tenant", name, Some("write_budget"), format!("a write budget of {b} bytes a minute is below the {held} the budgets of the tenants under it total"));
            continue;
        }
        let own_new = if *b > 0 { b - held } else { 0 };
        if *y != tenant {
            delta += own_new - own_old;
            moved = true;
        }
    }
    if moved
        && delta > 0
        && let Some(h) = ledger.nearest(c, tenant)?
        && let Some(bg) = ledger.get(h)
    {
        let (budget, own) = (bg.allowance.rate, bg.changes.rate);
        let total = budget - own + delta;
        if total > budget {
            let msg = sight.tell(
                c,
                h,
                |path| format!("tenant {path} has a write budget of {budget} bytes a minute, and the budgets of its nearest budgeted tenants below would total {total}"),
                "the budgets below the nearest tenant above with a write budget would total more than its own",
            )?;
            let object = budgets.iter().find(|b| b.1 != tenant).map_or("tenant".to_owned(), |b| b.2.clone());
            cx.reject("P0605", "tenant", &object, Some("write_budget"), msg);
        }
    }
    Ok(())
}
