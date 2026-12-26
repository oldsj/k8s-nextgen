//! A controller's decision (ADR 0030): rows of decision kinds, checked in the turn against what the
//! controller declared, what it read, and what the nodes have. A controller runs in this process
//! and holds no token, so no route leads here; its writer is its own actor.
//!
//! The rules, in the order they are asked: the declaration (D0109, D0108), the objects it read
//! (D0101), the secrets of its own that it has made (P0546, D0103), its target and rows (D0102,
//! D0103, D0101 for a row that moved), what every node has for the placements and the volumes it is
//! given (D0101), and that no copy goes which a restore may need (D0101). A decision with a refusal
//! writes nothing.
//!
//! A row names a node by its name, as every reference is written, and a removed node's name is free
//! for the next. So a row that names a node which is not among those the decision was made from is
//! refused (D0101), and what a node is charged goes by the references and not by the names.

use crate::eval::{MAX_CHANGES, listed};
use crate::nodes::KIND as NODE;
use crate::release::actor_name;
use crate::secrets::{self, Own, OwnVersion, Vault};
use crate::volumes::about;
use crate::{Fresh, Ids};
use ng_authz::{Catalog, id_text, parse_id};
use ng_kinds::{CONTROLLER, Declaration, ENDS, KindDef, SubField, Type, Value, Written, codes, convert, display, encode, ref_paths, refs as ref_uses, stated};
use ng_model::{Body, Class, FieldId, Fields, Gen, Id, Index, Obligation, Op, Page, Proposal, Read, Ref, RefRow, RefSet, Row, RowOp, State};
use serde_json::{Map, Value as Json, json};
use std::collections::{BTreeMap, BTreeSet, HashSet};
use std::rc::Rc;

/// An object or a node's room is not as the decision read it.
const STALE: &str = "D0101";
/// The target is not a live object of the decision's tenant, or a row names another.
const TARGET: &str = "D0102";
/// A row that somebody else wrote.
pub(crate) const WRITER: &str = "D0103";
/// A row of a kind the controller did not declare it writes.
const UNDECLARED: &str = "D0108";
/// The cause: no such controller, another revision of its declaration, or a read point ahead of
/// the store.
const CAUSE: &str = "D0109";
/// A decision of no form: no rows, a reason too long, or a placement whose sizes contradict.
const FORM: &str = "P0203";
const NO_OBJECT: &str = "P0205";
const TOO_MANY: &str = "P0602";

const MAX_REASON: usize = 1024;

/// What became of a changeset's object. A delete has one too, so it is written when its target is gone.
pub(crate) const OUTCOME: &str = "outcome";
/// The kinds of what is said of an object. A row of them holds nothing: while its object is there
/// that does. A run of backups names its volumes by their identities, and is kept after them.
pub(crate) const SAID: [&str; 3] = [OUTCOME, "diagnosis", "backup_run"];

/// What a node keeps for its system at least, whatever it says it offers.
const NODE_KEEPS: i64 = 512 << 20;

/// The kinds of what runs, or may, for a workload. Their rows are about it.
pub(crate) const PLACEMENT: &str = "placement";
pub(crate) const INSTANCE: &str = "instance";
/// The kind that fixes a volume on a node. A row of it is about the volume.
const VOLUME_NODE: &str = "volume_node";

/// A decision as its controller's shell proposes it.
#[derive(Clone, Debug)]
pub struct Decision {
    pub controller: String,
    /// The revision of its declaration the controller ran under.
    pub declared: u64,
    pub tenant: Id,
    /// The declared object the rows are about; None for one about none, such as a node's session.
    pub target: Option<Id>,
    pub reason: String,
    /// The index it read the store at.
    pub read_at: Index,
    /// Every object it was decided from, at the revision read; 0 for one that was not there.
    pub reads: Vec<Read>,
    pub rows: Vec<DecisionRow>,
    /// The controller's own secrets that this makes a version of, in the entry that writes the
    /// rows. A field of a row that holds a number names one's as `{"own": NAME}`.
    pub own: Vec<Own>,
}

/// One row of a decision. `fields` are by name, in the form a person writes; a field copied from
/// the target is filled here, from the target as it is, and never given.
#[derive(Clone, Debug, PartialEq)]
pub enum DecisionRow {
    /// `about` is what the row is about, when that is not the decision's target but an object the
    /// target refers to, such as a volume of the workload that is placed.
    Insert { id: Id, kind: String, name: String, about: Option<Id>, fields: Map<String, Json> },
    /// The fields that change, and the revision the row was read at.
    Update { id: Id, prev: u64, fields: Map<String, Json> },
    End { id: Id, prev: u64 },
}

impl DecisionRow {
    fn id(&self) -> Id {
        match self {
            DecisionRow::Insert { id, .. } | DecisionRow::Update { id, .. } | DecisionRow::End { id, .. } => *id,
        }
    }
}

