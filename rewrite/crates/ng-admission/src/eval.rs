//! The evaluation of a changeset at one read point: each change checked against its kind, the
//! references it holds, what deleting depends on, and the row operations and reference sets the
//! store would apply. It writes nothing. A changeset with any rejection is not proposed; every
//! rejection is found, not only the first.
//!
//! One turn runs at a time, in the process everyone uses, so what a changeset may ask of it is
//! bounded here and not by what the request's size allows: a kind's default, or its list of
//! values, may be far larger than the change that brings it in.

use crate::decide::SAID;
use crate::ledger::Ledger;
use crate::shapes::{self, Shapes};
use crate::{canon, files, names, nodes, quota, registry, restores, secrets, volumes};
use ng_authz::{Catalog, MAX_TENANT_DEPTH, Sight, id_text, rev_text};
use ng_kinds::{CONTROLLER, KIND_KIND, KindDef, NotBuilt, Room, Seed, Step, SubField, Value, Writer, Written, check_kind, codes, convert_value, display, encode, refs as ref_uses, valid_name};
use ng_model::{Class, FieldId, Fields, Hash, Id, Obligation, Op, Page, Ref, RefSet, Row, RowOp, State};
use serde::Deserialize;
use serde_json::{Map, Value as Json, json};
use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet};
use std::rc::Rc;

/// The most changes a changeset has, and the most rows a decision writes (P0602).
pub(crate) const MAX_CHANGES: usize = 1000;
/// The most references the objects of one changeset make (P0602). An entry holds about 40,000.
pub(crate) const MAX_REFS: usize = 10_000;
/// The most the objects of one changeset come to, encoded: what is put, with its defaults, and
/// what it replaces (P0603). An entry of the store holds 8 MiB.
pub(crate) const MAX_HELD: usize = 8 << 20;
/// The most lookups deleting the tenants of one changeset takes (P0602): one for each tenant and
/// each kind it may hold objects of.
const MAX_LOOKS: usize = 20_000;
/// The most kinds of what a tenant holds that a refusal to delete it names.
const MAX_NAMED: usize = 8;
/// The least an entry holds for a row beside its values: its identities, its name and its revisions.
pub(crate) const ROW: usize = 200;
/// The most rejections an answer lists, and the most bytes of one's message. A changeset with one
/// is refused, so leaving the rest out changes nothing else.
const MAX_REJECTIONS: usize = 1000;
const MAX_MESSAGE: usize = 2000;

/// One change as a person writes it.
#[derive(Clone, Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Change {
    pub op: String,
    pub kind: String,
    pub name: String,
    #[serde(default)]
    pub fields: Option<Map<String, Json>>,
    #[serde(default)]
    pub made_from: Option<MadeFrom>,
}

/// The object as whoever made the change had read it, in the forms that a read gives.
#[derive(Clone, Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct MadeFrom {
    id: String,
    rev: String,
}

impl MadeFrom {
    /// What became of the object since. None: it is as it was read.
    fn since(&self, cur: Option<&Row>) -> Option<String> {
        let now = match cur {
            None => return Some("it is gone".into()),
            Some(cur) if id_text(cur.id) != self.id => "another object has its name now".into(),
            Some(cur) if rev_text(cur.rev) != self.rev => format!("it is at {} now", rev_text(cur.rev)),
            Some(_) => return None,
        };
        Some(format!("{now}. See what is there, and make the change again from that"))
    }
}

#[derive(Clone, Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Changeset {
    pub changes: Vec<Change>,
}

/// One refusal of one object, or one warning about it.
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
        self.shown("error")
    }

    pub fn warning(&self) -> Json {
        self.shown("warning")
    }

    fn shown(&self, word: &str) -> Json {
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
        m.insert("message".into(), json!(format!("{word}[{}] {at}: {}", self.code, self.message)));
        Json::Object(m)
    }
}

/// A put's values: each field's value, and whether its default filled it.
pub(crate) type Values = BTreeMap<FieldId, (Value, bool)>;

pub(crate) enum Action {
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

pub(crate) struct Item {
    kind: String,
    pub krow: Row,
    pub def: Rc<KindDef>,
    pub name: String,
    pub id: Id,
    pub action: Action,
    /// What a put leaves on the object of how it was written (ADR 0002).
    written: Written,
    /// For a kind object changed with convert steps: its definition before and after.
    convert: Option<(Rc<KindDef>, KindDef)>,
}

/// What a changeset would do.
pub(crate) struct Evaluation {
    pub rows: Vec<RowOp>,
    pub refs: Vec<RefSet>,
    pub rejections: Vec<Rejection>,
    pub warnings: Vec<Rejection>,
    /// What its writer should know and that warns of nothing, as an answer has it.
    pub notes: Vec<Json>,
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
        self.rows.is_empty() && self.refs.is_empty()
    }
}

/// Fresh identities, drawn by the caller so that evaluation stays a function of its inputs.
pub(crate) trait Ids {
    fn fresh(&mut self) -> Id;
}

pub(crate) struct Ctx<'c, 'r> {
    pub c: &'c Catalog<'r>,
    seed: &'c Seed,
    pub tenant: Id,
    rejections: Vec<Rejection>,
    warnings: Vec<Rejection>,
    pub notes: Vec<Json>,
    /// The older shapes of each kind an input or an object needed them of.
    shapes: HashMap<Id, Rc<Shapes>>,
    /// The names of the kinds the tenants below declare, once a new kind asked for them.
    kinds_below: Option<HashSet<String>>,
}

/// A message no longer than an answer gives one.
fn clipped(mut m: String) -> String {
    if m.len() > MAX_MESSAGE {
        m.truncate(m.floor_char_boundary(MAX_MESSAGE));
        m.push_str(" ...");
    }
    m
}

fn weight(f: &Fields) -> usize {
    f.values().map(|v| v.0.len()).sum()
}

impl Ctx<'_, '_> {
    pub fn reject(&mut self, code: &'static str, kind: &str, object: &str, field: Option<&str>, message: String) {
        if self.full() {
            return;
        }
        let message = clipped(message);
        self.rejections.push(Rejection { code, object: object.to_owned(), kind: kind.to_owned(), field: field.map(str::to_owned), message });
    }

    fn full(&self) -> bool {
        self.rejections.len() >= MAX_REJECTIONS
    }

    pub fn warn(&mut self, code: &'static str, kind: &str, object: &str, field: Option<&str>, message: String) {
        let message = clipped(message);
        self.warnings.push(Rejection { code, object: object.to_owned(), kind: kind.to_owned(), field: field.map(str::to_owned), message });
    }

    fn shapes(&mut self, krow: &Row) -> Result<Rc<Shapes>, String> {
        if let Some(s) = self.shapes.get(&krow.id) {
            return Ok(s.clone());
        }
        let s = Rc::new(Shapes::of(self.c, krow)?);
        self.shapes.insert(krow.id, s.clone());
        Ok(s)
    }

