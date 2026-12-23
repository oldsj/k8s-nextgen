//! The type tree as a closed enum, and its walkers.
//!
//! A kind is data (ADR 0001): its fields are read from its kind object at run time, so no
//! field of an object is a Rust type. What is a Rust type is the set of constructs a
//! definition may use. Every walker below matches on `Type` with no wildcard arm, so a new
//! construct is a compile error in each of them until it is handled; the compile check
//! `checks/compile/walkers` holds the list: convert_filling, display, ref_paths, refs, describe,
//! type_json, same_type, carry_ids, assign.

use crate::codes;
use crate::value::{Value, encode};
use ng_model::FieldId;
use serde_json::{Map, Value as Json, json};
use std::collections::BTreeMap;

/// One field's type, as the kind that describes kinds allows it.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Type {
    Str { max_len: Option<u32> },
    Int { min: Option<i64>, max: Option<i64> },
    Bool,
    Enum { values: Vec<String> },
    Quantity { unit: Unit, min: Option<i64>, max: Option<i64> },
    Ref { target: String },
    List { elem: Box<Type> },
    Map { elem: Box<Type> },
    Record { fields: Vec<SubField> },
    /// The mistake of `checks/compile/walkers`: a construct the first build names and refuses
    /// (a tagged union). With it, the compiler names every walker that does not handle it.
    /// The mistake of `checks/compile/walkers`: a construct added with no walker taught it.
    /// The compiler must name every walker below; without the feature the crate compiles.
    #[cfg(feature = "mistake-new-construct")]
    Tagged { variants: Vec<SubField> },
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Unit {
    Bytes,
    Duration,
}

/// When a change to the field takes effect on what runs (ADR 0002).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Effect {
    Live,
    Restart,
    Replace,
}

/// A field of a kind, or a sub-field of a record.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SubField {
    pub id: FieldId,
    pub name: String,
    pub ty: Type,
    pub required: bool,
    pub default: Option<Value>,
    pub effect: Effect,
    pub indexed: bool,
}

/// A refusal of one value: a diagnosis code and the rest of a sentence about the field.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Bad {
    pub code: &'static str,
    pub msg: String,
}

fn bad(code: &'static str, msg: String) -> Bad {
    Bad { code, msg }
}

/// An object name, a reference's target name or a tenant's name: lowercase letters, digits
/// and hyphens, 1 to 63 bytes, not starting or ending with a hyphen.
pub fn valid_name(s: &str) -> bool {
    let b = s.as_bytes();
    !b.is_empty()
        && b.len() <= 63
        && b.iter().all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || *c == b'-')
        && b[0] != b'-'
        && b[b.len() - 1] != b'-'
}

/// A field's name: a lowercase letter, then lowercase letters, digits and underscores.
pub fn valid_field_name(s: &str) -> bool {
    let b = s.as_bytes();
    !b.is_empty()
        && b.len() <= 63
        && b[0].is_ascii_lowercase()
        && b.iter().all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || *c == b'_')
}

/// A map's key: a letter, digit or underscore, then those, dots and hyphens. Every object's name is
/// one, since a map may be keyed by them.
fn valid_key(s: &str) -> bool {
    let b = s.as_bytes();
    !b.is_empty()
        && b.len() <= 253
        && (b[0].is_ascii_alphanumeric() || b[0] == b'_')
        && b.iter().all(|c| c.is_ascii_alphanumeric() || matches!(c, b'_' | b'.' | b'-'))
}

// ---- Walker 1: convert an authored value to its stored form, or refuse it. ----

/// The most the records of one object's values are filled with that nobody wrote, encoded. A list
/// of empty records takes three bytes for each and may be given a default in every sub-field of
/// each, so what an object comes to is not bounded by what was sent.
const MAX_FILLED: usize = 8 << 20;

/// What is left of `MAX_FILLED` for the values converted together: an object's, or a kind's
/// defaults. None once they asked for more.
pub struct Room(Option<usize>);

impl Default for Room {
    fn default() -> Room {
        Room(Some(MAX_FILLED))
    }
}

impl Room {
    fn take(&mut self, n: usize) -> Result<(), Bad> {
        self.0 = self.0.and_then(|left| left.checked_sub(n));
        self.0.map(|_| ()).ok_or_else(|| bad(codes::RANGE, format!("comes to more than {MAX_FILLED} bytes with its records' defaults filled in")))
    }