/// Why a decision was not written: a code and a sentence. D0101 means the controller reads again
/// and decides anew.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Refused {
    pub code: &'static str,
    pub message: String,
}

fn no<T>(code: &'static str, message: String) -> Result<T, Refusal> {
    Err(Refusal::Rule(Refused { code, message }))
}

/// A refusal by a rule, or a read that failed.
pub(crate) enum Refusal {
    Rule(Refused),
    Fault(String),
}

impl From<String> for Refusal {
    fn from(e: String) -> Refusal {
        Refusal::Fault(e)
    }
}

/// One row as it will be written: its kind, the row before, its operation and the values after.
pub(crate) struct Made {
    krow: Rc<Row>,
    def: Rc<KindDef>,
    cur: Option<Row>,
    pub op: RowOp,
}

impl Made {
    /// A value after the row, or before it.
    fn value(&self, name: &str, after: bool) -> Value {
        let Some(f) = self.def.field(name) else { return Value::Absent };
        let before = self.cur.as_ref().and_then(|c| c.fields.get(&f.id));
        self.def.read(f, if after { self.op.set.get(&f.id).or(before) } else { before })
    }
}

/// What a decision comes to of the controller's own secrets.
#[derive(Default)]
pub(crate) struct Values {
    /// The versions that are to be made before its entry, in their order.
    pub made: Vec<secrets::Made>,
    /// Those that its entry records as destroyed.
    pub gone: Vec<(Id, u64)>,
}

/// Evaluates a decision at one read point into the entry that writes it, and what is to be done with
/// values before and after it.
pub(crate) fn evaluate(c: &Catalog<'_>, vault: &dyn Vault, d: &Decision, ms: i64) -> Result<(Proposal, Values), Refusal> {
    if d.rows.is_empty() && d.own.is_empty() || d.reason.is_empty() || d.reason.len() > MAX_REASON {
        return no(FORM, format!("a decision writes at least one row and gives a reason of 1 to {MAX_REASON} bytes"));
    }
    if d.rows.len() + d.own.len() > MAX_CHANGES || d.reads.len() > MAX_CHANGES {
        return no(TOO_MANY, format!("a decision writes at most {MAX_CHANGES} rows and names at most {MAX_CHANGES} objects read"));
    }
    let point = c.reader().point();
    let (actor, writes) = declared(c, d, point.index)?;

    // What it was decided from is as it was read.
    for r in &d.reads {
        let now = c.get(r.id)?.map_or(0, |row| row.rev);
        if now != r.rev {
            return no(STALE, format!("object {} is at revision {now}, and the decision was made from {}", id_text(r.id), r.rev));
        }
    }

    let target = match d.target {
        Some(id) => match c.get(id)? {
            Some(t) if t.class == Class::Declared && t.tenant == d.tenant => Some(t),
            Some(_) | None => return no(TARGET, format!("the target {} is not a declared object of the decision's tenant", id_text(id))),
        },
        None => None,
    };
    let (mut made, values) = own_secrets(c, vault, d, actor, ms)?;
    let numbers: BTreeMap<&str, u64> = d.own.iter().zip(&values.made).map(|(own, v)| (own.name.as_str(), v.version)).collect();
    let mut refs = Vec::new();
    let mut seen = HashSet::new();
    for row in &d.rows {
        if !seen.insert(row.id()) {
            return no(codes::TWICE, format!("the decision writes the object {} twice", id_text(row.id())));
        }
        let about = match row {
            DecisionRow::Insert { about: Some(id), .. } => Some(referred(c, d, *id)?),
            DecisionRow::Insert { about: None, .. } | DecisionRow::Update { .. } | DecisionRow::End { .. } => None,
        };
        let target = about.as_ref().or(target.as_ref());
        let m = one(c, d, row, target, actor, &numbers)?;
        if !writes.contains(&m.krow.name) {
            return no(UNDECLARED, format!("controller {} does not declare that it writes {}", d.controller, m.krow.name));
        }
        refs.extend(references(c, d, &m, target)?);
        made.push(m);
    }
    room(c, &made, &refs)?;
    group(c, &made, &refs)?;
    ends(c, &made)?;

    let entry = Proposal {
        base: Some(point.change),
        generation: Gen(1),
        tenant: d.tenant,
        actor,
        body: Body::Decision {
            id: Fresh { ms }.fresh(),
            target: d.target,
            reason: d.reason.clone(),
            read_at: d.read_at,
            reads: d.reads.clone(),
            declared: d.declared,
        },
        request: None,
        rows: made.into_iter().map(|m| m.op).collect(),
        refs,
    };
    Ok((entry, values))
}

