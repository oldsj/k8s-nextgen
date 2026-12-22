//! A kind's definition, the kind that describes kinds, and the check of a kind object.
//!
//! A kind is an object of the kind `kind` (ADR 0001). Its definition is stored in the kind
//! object's fields, encoded like any other value, so the store knows no kind. One revision of
//! a kind is one revision of its kind object: an object written under a kind names the kind
//! object's identity and revision. The kind that describes kinds is compiled code here; its
//! own kind object, written by the bootstrap entry, names itself as its kind.

use crate::codes;
use crate::types::{Bad, Effect, SubField, Type, assign, carry_ids, field_json, parse_field, same_type};
use crate::value::{Value, decode, encode};
use ng_model::{Class, FieldId, Fields};
use serde_json::{Map, Value as Json, json};
use std::collections::BTreeMap;

/// The name of the kind that describes kinds.
pub const KIND_KIND: &str = "kind";

/// When an object of the kind is converged (ADR 0003).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Converges {
    Commit,
    Controller,
}

/// One revision of a kind's definition.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct KindDef {
    pub class: Class,
    pub converges: Converges,
    pub fields: Vec<SubField>,
    /// The highest field identity given, top-level or nested; identities are never reused.
    pub next_field: u32,
    /// Objects of the kind live only in the root tenant, and a reference to one resolves
    /// there from any tenant: the first build's rule standing in for offers.
    pub root_only: bool,
}

// The kind kind's field identities.
const F_CLASS: FieldId = FieldId(1);
const F_CONVERGES: FieldId = FieldId(2);
const F_FIELDS: FieldId = FieldId(3);
const F_NEXT: FieldId = FieldId(4);
const F_ROOT_ONLY: FieldId = FieldId(5);

fn top(id: u32, name: &str, ty: Type, required: bool, default: Option<Value>) -> SubField {
    SubField { id: FieldId(id), name: name.to_owned(), ty, required, default, effect: Effect::Live, indexed: false }
}

/// The kind that describes kinds, as compiled code. Its field `fields` holds the field list in
/// its definition form, as JSON text: the list's own shape is this code's, not a type's.
pub fn kind_kind() -> KindDef {
    let class = Type::Enum { values: vec!["declared".into(), "decision".into()] };
    let converges = Type::Enum { values: vec!["commit".into(), "controller".into()] };
    KindDef {
        class: Class::Declared,
        converges: Converges::Commit,
        fields: vec![
            top(1, "class", class, true, None),
            top(2, "converges", converges, false, Some(Value::Str("commit".into()))),
            top(3, "fields", Type::Str { max_len: None }, true, None),
            top(4, "next_field", Type::Int { min: Some(0), max: None }, false, Some(Value::Int(0))),
            top(5, "root_only", Type::Bool, false, Some(Value::Bool(false))),
        ],
        next_field: 5,
        root_only: false,
    }
}

fn class_name(c: Class) -> &'static str {
    match c {
        Class::Declared => "declared",
        Class::Decision => "decision",
    }
}

fn converges_name(c: Converges) -> &'static str {
    match c {
        Converges::Commit => "commit",
        Converges::Controller => "controller",
    }
}

impl KindDef {
    pub fn field(&self, name: &str) -> Option<&SubField> {
        self.fields.iter().find(|f| f.name == name)
    }

    pub fn by_id(&self, id: FieldId) -> Option<&SubField> {
        self.fields.iter().find(|f| f.id == id)
    }

    /// The field list in its definition form, with identities.
    pub fn fields_json(&self) -> Json {
        Json::Array(self.fields.iter().map(field_json).collect())
    }

    /// The definition as the kind object's field values.
    pub fn to_values(&self) -> BTreeMap<FieldId, Value> {
        let mut m = BTreeMap::new();
        m.insert(F_CLASS, Value::Str(class_name(self.class).into()));
        m.insert(F_CONVERGES, Value::Str(converges_name(self.converges).into()));
        m.insert(F_FIELDS, Value::Str(self.fields_json().to_string()));
        m.insert(F_NEXT, Value::Int(i64::from(self.next_field)));
        m.insert(F_ROOT_ONLY, Value::Bool(self.root_only));
        m
    }

    /// The definition as the kind object's encoded fields.
    pub fn to_fields(&self) -> Fields {
        self.to_values().iter().map(|(k, v)| (*k, encode(v))).collect()
    }