    /// Whether they asked for more, so what was converted is not whole.
    pub fn over(&self) -> bool {
        self.0.is_none()
    }
}

/// Converts an authored JSON value to the stored value of type `t`, or names why it does not
/// fit. A record's missing sub-field takes its default.
pub fn convert(t: &Type, raw: &Json) -> Result<Value, Bad> {
    convert_filling(t, raw, &mut Room::default())
}

/// `convert`, for one of several values that share their room.
pub fn convert_filling(t: &Type, raw: &Json, room: &mut Room) -> Result<Value, Bad> {
    let not = || bad(codes::TYPE, format!("must be {}, got {raw}", describe(t)));
    match t {
        Type::Str { max_len } => {
            let s = raw.as_str().ok_or_else(not)?;
            if let Some(m) = max_len
                && s.len() > *m as usize
            {
                return Err(bad(codes::RANGE, format!("must be at most {m} bytes long, got {}", s.len())));
            }
            Ok(Value::Str(s.to_owned()))
        }
        Type::Int { min, max } => {
            let n = raw.as_i64().ok_or_else(not)?;
            range(n, *min, *max, raw)?;
            Ok(Value::Int(n))
        }
        Type::Bool => raw.as_bool().map(Value::Bool).ok_or_else(not),
        Type::Enum { values } => {
            let s = raw.as_str().ok_or_else(not)?;
            if !values.iter().any(|v| v == s) {
                return Err(bad(codes::ENUM, format!("must be one of {}, got {s:?}", values.join(", "))));
            }
            Ok(Value::Str(s.to_owned()))
        }
        Type::Quantity { unit, min, max } => {
            let n = match (raw.as_i64(), raw.as_str()) {
                (Some(n), _) => n,
                (None, Some(s)) => quantity(*unit, s).map_err(|e| bad(codes::TYPE, format!("must be {}: {e}", describe(t))))?,
                (None, None) => return Err(not()),
            };
            if n < 0 {
                return Err(bad(codes::RANGE, format!("must not be negative, got {raw}")));
            }
            range(n, *min, *max, raw)?;
            Ok(Value::Int(n))
        }
        Type::Ref { target } => {
            let s = raw.as_str().ok_or_else(not)?;
            if !valid_name(s) {
                return Err(bad(codes::NAME, format!("refers to {s:?}, which is not a valid {target} name")));
            }
            Ok(Value::Str(s.to_owned()))
        }
        Type::List { elem } => {
            let xs = raw.as_array().ok_or_else(not)?;
            let mut out = Vec::with_capacity(xs.len());
            for (i, x) in xs.iter().enumerate() {
                out.push(convert_filling(elem, x, room).map_err(|b| bad(b.code, format!("[{i}] {}", b.msg)))?);
            }
            Ok(Value::List(out))
        }
        Type::Map { elem } => {
            let m = raw.as_object().ok_or_else(not)?;
            let mut out = BTreeMap::new();
            for (k, x) in m {
                if !valid_key(k) {
                    return Err(bad(codes::NAME, format!("has the key {k:?}, which is not a valid key")));
                }
                out.insert(k.clone(), convert_filling(elem, x, room).map_err(|b| bad(b.code, format!("[{k:?}] {}", b.msg)))?);
            }
            Ok(Value::Map(out))
        }
        Type::Record { fields } => {
            let m = raw.as_object().ok_or_else(not)?;
            if let Some(k) = m.keys().find(|k| !fields.iter().any(|s| &s.name == *k)) {
                return Err(bad(codes::UNKNOWN, format!("has no sub-field {k:?}; a record here is {}", describe(t))));
            }
            let mut out = BTreeMap::new();
            for s in fields {
                match m.get(&s.name) {
                    None | Some(Json::Null) => {
                        if s.required {
                            return Err(bad(codes::REQUIRED, format!(".{} is required", s.name)));
                        }
                        let v = s.default.clone().unwrap_or(Value::Absent);
                        room.take(4 + encode(&v).0.len())?;
                        out.insert(s.id, v);
                    }
                    Some(x) => {
                        out.insert(s.id, convert_filling(&s.ty, x, room).map_err(|b| bad(b.code, format!(".{} {}", s.name, b.msg)))?);
                    }
                }
            }
            Ok(Value::Record(out))
        }
    }
}