/// The rows of the controller's own secrets, each with one version more, and those versions.
fn own_secrets(c: &Catalog<'_>, vault: &dyn Vault, d: &Decision, actor: Id, ms: i64) -> Result<(Vec<Made>, Values), Refusal> {
    let (mut rows, mut values) = (Vec::new(), Values::default());
    for (n, own) in d.own.iter().enumerate() {
        if d.tenant != c.root {
            return no(FORM, format!("the controller's own secret {} is in the root, and the decision is about another tenant", own.name));
        }
        if d.own.iter().take(n).any(|other| other.name == own.name) {
            return no(codes::TWICE, format!("the decision makes two versions of the secret {}", own.name));
        }
        let OwnVersion { cur, version, before, fields, gone } = secrets::own_version(c, vault, own, &d.controller, actor, ms)?;
        let row = match cur {
            Some(cur) => {
                let (krow, def) = c.kind_of(&cur)?;
                changed(krow, def, cur, &fields, &BTreeSet::new())?
            }
            None => {
                let krow = c.kind_row(c.root, secrets::KIND)?.ok_or_else(|| "there is no secret kind".to_owned())?;
                let def = c.def(&krow)?;
                let values = stated(secrets::KIND, &def, &fields).map_err(|bad| first(secrets::KIND, &own.name, bad))?;
                inserted(Rc::new(krow), def, Fresh { ms }.fresh(), d.tenant, &own.name, actor, None, values)
            }
        };
        values.gone.extend(gone.into_iter().map(|n| (row.op.id, n)));
        values.made.push(secrets::Made { tenant: d.tenant, secret: row.op.id, version, before, carried: Vec::new(), again: false });
        rows.push(row);
    }
    Ok((rows, values))
}

/// The controller's actor and the kinds it writes, when the decision's cause can be.
fn declared(c: &Catalog<'_>, d: &Decision, now: Index) -> Result<(Id, Vec<String>), Refusal> {
    let (Some(ck), Some(ak)) = (c.kind_row(c.root, CONTROLLER)?, c.kind_row(c.root, "actor")?) else {
        return no(CAUSE, "the store has no controllers".into());
    };
    let (Some(decl), Some(actor)) = (c.find(c.root, ck.id, &d.controller)?, c.find(c.root, ak.id, &actor_name(&d.controller))?) else {
        return no(CAUSE, format!("there is no controller {}", d.controller));
    };
    if decl.rev != d.declared {
        return no(CAUSE, format!("the declaration of {} is at revision {}, and the controller ran under {}", d.controller, decl.rev, d.declared));
    }
    if d.read_at > now {
        return no(CAUSE, format!("it was decided at index {}, and the store is at {}", d.read_at.0, now.0));
    }
    Ok((actor.id, Declaration::of(&d.controller, &*c.def(&ck)?, &decl.fields)?.writes))
}

/// A declared object that the decision's target refers to, which one of its rows may be about.
fn referred(c: &Catalog<'_>, d: &Decision, id: Id) -> Result<Row, Refusal> {
    let refs = d.target.map(|t| refs_from(c, t)).transpose()?.unwrap_or_default();
    match c.get(id)? {
        Some(r) if r.class == Class::Declared && r.tenant == d.tenant && refs.iter().any(|x| x.r.target == Some(id)) => Ok(r),
        Some(_) | None => no(TARGET, format!("a row is about {}, which the decision's target does not refer to", id_text(id))),
    }
}

/// Whether a text is a decision row's name: an object's name, or one with `/`, `.` and `_` in it,
/// such as `api/0.3`.
fn row_name(s: &str) -> bool {
    let plain = |b: u8| b.is_ascii_lowercase() || b.is_ascii_digit();
    s.len() <= 253 && s.bytes().next().is_some_and(plain) && s.bytes().all(|b| plain(b) || matches!(b, b'.' | b'/' | b'_' | b'-'))
}