    /// Reads a definition back from a kind object's fields.
    pub fn from_fields(f: &Fields) -> Result<KindDef, String> {
        let get = |id: FieldId| -> Result<Value, String> {
            match f.get(&id) {
                None => Ok(Value::Absent),
                Some(r) => decode(r).map_err(|e| format!("field {}: {}", id.0, e.0)),
            }
        };
        let class = match get(F_CLASS)? {
            Value::Str(s) if s == "declared" => Class::Declared,
            Value::Str(s) if s == "decision" => Class::Decision,
            v @ (Value::Absent | Value::Int(_) | Value::Bool(_) | Value::Str(_) | Value::List(_) | Value::Map(_) | Value::Record(_)) => {
                return Err(format!("class is {v:?}"));
            }
        };
        let converges = if get(F_CONVERGES)? == Value::Str("controller".into()) { Converges::Controller } else { Converges::Commit };
        let Value::Str(text) = get(F_FIELDS)? else { return Err("fields is not text".into()) };
        let list: Json = serde_json::from_str(&text).map_err(|e| format!("fields: {e}"))?;
        let items = list.as_array().ok_or("fields is not a list")?;
        let mut fields = Vec::new();
        for j in items {
            let (id, s) = parse_field(j, true).map_err(|b| format!("fields: {}", b.msg))?;
            if id.is_none() {
                return Err(format!("stored field {} has no identity", s.name));
            }
            fields.push(s);
        }
        let next_field = if let Value::Int(n) = get(F_NEXT)? { u32::try_from(n).map_err(|_| format!("next_field {n}"))? } else { 0 };
        let root_only = get(F_ROOT_ONLY)? == Value::Bool(true);
        Ok(KindDef { class, converges, fields, next_field, root_only })
    }

    /// The definition as `/v1/kinds` shows it.
    pub fn to_json(&self) -> Map<String, Json> {
        let mut m = Map::new();
        m.insert("class".into(), json!(class_name(self.class)));
        m.insert("converges".into(), json!(converges_name(self.converges)));
        m.insert("fields".into(), self.fields_json());
        m.insert("next_field".into(), json!(self.next_field));
        if self.root_only {
            m.insert("root_only".into(), json!(true));
        }
        m
    }
}

/// One refusal of a kind object: a code, the field it names, and the rest of a sentence.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct KindBad {
    pub code: &'static str,
    pub field: Option<String>,
    pub msg: String,
}

fn kb(code: &'static str, field: &str, msg: String) -> KindBad {
    KindBad { code, field: Some(field.to_owned()), msg }
}

fn seed_field(kind: &str, field: &str, id: u32, what: &str) -> KindBad {
    kb(
        codes::SEED_FIELD,
        &format!("{field} (field {id})"),
        format!("this change {what}, and it is a field of the seed kind {kind}: the release owns the shapes of its seed kinds' fields, so a person may only add fields to a seed kind"),
    )
}

fn from_bad(b: Bad, field: &str) -> KindBad {
    KindBad { code: b.code, field: Some(field.to_owned()), msg: b.msg }
}

/// Who writes a kind object: the release (the bootstrap entry, which writes the seed), or a
/// person by a changeset. For a person's change to a kind the release seeds, `seed` is that
/// kind as the seed has it, with the fields the release's own code reads.
pub enum Writer<'a> {
    Release,
    Person { seed: Option<&'a crate::seed::SeedKind> },
}

impl Writer<'_> {
    fn is_person(&self) -> bool {
        match self {
            Writer::Release => false,
            Writer::Person { .. } => true,
        }
    }
}

/// One step of a kind's migration: convert a field's values to its new type, or to the
/// fallback where a value does not convert.
#[derive(Clone, Debug, PartialEq)]
pub struct Convert {
    pub field: String,
    pub fallback: Json,
}

/// The convert steps a kind object's `migration` names; any other step is not built.
pub fn migration_steps(authored: &Map<String, Json>) -> Result<Vec<Convert>, KindBad> {
    let Some(list) = authored.get("migration") else { return Ok(Vec::new()) };
    let Some(list) = list.as_array() else { return Err(kb(codes::TYPE, "migration", "migration is a list of steps".into())) };
    let mut out = Vec::new();
    for step in list {
        let field = step.get("field").and_then(Json::as_str);
        match (step.get("step").and_then(Json::as_str), field) {
            (Some("convert"), Some(field)) => {
                out.push(Convert { field: field.to_owned(), fallback: step.get("fallback").cloned().unwrap_or(Json::Null) })
            }
            (Some(other), _) => return Err(kb(codes::NOT_BUILT, "migration", format!("the migration step {other:?} is not built in this release"))),
            (None, _) => return Err(kb(codes::REQUIRED, "migration", "a migration step needs step and field".into())),
        }
    }
    Ok(out)
}