fn range(n: i64, min: Option<i64>, max: Option<i64>, raw: &Json) -> Result<(), Bad> {
    let low = min.is_some_and(|m| n < m);
    let high = max.is_some_and(|m| n > m);
    if !low && !high {
        return Ok(());
    }
    let b = match (min, max) {
        (Some(a), Some(b)) => format!("between {a} and {b}"),
        (Some(a), None) => format!("at least {a}"),
        (None, Some(b)) => format!("at most {b}"),
        (None, None) => "in range".to_owned(),
    };
    Err(bad(codes::RANGE, format!("must be {b}, got {raw}")))
}

/// "256Mi" or "1G" as bytes, "10s" or "500ms" as milliseconds.
fn quantity(unit: Unit, s: &str) -> Result<i64, String> {
    let split = s.find(|c: char| !c.is_ascii_digit()).unwrap_or(s.len());
    let (num, suffix) = s.split_at(split);
    let n: i64 = num.parse().map_err(|_| format!("{s:?} is not a number with a unit"))?;
    let mult: i64 = match (unit, suffix) {
        (Unit::Bytes, "") => 1,
        (Unit::Bytes, "k") => 1_000,
        (Unit::Bytes, "M") => 1_000_000,
        (Unit::Bytes, "G") => 1_000_000_000,
        (Unit::Bytes, "T") => 1_000_000_000_000,
        (Unit::Bytes, "Ki") => 1 << 10,
        (Unit::Bytes, "Mi") => 1 << 20,
        (Unit::Bytes, "Gi") => 1 << 30,
        (Unit::Bytes, "Ti") => 1 << 40,
        (Unit::Duration, "ms") => 1,
        (Unit::Duration, "s") => 1_000,
        (Unit::Duration, "m") => 60_000,
        (Unit::Duration, "h") => 3_600_000,
        (Unit::Bytes | Unit::Duration, _) => return Err(format!("{s:?} has no unit this field takes")),
    };
    n.checked_mul(mult).ok_or_else(|| format!("{s:?} is too large"))
}

// ---- Walker 2: a stored value in its authored form, as the API shows it. ----

/// A stored value as the API shows it: a quantity as its integer in the base unit, a record
/// by sub-field name, one it does not hold left out. A value that does not fit its type is a store fault, shown in words.
pub fn display(t: &Type, v: &Value) -> Json {
    if let Value::Absent = v {
        return Json::Null;
    }
    let fault = || json!(format!("(a stored value that does not fit its type: {v:?})"));
    match t {
        Type::Str { .. } | Type::Enum { .. } | Type::Ref { .. } => {
            if let Value::Str(s) = v { Json::from(s.as_str()) } else { fault() }
        }
        Type::Int { .. } | Type::Quantity { .. } => {
            if let Value::Int(n) = v { Json::from(*n) } else { fault() }
        }
        Type::Bool => {
            if let Value::Bool(b) = v { Json::from(*b) } else { fault() }
        }
        Type::List { elem } => {
            if let Value::List(xs) = v { Json::Array(xs.iter().map(|x| display(elem, x)).collect()) } else { fault() }
        }
        Type::Map { elem } => {
            if let Value::Map(m) = v {
                Json::Object(m.iter().map(|(k, x)| (k.clone(), display(elem, x))).collect::<Map<_, _>>())
            } else {
                fault()
            }
        }
        Type::Record { fields } => {
            if let Value::Record(m) = v {
                Json::Object(fields.iter().filter_map(|s| m.get(&s.id).filter(|x| **x != Value::Absent).map(|x| (s.name.clone(), display(&s.ty, x)))).collect())
            } else {
                fault()
            }
        }
    }
}

// ---- Walker 3: where in a type its references sit. ----

/// The paths, below a field, of each reference its type can hold: "" for the field itself,
/// ".volume" for a record's sub-field. The kind check allows at most one per field, so a
/// reference is named by its field and its position alone.
pub fn ref_paths(t: &Type, prefix: &str, out: &mut Vec<String>) {
    match t {
        Type::Str { .. } | Type::Int { .. } | Type::Bool | Type::Enum { .. } | Type::Quantity { .. } => {}
        Type::Ref { .. } => out.push(prefix.to_owned()),
        Type::List { elem } | Type::Map { elem } => ref_paths(elem, prefix, out),
        Type::Record { fields } => {
            for s in fields {
                ref_paths(&s.ty, &format!("{prefix}.{}", s.name), out);
            }
        }
    }
}