/// One row checked against its kind, its writer and the revision it was decided from. `numbers` are
/// those of the versions that the decision makes of the controller's own secrets.
fn one(c: &Catalog<'_>, d: &Decision, row: &DecisionRow, target: Option<&Row>, actor: Id, numbers: &BTreeMap<&str, u64>) -> Result<Made, Refusal> {
    match row {
        DecisionRow::Insert { id, kind, name, about: _, fields } => {
            let krow = c.kind_row(c.root, kind)?;
            let Some((krow, def)) = krow.map(|k| c.def(&k).map(|d| (k, d))).transpose()? else {
                return no("P0202", format!("there is no kind {kind:?}"));
            };
            if def.class != Class::Decision {
                return no(FORM, format!("{kind} is not a decision kind, and a controller writes no other"));
            }
            if def.root_only && d.tenant != c.root {
                return no("P0209", format!("objects of the kind {kind} live only in the root tenant"));
            }
            if !row_name(name) {
                return no(codes::NAME, format!("{name:?} is not a decision row's name"));
            }
            if c.get(*id)?.is_some() {
                return no(codes::TWICE, format!("the identity {} is used", id_text(*id)));
            }
            if c.find(d.tenant, krow.id, name)?.is_some() {
                return no(STALE, format!("there is a {kind} {name} already"));
            }
            if let Some(t) = target
                && t.state != State::Live
                && kind != OUTCOME
            {
                return no(TARGET, format!("{} is deleted, and nothing new is decided about it", t.name));
            }
            let copied = copied(c, &def, kind, target)?;
            let given = given(&def, kind, fields, &copied, numbers)?;
            let mut values = stated(kind, &def, &given).map_err(|bad| first(kind, name, bad))?;
            values.extend(copied);
            Ok(inserted(Rc::new(krow), def, *id, d.tenant, name, actor, target.map(|t| t.id), values))
        }
        DecisionRow::Update { id, prev, fields } => {
            let (krow, def, cur) = held(c, d, *id, *prev, actor, false)?;
            let fields = given(&def, &krow.name, fields, &copied_ids(&def), numbers)?;
            let others = others(c, &def, &cur, &fields)?;
            changed(krow, def, cur, &fields, &others)
        }
        DecisionRow::End { id, prev } => {
            let (krow, def, cur) = held(c, d, *id, *prev, actor, true)?;
            let op = RowOp { op: Op::Tombstone, rev: cur.rev + 1, prev: cur.rev, writer: actor, ..like(&cur) };
            Ok(Made { krow, def, cur: Some(cur), op })
        }
    }
}

/// A new row with these values, and the default of every other field.
#[expect(clippy::too_many_arguments, reason = "what a row is")]
fn inserted(krow: Rc<Row>, def: Rc<KindDef>, id: Id, tenant: Id, name: &str, writer: Id, target: Option<Id>, mut values: BTreeMap<FieldId, Value>) -> Made {
    let mut written = Written::default();
    for f in &def.fields {
        if let (false, Some(v)) = (values.contains_key(&f.id), &f.default) {
            values.insert(f.id, v.clone());
            written.defaulted.insert(f.id);
        }
    }
    let mut set: Fields = values.iter().filter(|(_, v)| **v != Value::Absent).map(|(id, v)| (*id, encode(v))).collect();
    crate::shapes::set_record(&written, &Fields::new(), &mut set, &mut Fields::new());
    let op = RowOp {
        op: Op::Insert,
        id,
        tenant,
        kind: krow.id,
        kind_rev: krow.rev,
        class: def.class,
        name: name.to_owned(),
        rev: 1,
        prev: 0,
        writer,
        target,
        set,
        old: Fields::new(),
    };
    Made { krow, def, cur: None, op }
}

/// The given fields of a row whose names mean other objects by now than those the row refers to: the
/// first was deleted, and another has its name.
fn others(c: &Catalog<'_>, def: &KindDef, cur: &Row, fields: &Map<String, Json>) -> Result<BTreeSet<FieldId>, String> {
    let given: BTreeSet<FieldId> = fields.keys().filter_map(|name| def.field(name)).filter(|f| refers(f)).map(|f| f.id).collect();
    let mut out = BTreeSet::new();
    if given.is_empty() {
        return Ok(out);
    }
    for r in refs_from(c, cur.id)?.into_iter().filter(|r| given.contains(&r.field)) {
        if c.find(r.r.tenant, r.r.kind, &r.r.name)?.map(|now| now.id) != r.r.target {
            out.insert(r.field);
        }
    }
    Ok(out)
}

fn refers(f: &SubField) -> bool {
    let mut paths = Vec::new();
    ref_paths(&f.ty, "", &mut paths);
    !paths.is_empty()
}

fn refs_from(c: &Catalog<'_>, id: Id) -> Result<Vec<RefRow>, String> {
    c.reader().refs_from(id).map_err(|e| format!("the store's read failed: {e:?}"))
}

/// A row with these fields changed. `others` are written also where their text stays the same.
pub(crate) fn changed(krow: Rc<Row>, def: Rc<KindDef>, cur: Row, fields: &Map<String, Json>, others: &BTreeSet<FieldId>) -> Result<Made, Refusal> {
    let mut set = Fields::new();
    let mut old = Fields::new();
    let mut written = Written::of(&cur.fields);
    for (name, x) in fields {
        let Some(f) = def.field(name) else {
            return no(codes::UNKNOWN, format!("the kind {} has no field {name:?}", krow.name));
        };
        let v = if x.is_null() && !f.required { Value::Absent } else { convert(&f.ty, x).map_err(|b| rule(b.code, format!("{} {}.{name}: {}", krow.name, cur.name, b.msg)))? };
        let was = def.read(f, cur.fields.get(&f.id));
        if v != was || others.contains(&f.id) {
            set.insert(f.id, encode(&v));
            old.insert(f.id, encode(&was));
        }
        written.defaulted.remove(&f.id);
    }
    crate::shapes::set_record(&written, &cur.fields, &mut set, &mut old);
    if set.is_empty() {
        return no(FORM, format!("the update of {} {} changes nothing", krow.name, cur.name));
    }
    let op = RowOp { op: Op::Update, kind_rev: krow.rev, rev: cur.rev + 1, prev: cur.rev, set, old, ..like(&cur) };
    Ok(Made { krow, def, cur: Some(cur), op })
}