/// Checks a kind object as the kind that describes kinds would, and gives its definition:
/// field identities from the previous revision by identity or name, new ones from
/// `next_field`; every default converted to its stored form. A change from `prev` is allowed
/// when every field keeps its type and no field is removed or added as required; a type
/// change needs a convert step in the same kind object's migration (P0508 without one).
pub fn check_kind(name: &str, authored: &Map<String, Json>, prev: Option<&KindDef>, who: Writer<'_>) -> Result<KindDef, Vec<KindBad>> {
    let person = who.is_person();
    if person && name == KIND_KIND {
        return Err(vec![KindBad {
            code: codes::KIND_KIND,
            field: None,
            msg: "the kind that describes kinds changes only with a release".into(),
        }]);
    }
    let mut out = Vec::new();
    const KEYS: &[&str] = &["class", "converges", "fields", "migration", "copies", "diagnoses"];
    for k in authored.keys().filter(|k| !KEYS.contains(&k.as_str())) {
        out.push(kb(codes::UNKNOWN, k, format!("the kind that describes kinds has no field {k:?}")));
    }
    let class = match authored.get("class").and_then(Json::as_str) {
        Some("declared") => Class::Declared,
        Some("decision") => Class::Decision,
        Some(c) => return Err(vec![kb(codes::ENUM, "class", format!("class is declared or decision, got {c:?}"))]),
        None => return Err(vec![kb(codes::REQUIRED, "class", "class is required".into())]),
    };
    if person && class == Class::Decision {
        return Err(vec![kb(codes::DECISION, "class", "a decision kind is the release's: only a release writes one".into())]);
    }
    let converges = match authored.get("converges").and_then(Json::as_str) {
        None | Some("commit") => Converges::Commit,
        Some("controller") => Converges::Controller,
        Some(c) => return Err(vec![kb(codes::ENUM, "converges", format!("converges is commit or controller, got {c:?}"))]),
    };
    for k in ["copies", "diagnoses"] {
        if authored.get(k).and_then(Json::as_array).is_some_and(|a| !a.is_empty()) {
            out.push(kb(codes::NOT_BUILT, k, format!("{k} is not built in this release")));
        }
    }
    // A migration's convert steps: each names a field whose type may change, its objects
    // rewritten by admission. No other step is built.
    let converts: Vec<String> = match migration_steps(authored) {
        Ok(steps) => steps.into_iter().map(|s| s.field).collect(),
        Err(b) => {
            out.push(b);
            Vec::new()
        }
    };
    let Some(list) = authored.get("fields").and_then(Json::as_array) else {
        out.push(kb(codes::REQUIRED, "fields", "fields must be a list of fields".into()));
        return Err(out);
    };
    let mut fields: Vec<(Option<u32>, SubField)> = Vec::new();
    for j in list {
        match parse_field(j, true) {
            Ok((id, f)) => {
                if fields.iter().any(|(_, x)| x.name == f.name) {
                    out.push(kb(codes::TWICE, "fields", format!("the field {} is named twice", f.name)));
                    continue;
                }
                let mut paths = Vec::new();
                crate::types::ref_paths(&f.ty, "", &mut paths);
                if paths.len() > 1 {
                    out.push(kb(codes::NOT_BUILT, &f.name, "more than one reference in one field is not built".into()));
                    continue;
                }
                fields.push((id, f));
            }
            Err(b) => out.push(from_bad(b, "fields")),
        }
    }
    // The release owns its seed kinds' shapes (ADR 0001): a person may add fields to one, and
    // changes none it seeded. A field the release's code reads is refused with P0501, any
    // other seeded field with P0519.
    let (reads, seeded): (&[String], Vec<&str>) = match &who {
        Writer::Person { seed: Some(s) } => (&s.reads, s.def.fields.iter().map(|f| f.name.as_str()).filter(|n| !s.reads.iter().any(|r| r == n)).collect()),
        Writer::Person { seed: None } | Writer::Release => (&[], Vec::new()),
    };
    if let Some(p) = prev {
        for old in p.fields.iter().filter(|f| reads.contains(&f.name)) {
            let kept = fields.iter().any(|(id, f)| {
                let same_id = id.is_none_or(|i| i == old.id.0);
                same_id && f.name == old.name && same_type(&f.ty, &old.ty)
            });
            if !kept {
                out.push(kb(
                    codes::RELEASE_READ,
                    &format!("{} (field {})", old.name, old.id.0),
                    "this release's code reads the field: it changes only with a release".into(),
                ));
            }
        }
    }
    let mut next = prev.map_or(0, |p| p.next_field);
    let mut matched: Vec<FieldId> = Vec::new();
    for (id, f) in fields.iter_mut() {
        let old = prev.and_then(|p| match *id {
            Some(i) => p.by_id(FieldId(i)),
            None => p.field(&f.name),
        });
        match old {
            Some(o) => {
                if !same_type(&f.ty, &o.ty) && !converts.contains(&f.name) {
                    out.push(kb(codes::FIELD_TYPE, &f.name, "the field's type changed, and a type change needs a migration step".into()));
                }
                carry_ids(&mut f.ty, &o.ty);
                let same = f.name == o.name
                    && f.ty == o.ty
                    && f.required == o.required
                    && f.default == o.default
                    && f.effect == o.effect
                    && f.indexed == o.indexed
                    && !converts.contains(&o.name);
                if !same && seeded.contains(&o.name.as_str()) {
                    out.push(seed_field(name, &o.name, o.id.0, "changes its name, type, constraints, default, requiredness, effect or index, or gives it a step"));
                }
                f.id = o.id;
                matched.push(o.id);
            }
            None => {
                if let (Some(_), Some(i)) = (prev, *id) {
                    out.push(kb(codes::UNKNOWN, &f.name, format!("the kind has no field with identity {i}")));
                    continue;
                }
                if prev.is_some() && f.required && f.default.is_none() {
                    out.push(kb(codes::FIELD_REQUIRED, &f.name, "a field added to a kind must not be required, or must have a default".into()));
                }
                if prev.is_none()
                    && let Some(i) = *id
                {
                    next = next.max(i);
                    f.id = FieldId(i);
                } else {
                    next += 1;
                    f.id = FieldId(next);
                }
            }
        }
    }
    if let Some(p) = prev {
        for old in p.fields.iter().filter(|f| !matched.contains(&f.id)) {
            out.push(kb(codes::FIELD_REMOVED, &old.name, "a field cannot be removed from a kind".into()));
            if seeded.contains(&old.name.as_str()) {
                out.push(seed_field(name, &old.name, old.id.0, "drops it"));
            }
        }
    }
    if !out.is_empty() {
        return Err(out);
    }
    let mut fields: Vec<SubField> = fields.into_iter().map(|(_, f)| f).collect();
    for f in fields.iter_mut() {
        assign(&mut f.ty, &mut next);
    }
    Ok(KindDef { class, converges, fields, next_field: next, root_only: prev.is_some_and(|p| p.root_only) })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn obj(j: Json) -> Map<String, Json> {
        j.as_object().cloned().unwrap_or_default()
    }

    #[test]
    fn kind_object_round_trips() {
        let k = kind_kind();
        assert_eq!(KindDef::from_fields(&k.to_fields()), Ok(k));
    }

    #[test]
    fn compatible_and_type_change() {
        let a = obj(json!({"class": "declared", "fields": [
            {"name": "text", "type": {"base": "string", "max_len": 8}, "required": true}]}));
        let v1 = check_kind("note", &a, None, Writer::Person { seed: None }).expect("v1");
        let b = obj(json!({"class": "declared", "fields": [
            {"name": "text", "type": {"base": "string", "max_len": 8}, "required": true},
            {"name": "extra", "type": {"base": "int"}, "default": 7}]}));
        let v2 = check_kind("note", &b, Some(&v1), Writer::Person { seed: None }).expect("v2");
        assert_eq!(v2.field("extra").map(|f| f.id), Some(FieldId(2)));
        let c = obj(json!({"class": "declared", "fields": [{"name": "text", "type": {"base": "int"}, "required": true}]}));
        let e = check_kind("note", &c, Some(&v1), Writer::Person { seed: None }).expect_err("type change");
        assert_eq!(e.iter().map(|b| b.code).collect::<Vec<_>>(), vec![codes::FIELD_TYPE]);
    }
}