// ---- Walker 4: the references a value holds. ----

/// One reference a value holds: its position (the list index, or a map key's place in sorted
/// order; 0 for a single reference), and the target's kind and name.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct RefUse {
    pub pos: u32,
    pub kind: String,
    pub name: String,
}

pub fn refs(t: &Type, v: &Value, pos: u32, out: &mut Vec<RefUse>) {
    if let Value::Absent = v {
        return;
    }
    match t {
        Type::Str { .. } | Type::Int { .. } | Type::Bool | Type::Enum { .. } | Type::Quantity { .. } => {}
        Type::Ref { target } => {
            if let Value::Str(s) = v {
                out.push(RefUse { pos, kind: target.clone(), name: s.clone() });
            }
        }
        Type::List { elem } => {
            if let Value::List(xs) = v {
                for (i, x) in xs.iter().enumerate() {
                    refs(elem, x, u32::try_from(i).unwrap_or(u32::MAX), out);
                }
            }
        }
        Type::Map { elem } => {
            if let Value::Map(m) = v {
                for (i, x) in m.values().enumerate() {
                    refs(elem, x, u32::try_from(i).unwrap_or(u32::MAX), out);
                }
            }
        }
        Type::Record { fields } => {
            if let Value::Record(m) = v {
                for s in fields {
                    if let Some(x) = m.get(&s.id) {
                        refs(&s.ty, x, pos, out);
                    }
                }
            }
        }
    }
}

// ---- Walker 5: a type in words, for refusals. ----

pub fn describe(t: &Type) -> String {
    match t {
        Type::Str { .. } => "a string".into(),
        Type::Int { .. } => "an integer".into(),
        Type::Bool => "true or false".into(),
        Type::Enum { values } => format!("one of {}", values.join(", ")),
        Type::Quantity { unit: Unit::Duration, .. } => "a duration such as \"10s\", or milliseconds".into(),
        Type::Quantity { unit: Unit::Bytes, .. } => "a byte count such as \"256Mi\", or bytes".into(),
        Type::Ref { target } => format!("the name of a {target}"),
        Type::List { elem } => format!("a list of {}", describe(elem)),
        Type::Map { elem } => format!("a map of {} by key", describe(elem)),
        Type::Record { fields } => {
            let parts: Vec<String> = fields.iter().map(|s| format!("{}: {}", s.name, describe(&s.ty))).collect();
            format!("a record {{{}}}", parts.join(", "))
        }
    }
}

// ---- Walker 6: a type in its definition form, as stored in a kind object and shown. ----

pub fn type_json(t: &Type) -> Json {
    let mut m = Map::new();
    let base = match t {
        Type::Str { max_len } => {
            if let Some(n) = max_len {
                m.insert("max_len".into(), json!(n));
            }
            "string"
        }
        Type::Int { min, max } => {
            bounds(&mut m, *min, *max);
            "int"
        }
        Type::Bool => "bool",
        Type::Enum { values } => {
            m.insert("values".into(), json!(values));
            "enum"
        }
        Type::Quantity { unit, min, max } => {
            let u = match unit {
                Unit::Bytes => "bytes",
                Unit::Duration => "duration",
            };
            m.insert("unit".into(), json!(u));
            bounds(&mut m, *min, *max);
            "quantity"
        }
        Type::Ref { target } => {
            m.insert("ref".into(), json!(target));
            "ref"
        }
        Type::List { elem } => {
            m.insert("elem".into(), type_json(elem));
            "list"
        }
        Type::Map { elem } => {
            m.insert("elem".into(), type_json(elem));
            "map"
        }
        Type::Record { fields } => {
            m.insert("fields".into(), Json::Array(fields.iter().map(field_json).collect()));
            "record"
        }
    };
    m.insert("base".into(), json!(base));
    Json::Object(m)
}

fn bounds(m: &mut Map<String, Json>, min: Option<i64>, max: Option<i64>) {
    if let Some(n) = min {
        m.insert("min".into(), json!(n));
    }
    if let Some(n) = max {
        m.insert("max".into(), json!(n));
    }
}