fn like(cur: &Row) -> RowOp {
    RowOp {
        op: Op::Update,
        id: cur.id,
        tenant: cur.tenant,
        kind: cur.kind,
        kind_rev: cur.kind_rev,
        class: cur.class,
        name: cur.name.clone(),
        rev: cur.rev,
        prev: cur.rev,
        writer: cur.writer,
        target: cur.target,
        set: Fields::new(),
        old: Fields::new(),
    }
}

fn rule(code: &'static str, message: String) -> Refusal {
    Refusal::Rule(Refused { code, message })
}

fn first(kind: &str, name: &str, bad: Vec<ng_kinds::FieldBad>) -> Refusal {
    let (code, field, msg) = bad.into_iter().next().unwrap_or((FORM, String::new(), "it does not fit its kind".into()));
    rule(code, format!("{kind} {name}.{field}: {msg}"))
}

/// The row an update or an end names: live, of the decision's tenant and controller, and at the
/// revision it was decided from. One declared kind may be ended by a controller that wrote none of
/// it, and not changed ([`ENDS`]).
fn held(c: &Catalog<'_>, d: &Decision, id: Id, prev: u64, actor: Id, ends: bool) -> Result<(Rc<Row>, Rc<KindDef>, Row), Refusal> {
    let found = c.get(id)?.filter(|r| r.tenant == d.tenant).map(|r| c.kind_of(&r).map(|(k, def)| (k, def, r))).transpose()?;
    let excepted = |k: &Row| ends && k.tenant == c.root && (d.controller.as_str(), k.name.as_str()) == ENDS;
    let Some((krow, def, cur)) = found.filter(|(k, _, r)| r.class == Class::Decision || excepted(k)) else {
        return no(NO_OBJECT, format!("there is no decision row {} in the decision's tenant", id_text(id)));
    };
    if cur.writer != actor && !excepted(&krow) {
        let by = c.get(cur.writer)?.map(|w| w.name).unwrap_or_default();
        return no(WRITER, format!("the writer of {} {} is {by}", krow.name, cur.name));
    }
    if cur.rev != prev || cur.state != State::Live {
        return no(STALE, format!("{} {} is at revision {}, and the decision was made from {prev}", krow.name, cur.name, cur.rev));
    }
    Ok((krow, def, cur))
}

fn fact(copy: &str) -> (&str, &str) {
    copy.split_once('.').unwrap_or((copy, ""))
}

fn copied_ids(def: &KindDef) -> BTreeMap<FieldId, Value> {
    def.copies.iter().filter_map(|c| def.field(fact(c).1)).map(|f| (f.id, Value::Absent)).collect()
}

/// The facts a new row copies from its target, as the target holds them now, and the target's
/// revision beside them.
fn copied(c: &Catalog<'_>, def: &KindDef, kind: &str, target: Option<&Row>) -> Result<BTreeMap<FieldId, Value>, Refusal> {
    let mut out = BTreeMap::new();
    if def.copies.is_empty() {
        return Ok(out);
    }
    let Some(t) = target else { return no(TARGET, format!("a {kind} copies facts of its target, and the decision names none")) };
    let (tk, tdef) = c.kind_of(t)?;
    for copy in &def.copies {
        let (of, name) = fact(copy);
        if tk.name != of {
            return no(TARGET, format!("a {kind} copies facts of a {of}, and the target is a {}", tk.name));
        }
        let (Some(from), Some(to)) = (tdef.field(name), def.field(name)) else {
            return Err(Refusal::Fault(format!("the copied fact {copy} is not a field of both kinds")));
        };
        // By name, since the two kinds give a record's sub-fields identities of their own.
        let shown = display(&from.ty, &tdef.read(from, t.fields.get(&from.id)));
        let v = if shown.is_null() { Value::Absent } else { convert(&to.ty, &shown).map_err(|b| Refusal::Fault(format!("the copied fact {copy}: {}", b.msg)))? };
        out.insert(to.id, v);
    }
    if let Some(f) = def.field(&format!("{}_rev", tk.name)) {
        out.insert(f.id, Value::Str(ng_authz::rev_text(t.rev)));
    }
    Ok(out)
}

