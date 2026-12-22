//! A controller's decision (ADR 0030): rows of decision kinds, checked in the turn against what the
//! controller declared, what it read, and what the nodes have. A controller runs in this process
//! and holds no token, so no route leads here; its writer is its own actor.
//!
//! The rules, in the order they are asked: the declaration (D0109, D0108), the objects it read
//! (D0101), its target and rows (D0102, D0103, D0101 for a row that moved), and the memory of
//! every node a placement is on (D0101). A decision with a refusal writes nothing.

use crate::release::actor_name;
use crate::{Fresh, Ids};
use ng_authz::{Catalog, id_text};
use ng_kinds::{CONTROLLER, Declaration, KindDef, Value, Written, codes, convert, display, encode, ref_paths, refs as ref_uses, stated};
use ng_model::{Body, Class, FieldId, Fields, Gen, Id, Index, Obligation, Op, Page, Proposal, Read, Ref, RefSet, Row, RowOp, State};
use serde_json::{Map, Value as Json, json};
use std::collections::{BTreeMap, BTreeSet, HashSet};
use std::rc::Rc;

/// An object or a node's room is not as the decision read it.
const STALE: &str = "D0101";
/// The target is not a live object of the decision's tenant, or a row names another.
const TARGET: &str = "D0102";
/// A row another controller wrote.
const WRITER: &str = "D0103";
/// A row of a kind the controller did not declare it writes.
const UNDECLARED: &str = "D0108";
/// The cause: no such controller, another revision of its declaration, or a read point ahead of
/// the store.
const CAUSE: &str = "D0109";
/// A decision of no form: no rows, or a reason too long.
const FORM: &str = "P0203";
const NO_OBJECT: &str = "P0205";
const TOO_MANY: &str = "P0602";

const MAX_REASON: usize = 1024;
/// The most rows a decision writes, and the most objects it names as read.
const MAX_ROWS: usize = 1000;

/// What an instance is charged beside its declared memory: its sandbox and supervisor.
const PER_INSTANCE: i64 = 32 << 20;
/// What a node keeps for its system at least, whatever it says it offers.
const NODE_KEEPS: i64 = 512 << 20;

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
}

