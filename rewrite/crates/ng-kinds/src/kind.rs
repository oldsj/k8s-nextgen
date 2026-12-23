//! A kind's definition, the kind that describes kinds, and the check of a kind object.
//!
//! A kind is an object of the kind `kind` (ADR 0001). Its definition is stored in the kind
//! object's fields, encoded like any other value, so the store knows no kind. One revision of
//! a kind is one revision of its kind object: an object written under a kind names the kind
//! object's identity and revision. The kind that describes kinds is compiled code here; its
//! own kind object, written by the bootstrap entry, names itself as its kind.

use crate::codes;
use crate::migrate::{Step, parse_steps, steps_json};
use crate::types::{Bad, Effect, Room, SubField, Type, assign, carry_ids, display, field_json, parse_field, same_type};
use crate::value::{MAX_DEPTH, Value, decode, encode};
use ng_model::{Class, FieldId, Fields, Raw};
use serde_json::{Map, Value as Json, json};
use std::collections::{BTreeMap, BTreeSet};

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
    /// For a decision kind, the facts it copies from its target: "workload.image".
    pub copies: Vec<String>,
    /// The diagnoses declared on the kind (ADR 0017), as authored: each a code, a title, typed
    /// facts, a message and help. Only a release declares them.
    pub diagnoses: Vec<Json>,
    /// The steps that made this revision from the one before (ADR 0002). Empty for a compatible
    /// change.
    pub migration: Vec<Step>,
    /// How many incompatible changes back an input's shape may be.
    pub accepts: u32,
    /// What a field reads in an object that holds no value of it, where that is not the field's
    /// default today: the default moved after the object was written.
    pub unset: BTreeMap<FieldId, Value>,
}

/// The first identity of a field a person adds to a seed kind. The seed states identities below
/// it, so a field a later release adds never takes a person's.
pub const PERSON_FIELDS: u32 = 10_001;
/// Identities stop here (ADR 0002).
const MAX_FIELD: u32 = 1_000_000;
/// The most incompatible changes back a kind may accept.
const MAX_ACCEPTS: i64 = 16;
/// The most fields, sub-fields and enum values a definition has in all, and the most steps. A
/// turn compares them with each other and with what an object states, and everyone waits for it.
const MAX_PARTS: usize = 1000;

// The kind kind's field identities.
const F_CLASS: FieldId = FieldId(1);
const F_CONVERGES: FieldId = FieldId(2);
const F_FIELDS: FieldId = FieldId(3);
const F_NEXT: FieldId = FieldId(4);
const F_ROOT_ONLY: FieldId = FieldId(5);
const F_COPIES: FieldId = FieldId(6);
const F_DIAGNOSES: FieldId = FieldId(7);
const F_MIGRATION: FieldId = FieldId(8);
const F_ACCEPTS: FieldId = FieldId(9);
const F_UNSET: FieldId = FieldId(10);

fn top(id: u32, name: &str, ty: Type, required: bool, default: Option<Value>) -> SubField {
    SubField { id: FieldId(id), name: name.to_owned(), ty, required, default, effect: Effect::Live, indexed: false }
}