/// The fields a row gives, none of them one that is copied. One that holds a number may name the
/// version made here of a secret of the controller's own.
fn given(def: &KindDef, kind: &str, fields: &Map<String, Json>, copied: &BTreeMap<FieldId, Value>, numbers: &BTreeMap<&str, u64>) -> Result<Map<String, Json>, Refusal> {
    let mut out = fields.clone();
    for (name, v) in &mut out {
        let f = def.field(name);
        if f.is_some_and(|f| copied.contains_key(&f.id)) {
            return no(FORM, format!("{kind}.{name} is copied from the target, never given"));
        }
        if let (Some(Type::Int { .. }), Some(of)) = (f.map(|f| &f.ty), v["own"].as_str()) {
            let Some(n) = numbers.get(of) else { return no(FORM, format!("{kind}.{name} names the version made here of the secret {of}, and the decision makes none")) };
            *v = json!(n);
        }
    }
    Ok(out)
}

/// The references a row's own fields make: each is to a live object, and one to the kind of what
/// the row is about is to that. A copied fact's references stay facts, and hold nothing.
fn references(c: &Catalog<'_>, d: &Decision, m: &Made, target: Option<&Row>) -> Result<Vec<RefSet>, Refusal> {
    let mut out = Vec::new();
    if m.op.op == Op::Tombstone {
        return Ok(out);
    }
    let copied = copied_ids(&m.def);
    for f in m.def.fields.iter().filter(|f| m.op.set.contains_key(&f.id) && !copied.contains_key(&f.id)) {
        let v = m.value(&f.name, true);
        if let (Some(t), "target", Value::Str(s)) = (target, f.name.as_str(), &v)
            && *s != id_text(t.id)
        {
            return no(TARGET, format!("{} {}.target is {s}, not the decision's target", m.krow.name, m.op.name));
        }
        if !refers(f) {
            continue;
        }
        let mut uses = Vec::new();
        ref_uses(&f.ty, &v, 0, &mut uses);
        let mut refs = Vec::new();
        for u in uses {
            let tk = c.kind_row(d.tenant, &u.kind)?.ok_or_else(|| format!("the kind {} is missing", u.kind))?;
            let scope = c.ref_scope(d.tenant, &tk)?;
            let Some(to) = c.find(scope, tk.id, &u.name)?.filter(|to| target.is_none_or(|t| t.kind != tk.id || t.id == to.id)) else {
                return no(TARGET, format!("{} {}.{} names the {} {:?}, which is not there or is not the decision's target", m.krow.name, m.op.name, f.name, u.kind, u.name));
            };
            if u.kind == NODE && d.target != Some(to.id) && d.reads.iter().all(|r| r.id != to.id) {
                return no(STALE, format!("{} {} names node {}, which is not one that the decision was made from", m.krow.name, m.op.name, u.name));
            }
            refs.push(Ref { pos: u.pos, kind: tk.id, tenant: scope, name: u.name, target: Some(to.id), obligation: Obligation::BelongsTo });
        }
        if !refs.is_empty() || m.cur.is_some() {
            out.push(RefSet { from: m.op.id, field: f.id, refs });
        }
    }
    Ok(out)
}

/// The node that a row refers to after it is written, or before.
fn node_of(c: &Catalog<'_>, m: &Made, refs: &[RefSet], after: bool) -> Result<Option<Id>, String> {
    let Some(f) = m.def.field(NODE) else { return Ok(None) };
    if let Some(new) = refs.iter().find(|r| after && r.from == m.op.id && r.field == f.id) {
        return Ok(new.refs.first().and_then(|r| r.target));
    }
    Ok(if m.cur.is_some() { refs_from(c, m.op.id)?.into_iter().find(|r| r.field == f.id).and_then(|r| r.r.target) } else { None })
}

/// The node of a placement or an instance, and what it is charged for that row.
fn charge(c: &Catalog<'_>, m: &Made, refs: &[RefSet], after: bool) -> Result<Option<(Id, i64)>, String> {
    let Some(charge) = charged(c, &m.krow.name, |name| m.value(name, after))? else { return Ok(None) };
    Ok(node_of(c, m, refs, after)?.map(|node| (node, charge)))
}

/// What a node is charged for a row, whose fields are read by `of`. For a placement that is what its
/// controller worked out. An instance has a live one and adds nothing to it, until it is being
/// stopped: then it is charged what its last one was, until its node has nothing of it.
pub(crate) fn charged(c: &Catalog<'_>, kind: &str, of: impl Fn(&str) -> Value) -> Result<Option<i64>, String> {
    let figure = |charge| if let Value::Int(n) = charge { Some(n) } else { None };
    if kind == PLACEMENT {
        return Ok(figure(of("charge")));
    }
    let (true, Value::Str(state), Value::Str(last)) = (kind == INSTANCE, of("state"), of("placement")) else { return Ok(None) };
    let Some(last) = parse_id(&last).filter(|_| state == "stopped").map(|id| c.get(id)).transpose()?.flatten() else { return Ok(None) };
    Ok(figure(read(&c.kind_of(&last)?.1, &last, "charge")))
}