/// A field in its stored definition form, with its identity.
pub fn field_json(f: &SubField) -> Json {
    let mut m = Map::new();
    m.insert("id".into(), json!(f.id.0));
    m.insert("name".into(), json!(f.name));
    m.insert("type".into(), type_json(&f.ty));
    if f.required {
        m.insert("required".into(), json!(true));
    }
    if let Some(d) = &f.default {
        m.insert("default".into(), display(&f.ty, d));
    }
    let effect = match f.effect {
        Effect::Live => "live",
        Effect::Restart => "restart",
        Effect::Replace => "replace",
    };
    m.insert("effect".into(), json!(effect));
    if f.indexed {
        m.insert("indexed".into(), json!(true));
    }
    Json::Object(m)
}

// ---- Walker 7: two types that hold the same values (a kind change's compatibility). ----

/// Whether a value stored under `a` is a value of `b` with no conversion: the same construct,
/// unit, reference target and record shape. Bounds, lengths and enum values may differ: a
/// narrowing is not refused here.
pub fn same_type(a: &Type, b: &Type) -> bool {
    if std::mem::discriminant(a) != std::mem::discriminant(b) {
        return false;
    }
    match a {
        Type::Str { .. } | Type::Int { .. } | Type::Bool | Type::Enum { .. } => true,
        Type::Quantity { unit, .. } => {
            if let Type::Quantity { unit: u, .. } = b { unit == u } else { false }
        }
        Type::Ref { target } => {
            if let Type::Ref { target: t } = b { target == t } else { false }
        }
        Type::List { elem } => {
            if let Type::List { elem: e } = b { same_type(elem, e) } else { false }
        }
        Type::Map { elem } => {
            if let Type::Map { elem: e } = b { same_type(elem, e) } else { false }
        }
        Type::Record { fields } => {
            if let Type::Record { fields: f } = b {
                fields.len() == f.len() && fields.iter().zip(f).all(|(x, y)| x.name == y.name && same_type(&x.ty, &y.ty))
            } else {
                false
            }
        }
    }
}

// ---- Walker 8: carry sub-field identities from a kind's previous revision. ----

/// Gives each record sub-field of `new` the identity of the sub-field of the same name in
/// `old`, so a kind change keeps the identities values are keyed by. Sub-fields with no
/// match keep identity 0, for `assign`.
pub fn carry_ids(new: &mut Type, old: &Type) {
    match new {
        Type::Str { .. } | Type::Int { .. } | Type::Bool | Type::Enum { .. } | Type::Quantity { .. } | Type::Ref { .. } => {}
        Type::List { elem } => {
            if let Type::List { elem: o } = old {
                carry_ids(elem, o);
            }
        }
        Type::Map { elem } => {
            if let Type::Map { elem: o } = old {
                carry_ids(elem, o);
            }
        }
        Type::Record { fields } => {
            if let Type::Record { fields: o } = old {
                for s in fields.iter_mut() {
                    if let Some(p) = o.iter().find(|p| p.name == s.name) {
                        s.id = p.id;
                        carry_ids(&mut s.ty, &p.ty);
                    }
                }
            }
        }
    }
}

// ---- Walker 9: give every record sub-field without one an identity. ----

/// Numbers each sub-field still at identity 0 from `next`, depth first.
pub fn assign(t: &mut Type, next: &mut u32) {
    match t {
        Type::Str { .. } | Type::Int { .. } | Type::Bool | Type::Enum { .. } | Type::Quantity { .. } | Type::Ref { .. } => {}
        Type::List { elem } | Type::Map { elem } => assign(elem, next),
        Type::Record { fields } => {
            for s in fields.iter_mut() {
                if s.id.0 == 0 {
                    *next += 1;
                    s.id = FieldId(*next);
                }
                assign(&mut s.ty, next);
            }
        }
    }
}

// ---- Reading a type from its definition form. Not a walker: it matches on text. ----