/// One row of a decision. `fields` are by name, in the form a person writes; a field copied from
/// the target is filled here, from the target as it is, and never given.
#[derive(Clone, Debug)]
pub enum DecisionRow {
    Insert { id: Id, kind: String, name: String, fields: Map<String, Json> },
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
struct Made {
    krow: Row,
    def: Rc<KindDef>,
    cur: Option<Row>,
    op: RowOp,
}

impl Made {
    /// A value after the row, or before it.
    fn value(&self, name: &str, after: bool) -> Value {
        let Some(f) = self.def.field(name) else { return Value::Absent };
        let before = self.cur.as_ref().and_then(|c| c.fields.get(&f.id));
        self.def.read(f, if after { self.op.set.get(&f.id).or(before) } else { before })
    }
}

/// Evaluates a decision at one read point into the entry that writes it.
pub(crate) fn evaluate(c: &Catalog<'_>, d: &Decision, ms: i64) -> Result<Proposal, Refusal> {
    if d.rows.is_empty() || d.reason.is_empty() || d.reason.len() > MAX_REASON {
        return no(FORM, format!("a decision writes at least one row and gives a reason of 1 to {MAX_REASON} bytes"));
    }
    if d.rows.len() > MAX_ROWS || d.reads.len() > MAX_ROWS {
        return no(TOO_MANY, format!("a decision writes at most {MAX_ROWS} rows and names at most {MAX_ROWS} objects read"));
    }
    let point = c.reader().point();
    let (actor, writes) = declared(c, d, point.index)?;

    // What it was decided from is as it was read. The one break of A4 (`break-readset`) takes
    // this out: a decision then lands on objects that changed after it was made.
    #[cfg(not(feature = "break-readset"))]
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
    let mut made = Vec::new();
    let mut refs = Vec::new();
    let mut seen = HashSet::new();
    for row in &d.rows {
        if !seen.insert(row.id()) {
            return no(codes::TWICE, format!("the decision writes the object {} twice", id_text(row.id())));
        }
        let m = one(c, d, row, target.as_ref(), actor)?;
        if !writes.contains(&m.krow.name) {
            return no(UNDECLARED, format!("controller {} does not declare that it writes {}", d.controller, m.krow.name));
        }
        refs.extend(references(c, d, &m, target.as_ref())?);
        made.push(m);
    }
    room(c, &made)?;

    Ok(Proposal {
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
        resolves: Vec::new(),
    })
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

/// Whether a text is a decision row's name: an object's name, or one with `/`, `.` and `_` in it,
/// such as `api/0.3`.
fn row_name(s: &str) -> bool {
    let plain = |b: u8| b.is_ascii_lowercase() || b.is_ascii_digit();
    s.len() <= 253 && s.bytes().next().is_some_and(plain) && s.bytes().all(|b| plain(b) || matches!(b, b'.' | b'/' | b'_' | b'-'))
}

/// One row checked against its kind, its writer and the revision it was decided from.
fn one(c: &Catalog<'_>, d: &Decision, row: &DecisionRow, target: Option<&Row>, actor: Id) -> Result<Made, Refusal> {
    match row {
        DecisionRow::Insert { id, kind, name, fields } => {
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
            {
                return no(TARGET, format!("{} is deleted, and nothing new is decided about it", t.name));
            }
            let copied = copied(c, &def, kind, target)?;
            let given = own(&def, kind, fields, &copied)?;
            let mut values = stated(kind, &def, &given).map_err(|bad| first(kind, name, bad))?;
            values.extend(copied);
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
                id: *id,
                tenant: d.tenant,
                kind: krow.id,
                kind_rev: krow.rev,
                class: def.class,
                name: name.clone(),
                rev: 1,
                prev: 0,
                writer: actor,
                target: d.target,
                set,
                old: Fields::new(),
            };
            Ok(Made { krow, def, cur: None, op })
        }
        DecisionRow::Update { id, prev, fields } => {
            let (krow, def, cur) = held(c, d, *id, *prev, actor)?;
            let changed = own(&def, &krow.name, fields, &copied_ids(&def))?;
            let mut set = Fields::new();
            let mut old = Fields::new();
            let mut written = Written::of(&cur.fields);
            for (name, x) in &changed {
                let Some(f) = def.field(name) else {
                    return no(codes::UNKNOWN, format!("the kind {} has no field {name:?}", krow.name));
                };
                let v = if x.is_null() && !f.required { Value::Absent } else { convert(&f.ty, x).map_err(|b| rule(b.code, format!("{} {}.{name}: {}", krow.name, cur.name, b.msg)))? };
                let was = def.read(f, cur.fields.get(&f.id));
                if v != was {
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
        DecisionRow::End { id, prev } => {
            let (krow, def, cur) = held(c, d, *id, *prev, actor)?;
            let op = RowOp { op: Op::Tombstone, rev: cur.rev + 1, prev: cur.rev, ..like(&cur) };
            Ok(Made { krow, def, cur: Some(cur), op })
        }
    }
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
/// revision it was decided from.
fn held(c: &Catalog<'_>, d: &Decision, id: Id, prev: u64, actor: Id) -> Result<(Row, Rc<KindDef>, Row), Refusal> {
    let Some(cur) = c.get(id)?.filter(|r| r.class == Class::Decision && r.tenant == d.tenant) else {
        return no(NO_OBJECT, format!("there is no decision row {} in the decision's tenant", id_text(id)));
    };
    let (krow, def) = c.kind_of(&cur)?;
    if cur.writer != actor {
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

/// The fields a row gives, none of them one that is copied.
fn own(def: &KindDef, kind: &str, fields: &Map<String, Json>, copied: &BTreeMap<FieldId, Value>) -> Result<Map<String, Json>, Refusal> {
    match fields.keys().find(|k| def.field(k).is_some_and(|f| copied.contains_key(&f.id))) {
        Some(k) => no(FORM, format!("{kind}.{k} is copied from the target, never given")),
        None => Ok(fields.clone()),
    }
}

/// The references a row's own fields make: each is to a live object, and one to the target's kind
/// is to the target. A copied fact's references stay facts, and hold nothing.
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
        let mut paths = Vec::new();
        ref_paths(&f.ty, "", &mut paths);
        if paths.is_empty() {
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
            refs.push(Ref { pos: u.pos, kind: tk.id, tenant: scope, name: u.name, target: Some(to.id), obligation: Obligation::BelongsTo });
        }
        if !refs.is_empty() || m.cur.is_some() {
            out.push(RefSet { from: m.op.id, field: f.id, refs });
        }
    }
    Ok(out)
}

/// A placement's node and what it is charged there: its declared memory and a fixed part.
fn charge(m: &Made, after: bool) -> Option<(String, i64)> {
    match (m.value("node", after), m.value("memory", after)) {
        (Value::Str(node), Value::Int(memory)) => Some((node, memory.saturating_add(PER_INSTANCE))),
        _ => None,
    }
}

/// A node is never given more declared memory than it has, times what its object allows
/// (ADR 0014): the placements there are at the turn's read point, and those the decision writes
/// and ends, are counted here and not by the controller, so two decisions made at once cannot both
/// take the last room.
fn room(c: &Catalog<'_>, made: &[Made]) -> Result<(), Refusal> {
    let mut moved: BTreeMap<String, i64> = BTreeMap::new();
    for m in made.iter().filter(|m| m.krow.name == "placement" && m.krow.tenant == c.root) {
        if let Some((node, n)) = charge(m, false).filter(|_| m.cur.is_some()) {
            *moved.entry(node).or_default() -= n;
        }
        if let Some((node, n)) = charge(m, true).filter(|_| m.op.op != Op::Tombstone) {
            *moved.entry(node).or_default() += n;
        }
    }
    for (name, more) in moved.into_iter().filter(|(_, more)| *more > 0) {
        let nk = c.kind_row(c.root, "node")?.ok_or_else(|| "there is no node kind".to_owned())?;
        let Some(node) = c.find(c.root, nk.id, &name)? else { return no(TARGET, format!("there is no node {name}")) };
        let (held, limit) = node_room(c, &nk, &node)?;
        let Some(limit) = limit else { return no(STALE, format!("node {name} has not said what memory it has, so nothing is placed on it")) };
        if held.saturating_add(more) > limit {
            return no(STALE, format!("node {name} may be given {limit} bytes of declared memory and holds {held}, and this decision asks {more} more"));
        }
    }
    Ok(())
}

/// What a node's live placements are charged, and the most it may be given: None for a node that
/// has not reported its memory.
fn node_room(c: &Catalog<'_>, nk: &Row, node: &Row) -> Result<(i64, Option<i64>), String> {
    let ndef = c.def(nk)?;
    let mut held = 0i64;
    let mut facts: Option<Row> = None;
    let mut after = None;
    let mut from: BTreeSet<Id> = BTreeSet::new();
    loop {
        let p = c.reader().refs_to(node.id, Page { after: after.take(), limit: 0 }).map_err(|e| format!("the store's read failed: {e:?}"))?;
        from.extend(p.items.iter().map(|r| r.from));
        match p.next {
            Some(n) => after = Some(n),
            None => break,
        }
    }
    for id in from {
        let Some(row) = c.get(id)?.filter(|r| r.state == State::Live) else { continue };
        let (k, def) = c.kind_of(&row)?;
        if k.tenant != c.root {
            continue;
        }
        if k.name == "placement" {
            let memory = def.field("memory").map_or(Value::Absent, |f| def.read(f, row.fields.get(&f.id)));
            if let Value::Int(n) = memory {
                held = held.saturating_add(n).saturating_add(PER_INSTANCE);
            }
        } else if k.name == "node_facts" && facts.as_ref().is_none_or(|f| f.index < row.index) {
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
