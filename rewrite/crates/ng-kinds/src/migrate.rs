//! A kind's migration steps (ADR 0002): read from a kind object, checked against the two
//! definitions they lie between, run on a value, and run on an input written in an older shape.
//!
//! A step is data, stored on the kind revision it made. `rename` keeps the field's identity, so
//! it rewrites no object; `convert` changes a field's type, a value that does not convert taking
//! the step's fallback. The steps `default` and `drop` are not built.

use crate::codes;
use crate::kind::{KindBad, KindDef, kb};
use crate::types::{Room, SubField, Type, convert, convert_filling, display, ref_paths, type_json};
use crate::value::Value;
use ng_model::FieldId;
use serde_json::{Map, Value as Json, json};
use std::collections::BTreeMap;

/// One step of a kind's migration.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Step {
    /// The field `field` of the older revision is `to` in the newer.
    Rename { field: String, to: String },
    /// The field's values take its new type, or the fallback.
    Convert { field: String, fallback: Json },
}

impl Step {
    /// The field a convert step names.
    pub fn converts(&self) -> Option<&str> {
        match self {
            Step::Convert { field, .. } => Some(field),
            Step::Rename { .. } => None,
        }
    }
}

/// Reads a kind object's `migration`: a list of steps, or nothing.
pub fn parse_steps(j: &Json) -> Result<Vec<Step>, KindBad> {
    if j.is_null() {
        return Ok(Vec::new());
    }
    let Some(list) = j.as_array() else { return Err(kb(codes::TYPE, "migration", "migration is a list of steps".into())) };
    let mut out = Vec::new();
    for step in list {
        let text = |k: &str| step.get(k).and_then(Json::as_str).map(str::to_owned);
        let needs = |what: &str| kb(codes::REQUIRED, "migration", format!("a migration step needs {what}"));
        let (Some(op), Some(field)) = (text("step"), text("field")) else { return Err(needs("step and field")) };
        out.push(match op.as_str() {
            "rename" => Step::Rename { field, to: text("to").ok_or_else(|| needs("to, the field's new name, for a rename"))? },
            "convert" => Step::Convert { field, fallback: step.get("fallback").cloned().unwrap_or(Json::Null) },
            other => return Err(kb(codes::NOT_BUILT, "migration", format!("the migration step {other:?} is not built in this release"))),
        });
    }
    Ok(out)
}

pub fn steps_json(steps: &[Step]) -> Json {
    let one = |s: &Step| match s {
        Step::Rename { field, to } => json!({"step": "rename", "field": field, "to": to}),
        Step::Convert { field, fallback } => json!({"step": "convert", "field": field, "fallback": fallback}),
    };
    Json::Array(steps.iter().map(one).collect())
}

/// Steps in words, for a warning.
pub fn describe_steps(steps: &[Step]) -> String {
    let one = |s: &Step| match s {
        Step::Rename { field, to } => format!("rename {field} to {to}"),
        Step::Convert { field, .. } => format!("convert {field}"),
    };
    steps.iter().map(one).collect::<Vec<_>>().join(", ")
}

/// Checks each step against the kind before and the fields after, fallbacks included though no
/// object may need one: one step for a field, each naming a field both sides hold.
pub(crate) fn check_steps(steps: &[Step], old: &KindDef, new: &[SubField], out: &mut Vec<KindBad>) {
    let mut seen: Vec<FieldId> = Vec::new();
    for s in steps {
        let mut bad = |msg: String| out.push(kb(codes::STEP, "migration", format!("{}: {msg}", describe_steps(std::slice::from_ref(s)))));
        let id = match s {
            Step::Rename { field, to } => {
                let Some(f) = old.field(field) else {
                    bad(format!("the kind has no field {field}"));
                    continue;
                };
                if old.field(to).is_some_and(|o| o.id != f.id) {
                    bad(format!("{to} is the name of another field"));
                    continue;
                }
                if !new.iter().any(|n| n.id == f.id && n.name == *to) {
                    bad(format!("the new revision has no field {to} with the identity of {field}, {}", f.id.0));
                    continue;
                }
                f.id
            }
            Step::Convert { field, fallback } => {
                let both = new.iter().find(|n| n.name == *field).and_then(|n| Some((old.by_id(n.id)?, n)));
                let Some((o, n)) = both else {
                    bad("a convert names a field both revisions have".into());
                    continue;
                };
                let mut refs = Vec::new();
                ref_paths(&o.ty, "", &mut refs);
                ref_paths(&n.ty, "", &mut refs);
                if !refs.is_empty() {
                    bad("the field holds references, and a reference is not converted".into());
                    continue;
                }
                if let Err(b) = convert(&n.ty, fallback) {
                    bad(format!("its fallback {}", b.msg));
                    continue;
                }
                n.id
            }
        };
        if seen.contains(&id) {
            bad("the field has another step: a field takes one".into());
        }
        seen.push(id);
    }
}