pub(crate) fn read(def: &KindDef, row: &Row, name: &str) -> Value {
    def.field(name).map_or(Value::Absent, |f| def.read(f, row.fields.get(&f.id)))
}

/// A placement gives its instance no less than was declared, and its node is charged no less than
/// what the instance may take: or a full node would have given what it has not.
fn sizes(m: &Made) -> Result<(), Refusal> {
    let figure = |name| if let Value::Int(n) = m.value(name, true) { Some(n) } else { None };
    match (figure("memory"), figure("limit"), figure("charge")) {
        (Some(memory), Some(limit), Some(charge)) if memory <= limit && limit <= charge => Ok(()),
        (memory, limit, charge) => no(FORM, format!("the placement {} has memory {memory:?}, limit {limit:?} and charge {charge:?}: each is given, and none is below the one before it", m.op.name)),
    }
}

/// A node is never charged more memory than it has, times what its object allows
/// (ADR 0014): what is placed or stops there at the turn's read point, and what the decision writes
/// and ends of it, is counted here and not by the controller, so two decisions made at once cannot
/// both take the last room.
fn room(c: &Catalog<'_>, made: &[Made], refs: &[RefSet]) -> Result<(), Refusal> {
    let mut moved: BTreeMap<Id, i64> = BTreeMap::new();
    for m in made.iter().filter(|m| [PLACEMENT, INSTANCE].contains(&m.krow.name.as_str()) && m.krow.tenant == c.root) {
        if let Some((node, n)) = charge(c, m, refs, false)?.filter(|_| m.cur.is_some()) {
            *moved.entry(node).or_default() -= n;
        }
        if m.op.op == Op::Tombstone {
            continue;
        }
        if m.krow.name == PLACEMENT {
            sizes(m)?;
        }
        if let Some((node, n)) = charge(c, m, refs, true)? {
            *moved.entry(node).or_default() += n;
        }
    }
    for (id, more) in moved.into_iter().filter(|(_, more)| *more > 0) {
        let node = live(c, id)?;
        let name = &node.name;
        let (held, limit) = node_room(c, &node)?;
        let Some(limit) = limit else { return no(STALE, format!("node {name} has not said what memory it has, so nothing is placed on it")) };
        if held.saturating_add(more) > limit {
            return no(STALE, format!("node {name} may be given {limit} bytes of memory and is charged {held}, and this decision asks {more} more"));
        }
    }
    Ok(())
}

/// A node's volume group is never given more than it has: what its node says is free, and the whole
/// of it less the size of every volume that is fixed there, made or not (ADR 0014).
fn group(c: &Catalog<'_>, made: &[Made], refs: &[RefSet]) -> Result<(), Refusal> {
    let mut asked: BTreeMap<Id, i64> = BTreeMap::new();
    for m in made.iter().filter(|m| m.op.op == Op::Insert && m.krow.name == VOLUME_NODE && m.krow.tenant == c.root) {
        let (Some(node), Some(volume)) = (node_of(c, m, refs, true)?, m.op.target) else { continue };
        let n = asked.entry(node).or_default();
        *n = n.saturating_add(takes(c, volume, None)?);
    }
    for (id, more) in asked {
        let node = live(c, id)?;
        let name = &node.name;
        let Some(left) = volumes_left(c, &node)? else { return no(STALE, format!("node {name} has no volume group, so no volume is put on it")) };
        if more > left {
            return no(STALE, format!("the volume group of node {name} may be given {left} bytes, and this decision asks {more}"));
        }
    }
    Ok(())
}

/// No copy is to go while a volume of its tenant is being made from a backup or of a copy: it may be the one
/// that this becomes of, or the only way back (ADR 0006). The controller sees to it, and may have read the
/// store before that was asked for.
fn ends(c: &Catalog<'_>, made: &[Made]) -> Result<(), Refusal> {
    let goes = |m: &&Made| m.op.op == Op::Update && m.krow.name == VOLUME_NODE && m.krow.tenant == c.root && m.value("state", true) == Value::Str("removing".into());
    for m in made.iter().filter(goes) {
        let volumes = c.kind_row(c.root, "volume")?.ok_or_else(|| "there is no kind volume".to_owned())?;
        for v in listed(c, m.op.tenant, volumes.id)? {
            let def = c.kind_of(&v)?.1;
            if read(&def, &v, "from_node") != Value::Str(String::new()) && !about(c, v.id, m.krow.id)?.iter().any(|row| is_there(&m.def, row)) {
                return no(STALE, format!("the volume {} is not restored yet, and no copy of its tenant goes before that", v.name));
            }
        }
    }
    Ok(())
}

/// Whether the store has it that a volume's data is there, by the row that says where it is.
fn is_there(def: &KindDef, row: &Row) -> bool {
    read(def, row, "contents") == Value::Str("existing".into())
}