    /// Whether a tenant below declares a kind of this name. The tenants below are read once for
    /// a changeset, not again for each kind it declares.
    fn declared_below(&mut self, name: &str) -> Result<bool, String> {
        let names = match self.kinds_below.take() {
            Some(names) => names,
            None => {
                let mut names = HashSet::new();
                for t in below(self.c, self.tenant)? {
                    each(self.c, t, self.c.kind_kind, |k| {
                        names.insert(k.name);
                        Ok(true)
                    })?;
                }
                names
            }
        };
        Ok(self.kinds_below.insert(names).contains(name))
    }
}

/// The tenants below a tenant, all the way down.
pub(crate) fn below(c: &Catalog<'_>, t: Id) -> Result<Vec<Id>, String> {
    let mut out = Vec::new();
    let mut todo = vec![t];
    while let Some(at) = todo.pop() {
        each(c, at, c.tenant_kind, |row| {
            if row.id != c.root {
                out.push(row.id);
                todo.push(row.id);
            }
            Ok(true)
        })?;
    }
    Ok(out)
}

/// The live objects of a kind in a tenant.
pub(crate) fn listed(c: &Catalog<'_>, tenant: Id, kind: Id) -> Result<Vec<Row>, String> {
    let mut out = Vec::new();
    each(c, tenant, kind, |row| {
        out.push(row);
        Ok(true)
    })?;
    Ok(out)
}

/// Gives `f` each live object of a kind in a tenant, until it answers false. They are read a few
/// at a time, since one may hold megabytes, and only what `f` keeps is kept.
pub(crate) fn each(c: &Catalog<'_>, tenant: Id, kind: Id, mut f: impl FnMut(Row) -> Result<bool, String>) -> Result<(), String> {
    let mut after = None;
    loop {
        let p = c.reader().list(tenant, kind, Page { after: after.take(), limit: 32 }).map_err(|e| format!("the store's read failed: {e:?}"))?;
        for row in p.items.into_iter().filter(|r| r.state == State::Live) {
            if !f(row)? {
                return Ok(());
            }
        }
        match p.next {
            Some(n) => after = Some(n),
            None => return Ok(()),
        }
    }
}

fn class_text(c: Class) -> &'static str {
    match c {
        Class::Declared => "declared",
        Class::Decision => "decision",
    }
}

/// Who a changeset is evaluated for: the actor, what it may see, the release's actor, the change of
/// a secret that the changeset stands for, the one writer of secret objects, who keeps their
/// values, and whether its input may be in an older shape of its kind. An approval's may not: it is
/// applied as approved.
pub(crate) struct Who<'s> {
    pub actor: Id,
    pub sight: &'s Sight,
    pub release: Id,
    pub secret: Option<&'s secrets::Planned>,
    pub vault: &'s dyn secrets::Vault,
    pub older: bool,
    /// The node that the entry removes with all that its joining made ([`nodes::ends`]).
    pub removes: Option<Id>,
}