/// A value converted to a field's new type by a convert step: a number or boolean to its text,
/// a text to a number, else the JSON form converted as written, else the step's fallback. The
/// caller looks at `room` after: with none left the answer may be no more than an absent value.
pub fn convert_value(old_ty: &Type, new_ty: &Type, old: &Value, fallback: &Json, room: &mut Room) -> Value {
    if *old == Value::Absent {
        return Value::Absent;
    }
    let shown = display(old_ty, old);
    let base = type_json(new_ty);
    let (to_text, to_int) = (base["base"] == "string", base["base"] == "int");
    let mut fit = |raw: &Json| convert_filling(new_ty, raw, room).ok();
    let attempt = if let (Json::Number(n), true) = (&shown, to_text) {
        fit(&Json::String(n.to_string()))
    } else if let (Json::Bool(b), true) = (&shown, to_text) {
        fit(&Json::String(b.to_string()))
    } else if let (Json::String(s), true) = (&shown, to_int) {
        s.trim().parse::<i64>().ok().and_then(|n| fit(&json!(n)))
    } else {
        None
    };
    attempt.or_else(|| fit(&shown)).or_else(|| fit(fallback)).unwrap_or(Value::Absent)
}

/// A refusal of one field of an input: the code, the field, and the rest of a sentence.
pub type FieldBad = (&'static str, String, String);

/// The fields an input states, each converted to its type; a field left out, or given as null,
/// is not in the answer. Every field that does not fit is refused, not only the first.
pub fn stated(kind: &str, def: &KindDef, authored: &Map<String, Json>) -> Result<BTreeMap<FieldId, Value>, Vec<FieldBad>> {
    let mut bad = Vec::new();
    for k in authored.keys().filter(|k| def.field(k).is_none()) {
        bad.push((codes::UNKNOWN, k.clone(), format!("the kind {kind} has no field {k:?}")));
    }
    let mut out = BTreeMap::new();
    let mut room = Room::default();
    for f in &def.fields {
        match authored.get(&f.name) {
            None | Some(Json::Null) if f.required => bad.push((codes::REQUIRED, f.name.clone(), "the field is required".into())),
            None | Some(Json::Null) => {}
            Some(x) => match convert_filling(&f.ty, x, &mut room) {
                Ok(v) => {
                    out.insert(f.id, v);
                }
                Err(b) => bad.push((b.code, f.name.clone(), b.msg)),
            },
        }
    }
    if bad.is_empty() { Ok(out) } else { Err(bad) }
}

/// An input written in the shape `older`, carried through the incompatible changes since (each
/// the definitions before and after it, oldest first) to the shape `now`: the authored form a
/// person would write today, holding only the fields the input states. None when the input does
/// not fit the older shape whole.
pub fn forward(kind: &str, older: &KindDef, changes: &[(&KindDef, &KindDef)], now: &KindDef, authored: &Map<String, Json>) -> Option<Map<String, Json>> {
    let mut values = stated(kind, older, authored).ok()?;
    let mut room = Room::default();
    for (before, after) in changes {
        for s in &after.migration {
            let Step::Convert { field, fallback } = s else { continue };
            let Some(n) = after.field(field) else { continue };
            if let (Some(o), Some(v)) = (before.by_id(n.id), values.get_mut(&n.id)) {
                *v = convert_value(&o.ty, &n.ty, v, fallback, &mut room);
            }
        }
    }
    if room.over() {
        return None;
    }
    Some(values.iter().filter_map(|(id, v)| now.by_id(*id).map(|f| (f.name.clone(), display(&f.ty, v)))).collect())
}