/// Reads a type from its definition form. A construct the kind that describes kinds names and
/// this release does not build is refused with P0505; anything else unknown with P0102.
pub fn parse_type(j: &Json, room: &mut Room) -> Result<Type, Bad> {
    let m = j.as_object().ok_or_else(|| bad(codes::TYPE, format!("a type must be an object, got {j}")))?;
    let base = m.get("base").and_then(Json::as_str).ok_or_else(|| bad(codes::TYPE, "a type needs a base".into()))?;
    let allowed: &[&str] = match base {
        "string" => &["base", "max_len"],
        "int" => &["base", "min", "max"],
        "bool" => &["base"],
        "enum" => &["base", "values"],
        "quantity" => &["base", "unit", "min", "max"],
        "ref" => &["base", "ref"],
        "list" | "map" => &["base", "elem"],
        "record" => &["base", "fields"],
        "tagged" | "labels" | "secret" | "union" => {
            return Err(bad(codes::NOT_BUILT, format!("the construct {base} is not built in this release")));
        }
        other => return Err(bad(codes::TYPE, format!("no construct {other:?}"))),
    };
    if let Some(k) = m.keys().find(|k| !allowed.contains(&k.as_str())) {
        return Err(bad(codes::UNKNOWN, format!("a {base} type has no key {k:?}")));
    }
    let int = |k: &str| -> Result<Option<i64>, Bad> {
        match m.get(k) {
            None | Some(Json::Null) => Ok(None),
            Some(x) => x.as_i64().map(Some).ok_or_else(|| bad(codes::TYPE, format!("{k} must be an integer, got {x}"))),
        }
    };
    let ty = match base {
        "string" => {
            let max_len = match int("max_len")? {
                None => None,
                Some(n) => Some(u32::try_from(n).map_err(|_| bad(codes::RANGE, format!("max_len {n} is out of range")))?),
            };
            Type::Str { max_len }
        }
        "int" => Type::Int { min: int("min")?, max: int("max")? },
        "bool" => Type::Bool,
        "enum" => {
            let vs = m.get("values").and_then(Json::as_array).ok_or_else(|| bad(codes::TYPE, "an enum needs values".into()))?;
            let mut values = Vec::new();
            for v in vs {
                values.push(v.as_str().ok_or_else(|| bad(codes::TYPE, format!("an enum value must be a string, got {v}")))?.to_owned());
            }
            if values.is_empty() {
                return Err(bad(codes::TYPE, "an enum needs at least one value".into()));
            }
            Type::Enum { values }
        }
        "quantity" => {
            let unit = match m.get("unit").and_then(Json::as_str) {
                Some("bytes") => Unit::Bytes,
                Some("duration") => Unit::Duration,
                Some(u) => return Err(bad(codes::ENUM, format!("a quantity's unit is bytes or duration, got {u:?}"))),
                None => return Err(bad(codes::REQUIRED, "a quantity needs a unit".into())),
            };
            Type::Quantity { unit, min: int("min")?, max: int("max")? }
        }
        "ref" => {
            let target = m.get("ref").and_then(Json::as_str).ok_or_else(|| bad(codes::REQUIRED, "a ref needs the kind it refers to".into()))?;
            // The release's own kinds have underscores in their names, as fields do.
            if !valid_name(target) && !valid_field_name(target) {
                return Err(bad(codes::NAME, format!("{target:?} is not a kind name")));
            }
            Type::Ref { target: target.to_owned() }
        }
        "list" | "map" => {
            let elem = m.get("elem").ok_or_else(|| bad(codes::REQUIRED, format!("a {base} needs elem")))?;
            let elem = Box::new(parse_type(elem, room)?);
            if base == "list" { Type::List { elem } } else { Type::Map { elem } }
        }
        _ => {
            let fs = m.get("fields").and_then(Json::as_array).ok_or_else(|| bad(codes::TYPE, "a record needs fields".into()))?;
            let mut fields = Vec::new();
            for f in fs {
                let (_, s) = parse_field(f, false, room)?;
                if fields.iter().any(|x: &SubField| x.name == s.name) {
                    return Err(bad(codes::TWICE, format!("the sub-field {} is named twice", s.name)));
                }
                fields.push(s);
            }
            Type::Record { fields }
        }
    };
    Ok(ty)
}