/// Evaluates a changeset in a tenant as an actor.
pub(crate) fn evaluate(
    c: &Catalog<'_>,
    seed: &Seed,
    tenant: Id,
    who: &Who<'_>,
    ledger: &Ledger,
    cs: &Changeset,
    ids: &mut dyn Ids,
) -> Result<Evaluation, String> {
    let actor = who.actor;
    let refused = who.secret.map(|p| p.rejections.clone()).unwrap_or_default();
    let mut cx = Ctx { c, seed, tenant, rejections: refused, warnings: Vec::new(), notes: Vec::new(), shapes: HashMap::new(), kinds_below: None };
    let mut changes: &[Change] = &cs.changes;
    if changes.len() > MAX_CHANGES {
        cx.reject("P0602", "", "", None, format!("{} changes, over the limit of {MAX_CHANGES}", changes.len()));
        changes = &[];
    }
    // What the objects read and written come to.
    let mut held = 0;
    let mut items: Vec<Item> = Vec::new();
    let mut seen: HashSet<(String, String)> = HashSet::new();
    // A changeset that changes a kind writes no object of it (P0518, ADR 0002): the change
    // rewrites every object of the kind as it stands at the read point.
    let mut changing: HashSet<Id> = HashSet::new();
    for ch in changes.iter().filter(|ch| ch.kind == KIND_KIND && ch.op == "put") {
        let Some(cur) = c.find(tenant, c.kind_kind, &ch.name)? else { continue };
        let prev = c.def(&cur)?;
        let empty = Map::new();
        let seed = if tenant == c.root { seed.kind(&ch.name) } else { None };
        if check_kind(&ch.name, ch.fields.as_ref().unwrap_or(&empty), Some(&prev), Writer::Person { seed }).is_ok_and(|def| def != *prev) {
            changing.insert(cur.id);
        }
    }
    // What is replaced ends, so whatever refers to it is written again, also where nothing else of it
    // changes: its reference is to another object from then on.
    let replaced_names: HashSet<(&str, &str)> = changes.iter().filter(|ch| ch.op == restores::REPLACE).map(|ch| (ch.kind.as_str(), ch.name.as_str())).collect();
    // The contents of the files the workloads put declare, each with its workload.
    let mut declared: Vec<(String, files::Content)> = Vec::new();
    let mut book = secrets::Book::new(c, who.vault, tenant, actor, who.secret)?;
    for ch in changes {
        if held > MAX_HELD || cx.full() {
            break;
        }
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
        // Actors and grants are written by enrollment only, from the credential file: a token
        // cannot widen its own rights through the API.
        if krow.tenant == c.root && (kind == "actor" || kind == "grant") {
            cx.reject("P0402", kind, name, None, format!("{kind} objects are written by enrollment only, from the credential file"));
            continue;
        }
        if krow.tenant == c.root && kind == secrets::KIND && who.secret.is_none() && ch.op != "delete" {
            cx.reject("P0403", kind, name, None, "secret objects are written by secret set only".into());
            continue;
        }
        if krow.tenant == c.root && kind == files::KIND {
            cx.reject(files::WRITER, kind, name, None, "a file_content is written from a workload's declared files and removed with its last use, never by a person".into());
            continue;
        }
        // A declaration is the release's, and a sign-in is written by the sign-in itself.
        if krow.tenant == c.root && kind == CONTROLLER {
            cx.reject("P0803", kind, name, None, "a controller's declaration comes with the release, never from a person".into());
            continue;
        }
        if krow.tenant == c.root && kind == "sign_in" {
            cx.reject("P0408", kind, name, None, "a sign_in is written when a person signs in, never by a changeset".into());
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
            // A node's end is the cluster's own operation, for any admin of the root.
            if cur.writer != actor && !release_kind && who.removes != Some(cur.id) {
                let w = c.get(cur.writer)?.map(|w| w.name).unwrap_or_default();
                cx.reject("P0401", kind, name, None, format!("its writer is {w}"));
                continue;
            }
        }
        // One person's change does not undo another's that they never saw.
        if let Some(from) = &ch.made_from
            && let Some(now) = from.since(cur.as_ref())
        {
            let next = if cur.is_some() { format!("\nnext: nextgen get {kind} {name} --tenant {}", c.tenant_path(tenant)?) } else { String::new() };
            cx.reject("P0529", kind, name, None, format!("the change was made from its revision {}, and {now}{next}", from.rev));
            continue;
        }
        match ch.op.as_str() {
            "delete" => {
                let Some(mut cur) = cur else {
                    cx.reject("P0205", kind, name, None, "there is no such object to delete".into());
                    continue;
                };
                // Its fields are not needed again, and a thousand objects may hold much.
                cur.fields = Fields::new();
                if kind == KIND_KIND {
                    cx.reject(codes::KIND_DELETE, kind, name, None, "a kind is not deleted in this release".into());
                    continue;
                }
                if krow.tenant == c.root && kind == nodes::KIND && who.removes != Some(cur.id) && nodes::joined(c, &cur)? {
                    cx.reject("P0528", kind, name, None, format!("it has joined, and a delete would leave its session, its facts and its key behind: `nextgen node remove {name}` ends them with it"));
                    continue;
                }
                items.push(Item { kind: kind.into(), krow, def, name: name.into(), id: cur.id, action: Action::Delete { cur }, written: Written::default(), convert: None });
            }
            // One object ends and another of its kind and name begins, in that order in the entry.
            restores::REPLACE if ch.made_from.is_none() => {
                cx.reject("P0203", kind, name, None, "a replace ends the object that was read, and no other: made_from says which that is".into());
            }
            restores::REPLACE if krow.tenant != c.root || kind != "volume" => {
                cx.reject("P0203", kind, name, None, "only a volume is replaced in this release: put changes an object, and delete ends it".into());
            }
            "put" | restores::REPLACE => {
                let (cur, ends) = if ch.op == restores::REPLACE { (None, cur) } else { (cur, None) };
                let empty = Map::new();
                let authored = ch.fields.as_ref().unwrap_or(&empty);
                if krow.id == c.tenant_kind && cur.is_none() {
                    let deep = c.chain(tenant)?.len();
                    if deep > MAX_TENANT_DEPTH {
                        let at = c.tenant_path(tenant)?;
                        cx.reject("P0208", kind, name, None, format!("tenant {at}/{name} would be {deep} deep below the root; tenants nest at most {MAX_TENANT_DEPTH} deep"));
                        continue;
                    }
                }
                let mut converts = None;
                let mut older = None;
                let mut values = if kind == KIND_KIND {
                    let Some((v, new_def)) = kind_values(&mut cx, name, authored, cur.as_ref())? else { continue };
                    if let Some(row) = &cur {
                        let old_def = c.def(row)?;
                        // Steps the revision holds already have run.
                        if new_def.migration != old_def.migration && new_def.migration.iter().any(|s| s.converts().is_some()) {
                            converts = Some((old_def, new_def));
                        }
                    }
                    v
                } else {
                    let whole = krow.tenant == c.root;
                    let missing: Vec<&NotBuilt> = if whole { not_built(seed, kind, &def, authored).collect() } else { Vec::new() };
                    if !missing.is_empty() {
                        for n in missing {
                            cx.reject("P0525", kind, name, n.field.as_deref(), format!("{}: this release does not build it", n.what));
                        }
                        continue;
                    }
                    let input = match shapes::read(kind, &def, authored, who.older, || cx.shapes(&krow))? {
                        Ok(input) => input,
                        Err(bad) => {
                            for (code, field, msg) in bad {
                                cx.reject(code, kind, name, Some(&field), msg);
                            }
                            continue;
                        }
                    };
                    if let Some((rev, steps)) = input.older {
                        cx.warn(
                            OLDER,
                            kind,
                            name,
                            None,
                            format!("it is written in an older shape of the kind, of revision {}, and was converted ({steps}); the kind accepts {} back, so write it in the current shape", rev_text(rev), changes_text(def.accepts)),
                        );
                        older = Some(rev);
                    }
                    shapes::fill(&def, cur.as_ref(), input.stated)
                };
                held += cur.as_ref().map_or(0, |r| weight(&r.fields)) + values.values().map(|(v, _)| encode(v).0.len()).sum::<usize>();
                if krow.tenant == c.root && kind == "workload" {
                    let mut bad = files::check(&def, &values);
                    bad.extend(files::users(&def, &values));
                    bad.extend(cut_off(&def, &values));
                    bad.extend(too_large(&def, &values));
                    if !bad.is_empty() {
                        for (code, field, msg) in bad {
                            cx.reject(code, kind, name, Some(&field), msg);
                        }
                        continue;
                    }
                    declared.extend(files::refer(&def, &mut values)?.into_iter().map(|content| (name.to_owned(), content)));
                }
                if krow.tenant == c.root {
                    let mut bad = match kind {
                        registry::KIND => registry::check(&def, &values, cur.as_ref()),
                        "volume" => restores::origin(c, tenant, name, &def, &mut values, cur.as_ref())?,
                        _ => Vec::new(),
                    };
                    bad.extend(secrets::record(&mut book, kind, &def, &mut values, cur.as_ref())?);
                    if !bad.is_empty() {
                        for (code, field, msg) in bad {
                            cx.reject(code, kind, name, Some(&field), msg);
                        }
                        continue;
                    }
                }
                let mut written = shapes::record(&values, None, &[], older);
                let (id, action) = match cur {
                    None => (ids.fresh(), Action::Insert { values }),
                    Some(cur) => {
                        let old: BTreeMap<FieldId, Value> = Catalog::values(&def, &cur).into_iter().map(|(id, _, v)| (id, v)).collect();
                        let changed: Vec<FieldId> =
                            values.iter().filter(|(id, (v, _))| old.get(id).is_none_or(|o| o != v)).map(|(id, _)| *id).collect();
                        written = shapes::record(&values, Some(&cur), &changed, older);
                        // The object is written again when its values, the fields nobody set, or
                        // the shape its writer uses differ.
                        let had = Written::of(&cur.fields);
                        let same_shape = kind == KIND_KIND || older.is_none() && had.shape.is_none() && cur.kind_rev == krow.rev || {
                            let shapes = cx.shapes(&krow)?;
                            shapes.back(had.shape.unwrap_or(cur.kind_rev)) == shapes.back(older.unwrap_or(krow.rev))
                        };
                        let elsewhere = def.fields.iter().any(|f| values.get(&f.id).is_some_and(|(v, _)| refers_to(&f.ty, v, &replaced_names)));
                        if changed.is_empty() && had.defaulted == written.defaulted && same_shape && !elsewhere {
                            (cur.id, Action::Unchanged)
                        } else {
                            (cur.id, Action::Update { cur, values, old, changed })
                        }
                    }
                };
                if let Some(mut was) = ends {
                    was.fields = Fields::new();
                    items.push(Item { kind: kind.into(), krow: krow.clone(), def: def.clone(), name: name.into(), id: was.id, action: Action::Delete { cur: was }, written: Written::default(), convert: None });
                }
                items.push(Item { kind: kind.into(), krow, def, name: name.into(), id, action, written, convert: converts });
            }
            other => cx.reject("P0203", kind, name, None, format!("op {other:?}: put, replace or delete")),
        }
    }

    if held > MAX_HELD {
        cx.reject("P0603", "", "", None, format!("its objects come to more than {MAX_HELD} bytes, with their defaults and what they replace: write it in parts"));
    }

    // Declared files stored once, and the contents the changeset leaves with no use removed.
    let mut used = HashSet::new();
    let mut moved = HashSet::new();
    let mut uses_made = 0;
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
            uses_made += uses.len();
            used.extend(uses.into_iter().filter(|u| u.kind == files::KIND).map(|u| u.name));
        }
    }
    if uses_made > MAX_REFS {
        cx.reject("P0602", "", "", None, format!("its objects make {uses_made} references, over the limit of {MAX_REFS}"));
    }
    // The rest would judge the changeset by a part of it, or do what the limit is there to stop.
    if held > MAX_HELD || uses_made > MAX_REFS || cx.full() {
        items.clear();
        declared.clear();
        moved.clear();
    }
    let settled = files::settle(c, tenant, declared, &used, &moved)?;
    // Counted only for a changeset with nothing else refused, as the memory quota is.
    if let (Some((workload, msg)), true) = (settled.over, cx.rejections.is_empty()) {
        cx.reject("Q0203", "workload", &workload, Some("files"), msg);
    }
    let content_def = c.def(&settled.kind)?;
    let content_item = |name: String, id: Id, action: Action| Item { kind: files::KIND.into(), krow: settled.kind.clone(), def: content_def.clone(), name, id, action, written: Written::default(), convert: None };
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
            // A field has one reference in its type, so all it holds are of one kind.
            if let Some(kind) = uses.first().map(|u| u.kind.clone()) {
                let Some(tk) = c.kind_row(tenant, &kind)? else {
                    cx.reject("P0202", &it.kind, &it.name, Some(&f.name), format!("refers to the kind {kind:?}, which does not exist here"));
                    continue;
                };
                let scope = c.ref_scope(tenant, &tk)?;
                // What rests on a token is over with it, and what refers to an object keeps it. So
                // nobody's object refers to an actor, a grant or a sign-in, in the root as below it
                // (ADR 0025). It is refused whether there is one of the name or not, so a tenant
                // cannot probe who has a token.
                if tk.tenant == c.root && matches!(kind.as_str(), "actor" | "grant" | "sign_in") {
                    cx.reject("P0402", &it.kind, &it.name, Some(&f.name), format!("refers to {kind} objects, which end with a person's token: nothing that a person writes refers to one"));
                    continue;
                }
                // A name in a tenant the caller may not read: the plan says the same of one that
                // is missing, one that exists and one that is not offered (ADR 0022).
                let hidden = scope != tenant && !(who.sight.sees(c, scope)? && who.sight.sees_kind(c, tk.id)?);
                let outside = if hidden { Some(c.tenant_path(scope)?) } else { None };
                let rule = seed.must_resolve.iter().find(|m| m.kind == it.kind && m.field == field_name);
                let must = match rule {
                    Some(m) if c.kind_row(c.root, &it.kind)?.is_some_and(|k| k.id == it.krow.id) => Some(if m.code == "P0547" { "P0547" } else { "P0541" }),
                    Some(_) | None => None,
                };
                for u in uses {
                    let new = made.get(&(scope, tk.id, u.name.clone())).copied();
                    let target = match new {
                        Some(id) => Some(id),
                        None => {
                            let row = c.find(scope, tk.id, &u.name)?;
                            if tk.tenant == c.root
                                && kind == secrets::KIND
                                && let Some((code, msg)) = secrets::may_read(c, scope, &u.name, row.as_ref(), actor)?
                            {
                                cx.reject(code, &it.kind, &it.name, Some(&f.name), msg);
                            }
                            row.map(|r| r.id)
                        }
                    };
                    let state = match (target, new) {
                        _ if hidden => "withheld",
                        (Some(_), Some(_)) => "new",
                        (Some(_), None) => "resolved",
                        (None, Some(_) | None) => "unresolved",
                    };
                    if let (None, Some(code)) = (target, must) {
                        cx.reject(code, &it.kind, &it.name, Some(&f.name), format!("refers to {kind} {:?}, which must exist when the object is written", u.name));
                        bad = true;
                    }
                    let mut r = json!({"object": it.name, "field": field_name, "pos": u.pos, "target": u.name, "state": state});
                    if let Some(path) = &outside {
                        r["tenant"] = json!(path);
                        r["withheld"] = json!(true);
                        r["message"] = json!("resolves if it exists and is offered to you");
                    } else if let (Some(t), None) = (target, new) {
                        r["id"] = json!(id_text(t));
                    }
                    references.push(r);
                    list.push(Ref { pos: u.pos, kind: tk.id, tenant: scope, name: u.name, target, obligation: Obligation::Dependency });
                }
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
    // the referrer or changes the reference away.
    for it in &items {
        if !it.action.is_delete() {
            continue;
        }
        let mut after = None;
        while !cx.full() {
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

    let moved = match who.secret {
        Some(planned) => secrets::follow(&mut book, planned, actor, &mut held, &mut cx.rejections)?,
        None => Vec::new(),
    };
    logins(&mut cx, &items)?;
    holding(&mut cx, &items, who.sight)?;
    overcommit(&mut cx, &items);
    waits_for_its_node(&mut cx, &items);
    relayed(&mut cx, &items)?;
    called(&mut cx, &items, &refsets, &deleted)?;
    alone(&mut cx, &items, &refsets, &deleted)?;
    volumes::judge(&mut cx, &items, who.sight)?;
    restores::judge(&mut cx, &items, who.sight)?;
    names::judge(&mut cx, &items, ledger, who.sight)?;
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
                let mut set: Fields = values.iter().filter(|(_, (v, _))| *v != Value::Absent).map(|(id, (v, _))| (*id, encode(v))).collect();
                shapes::set_record(&it.written, &Fields::new(), &mut set, &mut Fields::new());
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
                let had = Written::of(&cur.fields);
                // A field with the same value that is another object's name from now on is written as one
                // that changed: whoever reads it is asked, though no person sees a difference.
                let elsewhere = |id: &FieldId, v: &Value| it.def.fields.iter().any(|f| f.id == *id && refers_to(&f.ty, v, &replaced_names));
                for (id, (v, dflt)) in values {
                    let is_changed = changed.contains(id);
                    if !is_changed && elsewhere(id, v) {
                        set.insert(*id, encode(v));
                        olds.insert(*id, encode(v));
                    }
                    // A value that stays and is now somebody's, or nobody's, shows as a field too.
                    let moved = had.defaulted.contains(id) != it.written.defaulted.contains(id);
                    if !is_changed && !moved {
                        continue;
                    }
                    let o = old.get(id).cloned().unwrap_or(Value::Absent);
                    if is_changed {
                        set.insert(*id, encode(v));
                        olds.insert(*id, encode(&o));
                    }
                    if let Some(f) = field_json(id) {
                        let (mut was, mut now) = (display(&f.ty, &o), display(&f.ty, v));
                        if it.kind == secrets::KIND && f.name == "versions" {
                            (was, now) = secrets::differing(&was, &now);
                        }
                        let mut m = json!({"id": id.0, "name": f.name, "old": was, "new": now});
                        if *dflt || !is_changed {
                            m["default"] = json!(*dflt);
                        }
                        fields.push(m);
                    }
                }
                shapes::set_record(&it.written, &cur.fields, &mut set, &mut olds);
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
    for m in moved {
        canon_objs.push(canon::Obj {
            op: "update",
            kind: m.kind.clone(),
            name: m.row.name.clone(),
            id: m.row.id,
            prev: m.row.prev,
            fields: m.row.set.iter().map(|(k, v)| (k.0, m.row.old.get(k).cloned(), v.clone())).collect(),
        });
        reply_objects.push(json!({"op": "update", "kind": m.kind, "name": m.row.name, "id": id_text(m.row.id), "rev": rev_text(m.row.rev)}));
        plan_objects.push(m.shown);
        rows.push(m.row);
    }
    // A kind changed with convert steps rewrites every live object of the kind, in its tenant
    // and the tenants below that see it, in this entry: each takes a new revision in the new
    // kind revision with the converted value, and keeps its writer.
    let mut rewritten = 0;
    for it in &items {
        let (Some((old_def, new_def)), Action::Update { cur, .. }) = (&it.convert, &it.action) else { continue };
        let mut tenants = vec![tenant];
        tenants.extend(below(c, tenant)?);
        for t in tenants {
            if c.kind_row(t, &it.name)?.is_none_or(|k| k.id != it.id) {
                continue;
            }
            each(c, t, it.id, |obj| {
                let mut set = Fields::new();
                let mut olds = Fields::new();
                let mut written = Written::of(&obj.fields);
                let mut room = Room::default();
                for step in &new_def.migration {
                    let Step::Convert { field, fallback } = step else { continue };
                    let Some(nf) = new_def.field(field) else { continue };
                    let Some(of) = old_def.by_id(nf.id) else { continue };
                    let stored = obj.fields.get(&of.id);
                    let old = old_def.read(of, stored);
                    let new = convert_value(&of.ty, &nf.ty, &old, fallback, &mut room);
                    // A default the object only read is stored now: the field reads nothing
                    // after a convert.
                    if new != old || stored.is_none() && new != Value::Absent {
                        set.insert(nf.id, encode(&new));
                        olds.insert(of.id, encode(&old));
                    }
                    if stored.is_none() && new != Value::Absent {
                        written.defaulted.insert(nf.id);
                    }
                }
                if room.over() {
                    held = MAX_HELD + 1;
                    return Ok(false);
                }
                if set.is_empty() {
                    return Ok(true);
                }
                held += ROW + weight(&set) + weight(&olds);
                written.shape.get_or_insert(obj.kind_rev);
                shapes::set_record(&written, &obj.fields, &mut set, &mut olds);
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
                Ok(held <= MAX_HELD)
            })?;
        }
        if held > MAX_HELD {
            cx.reject("P0603", KIND_KIND, &it.name, Some("migration"), format!("the objects it converts come to more than {MAX_HELD} bytes, before and after"));
            break;
        }
    }
    let canon_refs: Vec<canon::RefSet> = refsets
        .iter()
        .map(|s| canon::RefSet { from: s.from, field: s.field.0, refs: s.refs.iter().map(|r| (r.pos, r.kind, r.tenant, r.name.clone(), r.target)).collect() })
        .collect();
    let (_, diff) = canon::canonical(tenant, &canon_objs, &canon_refs, &new_names);
    // The objects the changeset changes, the contents it stores and removes among them.
    let changes = u32::try_from(rows.len() - rewritten).unwrap_or(u32::MAX);
    // What is refused is served nowhere.
    let notes = if cx.rejections.is_empty() { cx.notes } else { Vec::new() };
    Ok(Evaluation {
        rows,
        refs: refsets,
        rejections: cx.rejections,
        warnings: cx.warnings,
        notes,
        plan_objects,
        reply_objects,
        references,
        diff,
        changes,
        rewritten,
    })
}

/// An input in an older shape of its kind.
const OLDER: &str = "W0802";
/// A node that may be given more memory than it has.
const OVERCOMMIT: &str = "W0120";
/// A field is taken, and this release does not act on it.
const NO_EFFECT: &str = "W0525";
/// A route that signs people in to a workload that sees every caller as its node.
const RELAYED: &str = "W0110";
/// A route that signs people in to a workload that other workloads call without its gateway.
const CALLED: &str = "W0220";
/// A tenant that draws on a quota of memory or of tenants above it.
const DRAWS: &str = "W0204";

/// Whether a value refers to one of these, each a kind and a name.
fn refers_to(ty: &ng_kinds::Type, value: &Value, names: &HashSet<(&str, &str)>) -> bool {
    let mut uses = Vec::new();
    if !names.is_empty() {
        ref_uses(ty, value, 0, &mut uses);
    }
    uses.iter().any(|u| names.contains(&(u.kind.as_str(), u.name.as_str())))
}

fn changes_text(n: u32) -> String {
    if n == 1 { "one incompatible change".into() } else { format!("{n} incompatible changes") }
}

/// What a put states that the seed declares and this release does not build.
fn not_built<'s>(seed: &'s Seed, kind: &str, def: &KindDef, authored: &Map<String, Json>) -> impl Iterator<Item = &'s NotBuilt> {
    seed.not_built.iter().filter(move |n| n.kind == kind).filter(|n| {
        let Some(name) = n.field.as_deref() else { return true };
        let Some(given) = authored.get(name).filter(|v| !v.is_null()) else { return false };
        let default = def.field(name).and_then(|f| f.default.as_ref().map(|d| display(&f.ty, d)));
        if n.values.is_empty() { Some(given) != default.as_ref() } else { n.values.iter().any(|v| given == v.as_str()) }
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

/// The plan that raises a node's `memory_overcommit` says what a full node then does (ADR 0014).
fn overcommit(cx: &mut Ctx<'_, '_>, items: &[Item]) {
    for it in items.iter().filter(|i| i.krow.tenant == cx.c.root && i.kind == "node") {
        let Some(id) = it.def.field("memory_overcommit").map(|f| f.id) else { continue };
        let one = Value::Str("1.0".into());
        let (new, old) = match &it.action {
            Action::Insert { values } => (values.get(&id), &one),
            Action::Update { values, old, .. } => (values.get(&id), old.get(&id).unwrap_or(&one)),
            Action::Unchanged | Action::Delete { .. } => continue,
        };
        if let (Some((Value::Str(new), _)), Value::Str(old)) = (new, old)
            && new > old
        {
            let msg = format!(
                "the node may be given instances that declare {new} times the memory it offers; when they use more than it has, its kernel ends a process of one of them, whichever it picks"
            );
            cx.warn(OVERCOMMIT, "node", &it.name, Some("memory_overcommit"), msg);
        }
    }
}

/// The plan that writes `cut_off: replace-now` says that nothing comes of it yet (ADR 0019).
fn waits_for_its_node(cx: &mut Ctx<'_, '_>, items: &[Item]) {
    for it in items.iter().filter(|i| i.krow.tenant == cx.c.root && i.kind == "workload") {
        let Some(id) = it.def.field("cut_off").map(|f| f.id) else { continue };
        let written = match &it.action {
            Action::Insert { values } => values.get(&id),
            Action::Update { values, changed, .. } => values.get(&id).filter(|_| changed.contains(&id)),
            Action::Unchanged | Action::Delete { .. } => None,
        };
        if written.is_some_and(|(v, _)| *v == Value::Str("replace-now".into())) {
            let msg = "this release does not act on it: while the workload's node is silent the workload waits for that node, and is started on no other";
            cx.warn(NO_EFFECT, "workload", &it.name, Some("cut_off"), msg.into());
        }
    }
}

/// A field of an object as this changeset leaves it, in the form a person writes. None: the object
/// is not there then.
pub(crate) fn left(c: &Catalog<'_>, items: &[Item], id: Id, name: &str) -> Result<Option<Json>, String> {
    let of = |def: &KindDef, value: &dyn Fn(&SubField) -> Value| def.field(name).map(|f| display(&f.ty, &value(f)));
    Ok(match items.iter().find(|x| x.id == id).map(|x| (&x.action, &x.def)) {
        Some((Action::Insert { values } | Action::Update { values, .. }, def)) => of(def, &|f| values.get(&f.id).map_or(Value::Absent, |(v, _)| v.clone())),
        Some((Action::Delete { .. }, _)) => None,
        Some((Action::Unchanged, _)) | None => match c.get(id)?.filter(|r| r.state == State::Live) {
            Some(row) => {
                let def = c.kind_of(&row)?.1;
                of(&def, &|f| def.read(f, row.fields.get(&f.id)))
            }
            None => None,
        },
    })
}

/// Warns of a workload that a relay reaches over IPv4 and that a route signs people in to: it sees
/// every caller as its node, the gateway that signs in too (ADR 0023).
fn relayed(cx: &mut Ctx<'_, '_>, items: &[Item]) -> Result<(), String> {
    let c = cx.c;
    let (Some(workload), Some(route)) = (c.kind_row(c.root, "workload")?, c.kind_row(c.root, "route")?) else { return Ok(()) };
    let on_ipv4 = |id: Id| Ok::<_, String>(left(c, items, id, "ports")?.is_some_and(|ports| ports.as_array().into_iter().flatten().any(|p| p["ipv4"] == true)));
    let signs_in = |id: Id| Ok::<_, String>(left(c, items, id, "who")?.is_some_and(|who| who != "public"));
    let put = |x: &&Item| matches!(x.action, Action::Insert { .. } | Action::Update { .. });
    let text = |route: &str, workload: &str| {
        format!("route {route} signs people in, and {workload} has a port with ipv4: true, so it sees every caller as its node: it must not take a request for one that signed in by the address it comes from")
    };
    for x in items.iter().filter(put).filter(|x| x.krow.id == route.id) {
        let Some(Json::String(to)) = left(c, items, x.id, "to")? else { continue };
        let id = match items.iter().find(|w| w.krow.id == workload.id && w.name == to) {
            Some(w) => Some(w.id),
            None => c.find(cx.tenant, workload.id, &to)?.map(|w| w.id),
        };
        if let Some(id) = id
            && signs_in(x.id)?
            && on_ipv4(id)?
        {
            cx.warn(RELAYED, "route", &x.name, Some("who"), text(&x.name, &to));
        }
    }
    for w in items.iter().filter(put).filter(|x| x.krow.id == workload.id) {
        if !on_ipv4(w.id)? {
            continue;
        }
        let p = c.reader().refs_to(w.id, Page { after: None, limit: 0 }).map_err(|e| format!("the store's read failed: {e:?}"))?;
        // A warning, so the first page of what refers to it is enough to look at.
        for r in p.items {
            // One that this changeset writes is told of itself.
            let its = c.get(r.from)?.filter(|r| r.kind == route.id && !items.iter().filter(put).any(|x| x.id == r.id));
            if let Some(r) = its
                && signs_in(r.id)?
            {
                cx.warn(RELAYED, "workload", &w.name, Some("ports"), text(&r.name, &w.name));
            }
        }
    }
    Ok(())
}

/// Warns of a workload that a route signs people in to and that other workloads call: a call does not
/// go through the gateway, so the headers in it that say who signed in are the caller's (ADR 0025). It
/// is asked of what this changeset leaves, and told of the route, else of the workload, else of the
/// callers, whichever of them is written. A route and a caller are of the workload's own tenant, so
/// whoever writes one there may read the others.
fn called(cx: &mut Ctx<'_, '_>, items: &[Item], refsets: &[RefSet], deleted: &HashSet<Id>) -> Result<(), String> {
    let c = cx.c;
    let (Some(workload), Some(route)) = (c.kind_row(c.root, "workload")?, c.kind_row(c.root, "route")?) else { return Ok(()) };
    let field = |kind: &Row, name: &str| Ok::<_, String>(c.def(kind)?.field(name).map(|f| f.id));
    let (Some(calls), Some(to)) = (field(&workload, "calls")?, field(&route, "to")?) else { return Ok(()) };
    let failed = |e| format!("the store's read failed: {e:?}");
    let writes = |id: Id| items.iter().find(|x| x.id == id && matches!(x.action, Action::Insert { .. } | Action::Update { .. }));
    let replaced = |from: Id, field: FieldId| refsets.iter().find(|s| s.from == from && s.field == field);
    let named = |x: &Item, field: FieldId| match replaced(x.id, field) {
        Some(set) => Ok(set.refs.iter().filter_map(|r| r.target).collect::<Vec<_>>()),
        None => c.reader().refs_from(x.id).map(|all| all.iter().filter(|r| r.field == field).filter_map(|r| r.r.target).collect()).map_err(failed),
    };
    // The names of the objects of a kind that refer to a workload by a field. A warning, so the first
    // page of what the store has is enough to look at.
    let referring = |it: Id, name: &str, kind: Id, field: FieldId| {
        let page = || Page { after: None, limit: 0 };
        let mut had = c.reader().refs_to(it, page()).map_err(failed)?.items;
        if writes(it).is_some_and(|x| matches!(x.action, Action::Insert { .. })) {
            had.extend(c.reader().waiting(cx.tenant, workload.id, name, page()).map_err(failed)?.items);
        }
        let mut all = BTreeMap::new();
        for x in items.iter().filter(|x| x.krow.id == kind) {
            if replaced(x.id, field).is_some_and(|s| s.refs.iter().any(|r| r.target == Some(it))) {
                all.insert(x.name.clone(), x.id);
            }
        }
        for r in had.iter().filter(|r| r.field == field && !deleted.contains(&r.from) && replaced(r.from, field).is_none()) {
            all.extend(c.get(r.from)?.filter(|r| r.kind == kind && r.state == State::Live).map(|r| (r.name, r.id)));
        }
        Ok::<_, String>(all)
    };

    let mut reached = BTreeSet::new();
    for x in items.iter().filter(|x| writes(x.id).is_some()) {
        if x.krow.id == route.id {
            reached.extend(named(x, to)?);
        } else if x.krow.id == workload.id {
            reached.insert(x.id);
            reached.extend(named(x, calls)?);
        }
    }
    let mut warnings = Vec::new();
    for id in reached {
        let Some(name) = items.iter().find(|x| x.id == id).map(|x| x.name.clone()).or(c.get(id)?.map(|r| r.name)) else { continue };
        let mut routes = Vec::new();
        for (r, its) in referring(id, &name, route.id, to)? {
            if left(c, items, its, "who")?.is_some_and(|who| who != "public") {
                routes.push((r, its));
            }
        }
        if routes.is_empty() {
            continue;
        }
        let mut callers = referring(id, &name, workload.id, calls)?;
        callers.retain(|_, by| *by != id);
        if callers.is_empty() {
            continue;
        }
        let by = callers.keys().map(String::as_str).collect::<Vec<_>>().join(", ");
        for (r, its) in routes {
            let text = format!("route {r} signs people in to {name}, and what other workloads send {name} does not come through its gateway, so X-Nextgen-User, X-Nextgen-Subject and X-Nextgen-Issuer in it are their own words: {name} must not take those headers for who signed in while it is called by {by}");
            if writes(its).is_some() {
                warnings.push(("route", r, Some("who"), text));
            } else if writes(id).is_some() {
                warnings.push(("workload", name.clone(), None, text));
            } else {
                warnings.extend(callers.iter().filter(|(_, by)| writes(**by).is_some()).map(|(caller, _)| ("workload", caller.clone(), Some("calls"), text.clone())));
            }
        }
    }
    for (kind, object, field, text) in warnings {
        cx.warn(CALLED, kind, &object, field, text);
    }
    Ok(())
}

/// The most a workload's `command` and `env` take together as JSON: they go to a node in one frame
/// of at most 1 MiB, beside the rest of the workload (ADR 0033), and stay there in memory in the
/// form `runsc` writes, which is the longer.
const MAX_START: usize = 256 << 10;
const START_SIZE: &str = "P0111";

/// Refuses to delete a tenant that holds anything, live or retiring, a tenant below it too
/// (P0410, ADR 0008): nothing would delete it later, or say whose it was. The changeset writes in
/// the tenant above, so nothing it deletes can be what the tenant holds. One object of a kind is
/// read and no more, so what this costs is by the kinds and not by the objects. What is said of an
/// object holds nothing: an outcome stays when its object is gone, and a diagnosis for a moment.
fn holding(cx: &mut Ctx<'_, '_>, items: &[Item], sight: &Sight) -> Result<(), String> {
    let c = cx.c;
    let gone: Vec<&Item> = items.iter().filter(|it| it.krow.id == c.tenant_kind && it.action.is_delete()).collect();
    if gone.is_empty() {
        return Ok(());
    }
    let mut kinds = Vec::new();
    for t in c.chain(cx.tenant)? {
        each(c, t, c.kind_kind, |k| {
            if !c.def(&k)?.root_only && !(k.tenant == c.root && SAID.contains(&k.name.as_str())) {
                kinds.push((k.id, k.name));
            }
            Ok(true)
        })?;
    }
    if gone.len() * kinds.len() > MAX_LOOKS {
        let msg = format!("it deletes {} tenants that may each hold objects of {} kinds, and one changeset may ask about {MAX_LOOKS}: delete fewer in one", gone.len(), kinds.len());
        cx.reject("P0602", "tenant", "", None, msg);
        return Ok(());
    }
    for it in gone {
        let mut found = Vec::new();
        // The kinds of its own are among what it holds, so their objects are not looked for.
        for (kind, name) in &kinds {
            let first = c.reader().list(it.id, *kind, Page { after: None, limit: 1 }).map_err(|e| format!("the store's read failed: {e:?}"))?;
            let Some(row) = first.items.first() else { continue };
            if found.len() == MAX_NAMED {
                found.push("objects of more kinds".to_owned());
                break;
            }
            let retiring = if row.state == State::Retiring { ", retiring" } else { "" };
            found.push(if sight.sees_kind(c, *kind)? { format!("1 {name} ({}{retiring})", row.name) } else { "1 object this token may not read".into() });
        }
        if !found.is_empty() {
            let msg = format!("it holds at least {}. Delete what it holds first; what a controller wrote there goes with what it was written for", found.join(", "));
            cx.reject("P0410", &it.kind, &it.name, None, msg);
        }
    }
    Ok(())
}

/// Refuses a workload that names a registry its image is not at. The registry may be one that this
/// changeset makes.
fn logins(cx: &mut Ctx<'_, '_>, items: &[Item]) -> Result<(), String> {
    let c = cx.c;
    let of = |it: &&Item, kind: &str| it.krow.tenant == c.root && it.kind == kind;
    let made = |name: &str| {
        let it = items.iter().filter(|it| of(it, registry::KIND)).find(|it| it.name == name)?;
        let Action::Insert { values } = &it.action else { return None };
        if let Some(Value::Str(s)) = files::value(&it.def, values, "address") { Some(s.clone()) } else { None }
    };
    for it in items.iter().filter(|it| of(it, "workload")) {
        let (Action::Insert { values } | Action::Update { values, .. }) = &it.action else { continue };
        if let Some((code, field, why)) = registry::covered(c, cx.tenant, &it.def, values, made)? {
            cx.reject(code, &it.kind, &it.name, Some(&field), why);
        }
    }
    Ok(())
}

/// Refuses a workload that mounts a pinned volume another one mounts (R0302, ADR 0006): two would
/// write one file system, each as if it were alone. It is asked of what this changeset leaves.
fn alone(cx: &mut Ctx<'_, '_>, items: &[Item], refsets: &[RefSet], deleted: &HashSet<Id>) -> Result<(), String> {
    let c = cx.c;
    let Some(workload) = c.kind_row(c.root, "workload")? else { return Ok(()) };
    let Some(mounts) = c.def(&workload)?.field("mounts").map(|f| f.id) else { return Ok(()) };
    let named = |id: Id| items.iter().find(|it| it.id == id && it.krow.id == workload.id);
    let mounting: Vec<(&Item, &RefSet)> = refsets.iter().filter(|s| s.field == mounts).filter_map(|s| Some((named(s.from)?, s))).collect();
    for (it, set) in &mounting {
        for (volume, name) in set.refs.iter().filter_map(|r| Some((r.target?, &r.name))) {
            let class = |values: &dyn Fn(FieldId) -> Value, def: &KindDef| def.field("class").map(|f| values(f.id));
            let new = items.iter().find(|x| x.id == volume);
            let class = match new.map(|x| (&x.action, &x.def)) {
                Some((Action::Insert { values } | Action::Update { values, .. }, def)) => class(&|f| values.get(&f).map_or(Value::Absent, |(v, _)| v.clone()), def),
                Some((Action::Unchanged | Action::Delete { .. }, _)) | None => match c.get(volume)? {
                    Some(row) => {
                        let def = c.kind_of(&row)?.1;
                        class(&|f| def.by_id(f).map_or(Value::Absent, |f| def.read(f, row.fields.get(&f.id))), &def)
                    }
                    None => None,
                },
            };
            if class != Some(Value::Str("pinned".into())) {
                continue;
            }
            let mut other = mounting.iter().find(|(x, s)| x.id != it.id && s.refs.iter().any(|r| r.target == Some(volume))).map(|(x, _)| x.name.clone());
            let mut after = None;
            while other.is_none() {
                let p = c.reader().refs_to(volume, Page { after: after.take(), limit: 0 }).map_err(|e| format!("the store's read failed: {e:?}"))?;
                // One that this changeset writes is judged by what it writes.
                for r in p.items.iter().filter(|r| r.from != it.id && r.field == mounts && !deleted.contains(&r.from) && !refsets.iter().any(|s| s.from == r.from && s.field == mounts)) {
                    other = other.or(c.get(r.from)?.filter(|w| w.kind == workload.id && w.state == State::Live).map(|w| w.name));
                }
                match p.next {
                    Some(n) => after = Some(n),
                    None => break,
                }
            }
            if let Some(other) = other {
                cx.reject(ATTACHED, "workload", &it.name, Some("mounts"), format!("volume {name} is mounted by workload {other}, and a pinned volume is mounted by one: give {} its own", it.name));
            }
        }
    }
    Ok(())
}

/// A pinned volume that another workload mounts.
const ATTACHED: &str = "R0302";

fn too_large(def: &KindDef, values: &Values) -> Option<files::Refusal> {
    let size = |name: &str| {
        let f = def.field(name)?;
        let (v, _) = values.get(&f.id).filter(|(v, _)| *v != Value::Absent)?;
        Some(secrets::as_runsc_writes(&display(&f.ty, v).to_string()))
    };
    let (command, env) = (size("command").unwrap_or(0), size("env").unwrap_or(0));
    let field = if command > env { "command" } else { "env" };
    (command + env > MAX_START).then(|| {
        (START_SIZE, field.into(), format!("the command and env take {} bytes as JSON, and at most {MAX_START} are sent to a node: put what is large in files", command + env))
    })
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
        if shadow || cx.declared_below(name)? {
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

/// The checks of a changeset's puts and deletes against quotas of memory and of tenants, and
/// against write budgets.
fn limits(cx: &mut Ctx<'_, '_>, items: &[Item], ledger: &Ledger, sight: &Sight) -> Result<(), String> {
    let c = cx.c;
    let tenant = cx.tenant;
    let wk = c.kind_row(c.root, "workload")?.map(|k| k.id);
    let mut wls = Vec::new();
    let mut quotas = Vec::new();
    let mut budgets: Vec<(bool, Id, String, i64)> = Vec::new();
    // The tenants it makes, and the quotas of tenants it sets.
    let mut counts = Vec::new();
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
                    quotas.push(quota::Quota { id: it.id, name: it.name.clone(), insert: true, quota: value(values, "memory").unwrap_or(0) });
                    counts.push(quota::Quota { id: it.id, name: it.name.clone(), insert: true, quota: value(values, "tenants").unwrap_or(0) });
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
                if is_tenant && set("tenants") {
                    counts.push(quota::Quota { id: it.id, name: it.name.clone(), insert: false, quota: value(values, "tenants").unwrap_or(0) });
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
    // Those it leaves without one draw on the nearest above, if any has one.
    let over = if quotas.iter().any(|q| q.quota == 0) { quota::nearest(c, tenant)? } else { None };
    for (puts, field, above, what) in
        [(&quotas, "memory", over.map(|(y, _)| y), "memory quota"), (&counts, "tenants", ledger.quota(tenant).map(|(y, _)| y), "quota of tenants")]
    {
        let Some(above) = above else { continue };
        for q in puts.iter().filter(|q| q.quota == 0) {
            let msg = sight.tell(
                c,
                above,
                |path| format!("it has no {what} of its own, so it draws on that of tenant {path}, and its members can learn how full that one is by asking for more and less; a quota closes this"),
                &format!("it has no {what} of its own, so it draws on that of a tenant above this one, and its members can learn how full that one is by asking for more and less; a quota closes this"),
            )?;
            cx.warn(DRAWS, "tenant", &q.name, Some(field), msg);
        }
    }
    quotas.retain(|q| !q.insert || q.quota > 0);
    for (code, object, msg) in quota::check_tenants(c, tenant, ledger, &counts, sight)? {
        cx.reject(code, "tenant", &object, Some("tenants"), msg);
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
                None if *b > 0 => held = ledger.held_below(*y),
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
        && let Some(h) = ledger.nearest(tenant)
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