/// The kind that describes kinds, as compiled code. Its fields `fields`, `diagnoses`,
/// `migration` and `unset` hold JSON text: their shapes are this code's, not a type's.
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
            top(6, "copies", Type::List { elem: Box::new(Type::Str { max_len: None }) }, false, Some(Value::List(Vec::new()))),
            top(7, "diagnoses", Type::Str { max_len: None }, false, Some(Value::Str("[]".into()))),
            top(8, "migration", Type::Str { max_len: None }, false, Some(Value::Str("[]".into()))),
            top(9, "accepts", Type::Int { min: Some(0), max: Some(MAX_ACCEPTS) }, false, Some(Value::Int(1))),
            top(10, "unset", Type::Str { max_len: None }, false, Some(Value::Str("{}".into()))),
        ],
        next_field: 10,
        root_only: false,
        copies: Vec::new(),
        diagnoses: Vec::new(),
        migration: Vec::new(),
        accepts: 1,
        unset: BTreeMap::new(),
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

    /// A field's value in an object: the stored one, else what the field reads unset.
    pub fn read(&self, f: &SubField, stored: Option<&Raw>) -> Value {
        match stored {
            Some(raw) => decode(raw).unwrap_or(Value::Absent),
            None => self.unset.get(&f.id).or(f.default.as_ref()).cloned().unwrap_or(Value::Absent),
        }
    }

    fn unset_json(&self) -> Json {
        let shown = |(id, v): (&FieldId, &Value)| Some((id.0.to_string(), display(&self.by_id(*id)?.ty, v)));
        Json::Object(self.unset.iter().filter_map(shown).collect())
    }

    /// `unset` as stored: each value's own encoding in hex, since it may lie outside what the
    /// field's type takes today.
    fn unset_stored(&self) -> Json {
        let hex = |v: &Value| encode(v).0.iter().map(|b| format!("{b:02x}")).collect::<String>();
        Json::Object(self.unset.iter().map(|(id, v)| (id.0.to_string(), Json::String(hex(v)))).collect())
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
        m.insert(F_COPIES, Value::List(self.copies.iter().map(|c| Value::Str(c.clone())).collect()));
        m.insert(F_DIAGNOSES, Value::Str(Json::Array(self.diagnoses.clone()).to_string()));
        m.insert(F_MIGRATION, Value::Str(steps_json(&self.migration).to_string()));
        m.insert(F_ACCEPTS, Value::Int(i64::from(self.accepts)));
        m.insert(F_UNSET, Value::Str(self.unset_stored().to_string()));
        m
    }

    /// The definition as the kind object's encoded fields.
    pub fn to_fields(&self) -> Fields {
        self.to_values().iter().map(|(k, v)| (*k, encode(v))).collect()
    }

    /// Reads a definition back from a kind object's fields.
    pub fn from_fields(f: &Fields) -> Result<KindDef, String> {
        let own = kind_kind();
        // A kind object written before a field of the kind kind existed reads its default.
        let get = |id: FieldId| -> Result<Value, String> {
            match f.get(&id) {
                None => Ok(own.by_id(id).and_then(|s| s.default.clone()).unwrap_or(Value::Absent)),
                Some(r) => decode(r).map_err(|e| format!("field {}: {}", id.0, e.0)),
            }
        };
        let json_of = |id: FieldId, what: &str| -> Result<Json, String> {
            let Value::Str(text) = get(id)? else { return Err(format!("{what} is not text")) };
            serde_json::from_str(&text).map_err(|e| format!("{what}: {e}"))
        };
        let class = match get(F_CLASS)? {
            Value::Str(s) if s == "declared" => Class::Declared,
            Value::Str(s) if s == "decision" => Class::Decision,
            v @ (Value::Absent | Value::Int(_) | Value::Bool(_) | Value::Str(_) | Value::List(_) | Value::Map(_) | Value::Record(_)) => {
                return Err(format!("class is {v:?}"));
            }
        };
        let converges = if get(F_CONVERGES)? == Value::Str("controller".into()) { Converges::Controller } else { Converges::Commit };
        let list = json_of(F_FIELDS, "fields")?;
        let items = list.as_array().ok_or("fields is not a list")?;
        let mut fields = Vec::new();
        let mut room = Room::default();
        for j in items {
            let (id, s) = parse_field(j, true, &mut room).map_err(|b| format!("fields: {}", b.msg))?;
            if id.is_none() {
                return Err(format!("stored field {} has no identity", s.name));
            }
            fields.push(s);
        }
        let next_field = if let Value::Int(n) = get(F_NEXT)? { u32::try_from(n).map_err(|_| format!("next_field {n}"))? } else { 0 };
        let root_only = get(F_ROOT_ONLY)? == Value::Bool(true);
        let mut copies = Vec::new();
        if let Value::List(xs) = get(F_COPIES)? {
            for x in xs {
                let Value::Str(s) = x else { return Err("copies holds a value that is not text".into()) };
                copies.push(s);
            }
        }
        let diagnoses = json_of(F_DIAGNOSES, "diagnoses")?.as_array().ok_or("diagnoses is not a list")?.clone();
        let migration = parse_steps(&json_of(F_MIGRATION, "migration")?).map_err(|b| format!("migration: {}", b.msg))?;
        let accepts = if let Value::Int(n) = get(F_ACCEPTS)? { u32::try_from(n).map_err(|_| format!("accepts {n}"))? } else { 1 };
        let mut unset = BTreeMap::new();
        for (k, v) in json_of(F_UNSET, "unset")?.as_object().ok_or("unset is not a map")? {
            let id = FieldId(k.parse().map_err(|_| format!("unset names the field {k:?}"))?);
            let bytes = v.as_str().and_then(|h| (0..h.len()).step_by(2).map(|i| u8::from_str_radix(h.get(i..i + 2)?, 16).ok()).collect());
            let raw = Raw(bytes.ok_or_else(|| format!("unset field {k} is not hex"))?);
            unset.insert(id, decode(&raw).map_err(|e| format!("unset field {k}: {}", e.0))?);
        }
        Ok(KindDef { class, converges, fields, next_field, root_only, copies, diagnoses, migration, accepts, unset })
    }

    /// The definition as `/v1/kinds` shows it.
    pub fn to_json(&self) -> Map<String, Json> {
        let mut m = Map::new();
        m.insert("class".into(), json!(class_name(self.class)));
        m.insert("converges".into(), json!(converges_name(self.converges)));
        m.insert("fields".into(), self.fields_json());
        m.insert("next_field".into(), json!(self.next_field));
        m.insert("accepts".into(), json!(self.accepts));
        if self.root_only {
            m.insert("root_only".into(), json!(true));
        }
        if !self.copies.is_empty() {
            m.insert("copies".into(), json!(self.copies));
        }
        if !self.diagnoses.is_empty() {
            m.insert("diagnoses".into(), json!(self.diagnoses));
        }
        if !self.migration.is_empty() {
            m.insert("migration".into(), steps_json(&self.migration));
        }
        if !self.unset.is_empty() {
            m.insert("unset".into(), self.unset_json());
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

pub(crate) fn kb(code: &'static str, field: &str, msg: String) -> KindBad {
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

/// How many levels a field list's types nest, and how many fields, sub-fields and enum values it
/// has. On the definition as written, before it is read: its own nesting is bounded by the JSON
/// reader's 128 levels.
fn extent(fields: &[Json]) -> (u32, usize) {
    let (mut deepest, mut parts) = (0, 0);
    let mut todo: Vec<(&Json, u32)> = fields.iter().map(|f| (&f["type"], 1)).collect();
    parts += todo.len();
    while let Some((t, depth)) = todo.pop() {
        deepest = deepest.max(depth);
        parts += t["values"].as_array().map_or(0, Vec::len);
        todo.extend(t.get("elem").map(|e| (e, depth + 1)));
        let subs = t["fields"].as_array().map_or(&[][..], Vec::as_slice);
        parts += subs.len();
        todo.extend(subs.iter().map(|f| (&f["type"], depth + 1)));
    }
    (deepest, parts)
}

/// Every identity a definition's fields and their records' sub-fields hold.
fn identities(fields: &[SubField]) -> Vec<u32> {
    fn walk(j: &Json, out: &mut Vec<u32>) {
        if let Some(e) = j.get("elem") {
            walk(e, out);
        }
        for f in j.get("fields").and_then(Json::as_array).into_iter().flatten() {
            out.extend(f.get("id").and_then(Json::as_u64).and_then(|n| u32::try_from(n).ok()).filter(|n| *n > 0));
            if let Some(t) = f.get("type") {
                walk(t, out);
            }
        }
    }
    let mut out = Vec::new();
    walk(&json!({"fields": fields.iter().map(field_json).collect::<Vec<_>>()}), &mut out);
    out
}

/// What a field reads in an object that holds no value of it, after a change from `old`: what it
/// read before the change, kept only where the new default differs. A converted field's values
/// are stored by the rewrite, so an object with none had none.
pub(crate) fn still_reads(def: &mut KindDef, old: &KindDef, converted: &BTreeSet<FieldId>) {
    for f in &def.fields {
        let Some(o) = old.by_id(f.id) else { continue };
        let was = if converted.contains(&f.id) { Value::Absent } else { old.read(o, None) };
        if was != f.default.clone().unwrap_or(Value::Absent) {
            def.unset.insert(f.id, was);
        }
    }
}

/// Checks a kind object as the kind that describes kinds would, and gives its definition:
/// field identities from the previous revision by identity or name, new ones from
/// `next_field`; every default converted to its stored form. A change from `prev` is allowed
/// when every field keeps its type and no field is removed or added as required; a type
/// change needs a convert step in the same kind object's migration (P0508 without one). The
/// steps are stored on the new definition, and a rename made by an identity alone is stored as
/// the step it is.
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
    const KEYS: &[&str] = &["class", "converges", "fields", "migration", "copies", "diagnoses", "accepts"];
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
    let mut copies = Vec::new();
    let mut diagnoses = Vec::new();
    if person {
        // A person's change to a seed kind leaves what the release declared there, stated or not.
        if let Some(p) = prev {
            copies.clone_from(&p.copies);
            diagnoses.clone_from(&p.diagnoses);
        }
        for (k, has) in [("copies", json!(copies)), ("diagnoses", json!(diagnoses))] {
            if authored.get(k).is_some_and(|a| *a != has && *a != json!([])) {
                out.push(kb(codes::NOT_BUILT, k, format!("{k} is not built in this release for a kind a person declares")));
            }
        }
    } else {
        let list = |k: &str| authored.get(k).and_then(Json::as_array).cloned().unwrap_or_default();
        copies = list("copies").iter().filter_map(|c| c.as_str().map(str::to_owned)).collect();
        diagnoses = list("diagnoses");
    }
    let accepts = match authored.get("accepts") {
        None | Some(Json::Null) => 1,
        Some(n) => match n.as_i64().filter(|n| (0..=MAX_ACCEPTS).contains(n)).and_then(|n| u32::try_from(n).ok()) {
            Some(n) => n,
            None => {
                out.push(kb(codes::RANGE, "accepts", format!("accepts is how many incompatible changes back an input's shape may be, 0 to {MAX_ACCEPTS}, got {n}")));
                1
            }
        },
    };
    // Steps equal to the stored ones are those that made `prev`, read with the kind and put
    // back: they are not run again.
    let mut steps = match parse_steps(authored.get("migration").unwrap_or(&Json::Null)) {
        Ok(steps) if prev.is_some_and(|p| p.migration == steps) => Vec::new(),
        Ok(steps) => steps,
        Err(b) => {
            out.push(b);
            Vec::new()
        }
    };
    if steps.len() > MAX_PARTS {
        return Err(vec![kb(codes::RANGE, "migration", format!("{} steps; a kind's change has at most {MAX_PARTS}", steps.len()))]);
    }
    if prev.is_none() && !steps.is_empty() {
        out.push(kb(codes::STEP, "migration", "a new kind has no objects to migrate: declare it without steps".into()));
    }
    let Some(list) = authored.get("fields").and_then(Json::as_array) else {
        out.push(kb(codes::REQUIRED, "fields", "fields must be a list of fields".into()));
        return Err(out);
    };
    let (deep, parts) = extent(list);
    if deep > MAX_DEPTH {
        return Err(vec![kb(codes::RANGE, "fields", format!("a type nests {deep} levels; one nests at most {MAX_DEPTH}"))]);
    }
    if parts > MAX_PARTS {
        return Err(vec![kb(codes::RANGE, "fields", format!("{parts} fields, sub-fields and enum values; a kind has at most {MAX_PARTS} in all"))]);
    }
    let mut fields: Vec<(Option<u32>, SubField)> = Vec::new();
    let mut room = Room::default();
    for j in list {
        match parse_field(j, true, &mut room) {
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
    let renamed_from = |name: &str| {
        steps.iter().find_map(|s| match s {
            Step::Rename { field, to } if to == name => Some(field.as_str()),
            Step::Rename { .. } | Step::Convert { .. } => None,
        })
    };
    let converts: Vec<&str> = steps.iter().filter_map(|s| s.converts()).collect();
    let mut next = prev.map_or(0, |p| p.next_field);
    let mut matched: Vec<FieldId> = Vec::new();
    for (id, f) in fields.iter_mut() {
        let old = prev.and_then(|p| match (*id, renamed_from(&f.name)) {
            (Some(i), _) => p.by_id(FieldId(i)),
            (None, Some(from)) => p.field(from),
            (None, None) => p.field(&f.name),
        });
        match old {
            Some(o) => {
                if !same_type(&f.ty, &o.ty) && !converts.contains(&f.name.as_str()) {
                    out.push(kb(codes::FIELD_TYPE, &f.name, "the field's type changed, and a type change needs a migration step".into()));
                }
                carry_ids(&mut f.ty, &o.ty);
                let same = f.name == o.name
                    && f.ty == o.ty
                    && f.required == o.required
                    && f.default == o.default
                    && f.effect == o.effect
                    && f.indexed == o.indexed
                    && !converts.contains(&o.name.as_str());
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
                    f.id = FieldId(0);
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
    if let Some(p) = prev {
        crate::migrate::check_steps(&steps, p, &fields.iter().map(|(_, f)| f.clone()).collect::<Vec<_>>(), &mut out);
    }
    if !out.is_empty() {
        return Err(out);
    }
    let mut fields: Vec<SubField> = fields.into_iter().map(|(_, f)| f).collect();
    // Identities a definition states are kept, each once; the rest are drawn above every one
    // ever given. One stated that the kind gave before, to something else, is refused.
    let stated = identities(&fields);
    let held: BTreeSet<u32> = prev.map(|p| identities(&p.fields).into_iter().collect()).unwrap_or_default();
    let mut once = BTreeSet::new();
    for i in stated {
        if !once.insert(i) || i > MAX_FIELD {
            return Err(vec![kb(codes::TWICE, "fields", format!("the identity {i} is given twice, or is above {MAX_FIELD}"))]);
        }
        if let Some(p) = prev
            && !held.contains(&i)
            && i <= p.next_field
        {
            return Err(vec![kb(codes::UNKNOWN, "fields", format!("the kind has no field with identity {i}"))]);
        }
        next = next.max(i);
    }
    if let Writer::Person { seed: Some(_) } = &who {
        next = next.max(PERSON_FIELDS - 1);
    }
    for f in fields.iter_mut().filter(|f| f.id.0 == 0) {
        next += 1;
        f.id = FieldId(next);
    }
    for f in fields.iter_mut() {
        assign(&mut f.ty, &mut next);
    }
    if next > MAX_FIELD {
        return Err(vec![kb(codes::RANGE, "fields", format!("the kind has used every field identity up to {MAX_FIELD}"))]);
    }
    let mut converted = BTreeSet::new();
    if let Some(p) = prev {
        converted.extend(steps.iter().filter_map(|s| s.converts()).filter_map(|n| fields.iter().find(|f| f.name == n)).map(|f| f.id));
        for (o, f) in p.fields.iter().filter_map(|o| Some((o, fields.iter().find(|f| f.id == o.id)?))) {
            let step = Step::Rename { field: o.name.clone(), to: f.name.clone() };
            if o.name != f.name && !steps.contains(&step) {
                steps.push(step);
            }
        }
    }
    let root_only = prev.is_some_and(|p| p.root_only);
    let mut def = KindDef { class, converges, fields, next_field: next, root_only, copies, diagnoses, migration: steps, accepts, unset: BTreeMap::new() };
    if let Some(p) = prev {
        still_reads(&mut def, p, &converted);
        // A put that changes nothing leaves the steps that made the revision it repeats.
        if def.migration.is_empty() && (KindDef { migration: p.migration.clone(), ..def.clone() }) == *p {
            def.migration.clone_from(&p.migration);
        }
    }
    Ok(def)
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

    /// The deepest type a kind may have takes a value that is read back, and one level more is
    /// refused; so is a definition of more parts than a turn compares.
    #[test]
    fn a_definition_has_limits() {
        let of = |ty: Json| check_kind("k", &obj(json!({"class": "declared", "fields": [{"name": "f", "type": ty}]})), None, Writer::Person { seed: None });
        let nested = |levels: u32| (1..levels).fold((json!({"base": "int"}), json!(7)), |(t, v), _| (json!({"base": "list", "elem": t}), json!([v])));
        let (ty, v) = nested(MAX_DEPTH);
        let def = of(ty).expect("a kind");
        let stored = crate::types::convert(&def.fields[0].ty, &v).expect("a value");
        assert_eq!(decode(&encode(&stored)), Ok(stored));
        let code = |ty: Json| of(ty).map(|_| ()).map_err(|b| b[0].code);
        assert_eq!(code(nested(MAX_DEPTH + 1).0), Err(codes::RANGE));
        let values = |n: usize| json!({"base": "enum", "values": (0..n).map(|i| i.to_string()).collect::<Vec<_>>()});
        assert_eq!((code(values(MAX_PARTS - 1)), code(values(MAX_PARTS))), (Ok(()), Err(codes::RANGE)));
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