/// Reads one field from its definition form: its identity if given, and the field with
/// identity 0 when not. `top` allows the keys only a kind's own fields take.
pub fn parse_field(j: &Json, top: bool, room: &mut Room) -> Result<(Option<u32>, SubField), Bad> {
    let m = j.as_object().ok_or_else(|| bad(codes::TYPE, format!("a field must be an object, got {j}")))?;
    // A sub-field takes the same keys; its effect and index are the field's own and unused.
    let _ = top;
    let allowed: &[&str] = &["id", "name", "type", "required", "default", "effect", "indexed"];
    if let Some(k) = m.keys().find(|k| !allowed.contains(&k.as_str())) {
        return Err(bad(codes::UNKNOWN, format!("a field has no key {k:?}")));
    }
    let name = m.get("name").and_then(Json::as_str).ok_or_else(|| bad(codes::REQUIRED, "a field needs a name".into()))?;
    if !valid_field_name(name) {
        return Err(bad(codes::NAME, format!("{name:?} is not a valid field name")));
    }
    let id = match m.get("id") {
        None | Some(Json::Null) => None,
        Some(x) => Some(
            x.as_u64()
                .and_then(|n| u32::try_from(n).ok())
                .filter(|n| *n > 0)
                .ok_or_else(|| bad(codes::TYPE, format!("field {name}: id must be a positive integer, got {x}")))?,
        ),
    };
    let ty = parse_type(m.get("type").ok_or_else(|| bad(codes::REQUIRED, format!("field {name} needs a type")))?, room)
        .map_err(|b| bad(b.code, format!("field {name}: {}", b.msg)))?;
    let flag = |k: &str| -> Result<bool, Bad> {
        match m.get(k) {
            None | Some(Json::Null) => Ok(false),
            Some(x) => x.as_bool().ok_or_else(|| bad(codes::TYPE, format!("field {name}: {k} must be true or false, got {x}"))),
        }
    };
    let required = flag("required")?;
    let indexed = flag("indexed")?;
    let effect = match m.get("effect").and_then(Json::as_str) {
        None | Some("live") => Effect::Live,
        Some("restart") => Effect::Restart,
        Some("replace") => Effect::Replace,
        Some(e) => return Err(bad(codes::ENUM, format!("field {name}: effect is live, restart or replace, got {e:?}"))),
    };
    let default = match m.get("default") {
        None | Some(Json::Null) => None,
        Some(d) => Some(convert_filling(&ty, d, room).map_err(|b| bad(b.code, format!("field {name}: the default {}", b.msg)))?),
    };
    Ok((id, SubField { id: FieldId(id.unwrap_or(0)), name: name.to_owned(), ty, required, default, effect, indexed }))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn t(j: Json) -> Type {
        parse_type(&j, &mut Room::default()).expect("type")
    }

    #[test]
    fn convert_codes() {
        let s = t(json!({"base": "string", "max_len": 2}));
        assert_eq!(convert(&s, &json!(5)).map_err(|b| b.code), Err(codes::TYPE));
        assert_eq!(convert(&s, &json!("abc")).map_err(|b| b.code), Err(codes::RANGE));
        let q = t(json!({"base": "quantity", "unit": "bytes", "max": 1024}));
        assert_eq!(convert(&q, &json!("1Ki")), Ok(Value::Int(1024)));
        assert_eq!(convert(&q, &json!("2Ki")).map_err(|b| b.code), Err(codes::RANGE));
        assert_eq!(convert(&q, &json!("lots")).map_err(|b| b.code), Err(codes::TYPE));
        let d = t(json!({"base": "quantity", "unit": "duration"}));
        assert_eq!(convert(&d, &json!("5s")), Ok(Value::Int(5000)));
        let i = t(json!({"base": "int"}));
        assert_eq!(convert(&i, &json!(1.5)).map_err(|b| b.code), Err(codes::TYPE));
        let m = t(json!({"base": "map", "elem": {"base": "string"}}));
        assert_eq!(convert(&m, &json!({"Not A Key": "v"})).map_err(|b| b.code), Err(codes::NAME));
    }

    /// Two sub-fields of 5 bytes each left out: the room holds 838,860 such records.
    #[test]
    fn what_defaults_fill_in_is_bounded() {
        let subs = json!([{"name": "a", "type": {"base": "int"}}, {"name": "b", "type": {"base": "int"}}]);
        let list = t(json!({"base": "list", "elem": {"base": "record", "fields": subs}}));
        let of = |n: usize| convert(&list, &Json::Array(vec![json!({}); n])).map(|_| n).map_err(|b| b.code);
        let most = MAX_FILLED / 10;
        assert_eq!((of(most), of(most + 1)), (Ok(most), Err(codes::RANGE)));
    }

    #[test]
    fn display_round_trips_definition() {
        let j = json!({"base": "list", "elem": {"base": "record", "fields": [
            {"id": 4, "name": "volume", "type": {"base": "ref", "ref": "volume"}, "required": true, "effect": "live"}]}});
        let ty = t(j.clone());
        assert_eq!(type_json(&ty), j);
        let mut paths = Vec::new();
        ref_paths(&ty, "mounts", &mut paths);
        assert_eq!(paths, vec!["mounts.volume".to_owned()]);
    }
}