/// What a volume takes of its group, by its declaration and the row that says where it is, if it has one.
/// One that is to become of a copy takes nothing beside it.
fn takes(c: &Catalog<'_>, volume: Id, at: Option<(&KindDef, &Row)>) -> Result<i64, String> {
    let of_copy = |v: Row| Ok::<bool, String>(matches!(read(&c.kind_of(&v)?.1, &v, "from_copy"), Value::Str(s) if !s.is_empty()));
    let has = |(def, row): (&KindDef, &Row)| is_there(def, row) || read(def, row, "state") != Value::Str("fixed".into());
    let waits = !at.is_some_and(has) && c.get(volume)?.map(of_copy).transpose()?.unwrap_or(false);
    if waits { Ok(0) } else { size(c, volume) }
}

/// What a node's volume group may still be given. None: it has none.
pub(crate) fn volumes_left(c: &Catalog<'_>, node: &Row) -> Result<Option<i64>, String> {
    let (mut fixed, mut has) = (0i64, None);
    for (kind, def, row) in on(c, node)? {
        if let (VOLUME_NODE, Some(volume)) = (kind.as_str(), row.target) {
            fixed = fixed.saturating_add(takes(c, volume, Some((&def, &row)))?);
        } else if kind == "node_facts" {
            let g = def.field("group").map_or(json!(null), |f| display(&f.ty, &def.read(f, row.fields.get(&f.id))));
            has = g["used"].as_i64().zip(g["free"].as_i64());
        }
    }
    Ok(has.map(|(used, free)| free.min(used.saturating_add(free).saturating_sub(fixed))))
}

/// A node that was not removed.
fn live(c: &Catalog<'_>, node: Id) -> Result<Row, Refusal> {
    match c.get(node)?.filter(|n| n.state == State::Live) {
        Some(node) => Ok(node),
        None => no(STALE, format!("the node {} was removed", id_text(node))),
    }
}

/// The size a volume declares. One that is deleted has it still, until its node has none of it.
fn size(c: &Catalog<'_>, volume: Id) -> Result<i64, String> {
    let Some(row) = c.get(volume)? else { return Ok(0) };
    let def = c.kind_of(&row)?.1;
    let Some(f) = def.field("size") else { return Ok(0) };
    Ok(if let Value::Int(n) = def.read(f, row.fields.get(&f.id)) { n } else { 0 })
}

/// Every live row of the root's kinds that refers to a node.
pub(crate) fn on(c: &Catalog<'_>, node: &Row) -> Result<Vec<(String, Rc<KindDef>, Row)>, String> {
    let (mut after, mut from) = (None, BTreeSet::new());
    loop {
        let p = c.reader().refs_to(node.id, Page { after: after.take(), limit: 0 }).map_err(|e| format!("the store's read failed: {e:?}"))?;
        from.extend(p.items.iter().map(|r| r.from));
        match p.next {
            Some(n) => after = Some(n),
            None => break,
        }
    }
    let mut out = Vec::new();
    for id in from {
        let Some(row) = c.get(id)?.filter(|r| r.state == State::Live) else { continue };
        let (k, def) = c.kind_of(&row)?;
        if k.tenant == c.root {
            out.push((k.name.clone(), def, row));
        }
    }
    Ok(out)
}

/// What a node is charged for what is placed or stops there, and the most it may be given: None for a
/// node that has not reported its memory.
fn node_room(c: &Catalog<'_>, node: &Row) -> Result<(i64, Option<i64>), String> {
    let (_, ndef) = c.kind_of(node)?;
    let mut held = 0i64;
    let mut facts: Option<Row> = None;
    for (kind, def, row) in on(c, node)? {
        if let Some(n) = charged(c, &kind, |name| read(&def, &row, name))? {
            held = held.saturating_add(n);
        } else if kind == PLACEMENT {
            return Err(format!("the placement {} does not say what it is charged", row.name));
        } else if kind == "node_facts" && facts.as_ref().is_none_or(|f| f.index < row.index) {
            facts = Some(row);
        }
    }
    let Some(facts) = facts else { return Ok((held, None)) };
    let (_, fdef) = c.kind_of(&facts)?;
    let memory = fdef.field("memory").map_or(json!(null), |f| display(&f.ty, &fdef.read(f, facts.fields.get(&f.id))));
    let (Some(offered), Some(kept)) = (memory["offered"].as_i64(), memory["kept"].as_i64()) else { return Ok((held, None)) };
    let offered = offered.min(offered.saturating_add(kept).saturating_sub(NODE_KEEPS)).max(0);
    let allow = ndef.field("memory_overcommit").map_or(Value::Absent, |f| ndef.read(f, node.fields.get(&f.id)));
    let tenths = if let Value::Str(s) = &allow { s.replace('.', "").parse::<i64>().unwrap_or(10) } else { 10 };
    Ok((held, Some(offered.saturating_mul(tenths) / 10)))
}
