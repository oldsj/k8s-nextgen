//! The type system: a kind's type tree as a closed enum, stored values, and the walkers this
//! slice needs (convert, display, refs, describe, and the id assignment at kind check).
//!
//! A kind is data (ADR 0001): its fields are read from a definition at run time, so no field
//! of an object is a Rust type. What is a Rust type is the set of constructs a definition may
//! use. Every walker matches on it with no wildcard arm, so a new construct is a compile error
//! in each walker until it is handled (feature `demo-walker`).

use serde::Deserialize;
use serde_json::{Map, Value as Json};
use std::collections::BTreeMap;

pub type FieldId = u32;

/// One field's type, as the kind that describes kinds allows it.
#[derive(Clone, Debug, Deserialize)]
#[serde(tag = "base", rename_all = "lowercase")]
pub enum Type {
    #[serde(rename = "string")]
    Str { max_len: Option<usize> },
    Int { min: Option<i64>, max: Option<i64> },
    Bool,
    Enum { values: Vec<String> },
    Quantity { unit: Unit, min: Option<i64>, max: Option<i64> },
    Ref {
        #[serde(rename = "ref")]
        target: String,
    },
    List { elem: Box<Type> },
    Map { elem: Box<Type> },
    Record { fields: Vec<SubField> },
    /// A construct the first build names and refuses (P0505): a tagged union. Added only by the
    /// `demo-walker` feature, to show the compiler naming each walker that must handle it.
    #[cfg(feature = "demo-walker")]
    Tagged { variants: Vec<SubField> },
}

#[derive(Clone, Copy, Debug, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "lowercase")]
pub enum Unit {
    Bytes,
    Duration,
}

#[derive(Clone, Debug, Deserialize)]
pub struct SubField {
    #[serde(skip)]
    pub id: FieldId,
    pub name: String,
    #[serde(rename = "type")]
    pub ty: Type,
    #[serde(default)]
    pub required: bool,
    #[serde(rename = "default")]
    pub default_json: Option<Json>,
    #[serde(skip)]
    pub default: Option<Value>,
}

/// A stored value. Records are keyed by sub-field identity, so a rename changes no value.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Value {
    Absent,
    Int(i64),
    Bool(bool),
    Str(String),
    List(Vec<Value>),
    Map(BTreeMap<String, Value>),
    Record(BTreeMap<FieldId, Value>),
}

/// A field of a kind: a sub-field at the top level, with an effect the plan shows.
pub type Field = SubField;

#[derive(Clone, Debug)]
pub struct Kind {
    pub name: String,
    pub fields: Vec<Field>,
    /// The kind lives only in the root tenant, and a reference to it resolves there from any
    /// tenant (the first build's rule standing in for offers).
    pub root_only: bool,
}

impl Kind {
    pub fn field(&self, name: &str) -> Option<&Field> {
        self.fields.iter().find(|f| f.name == name)
    }
}

/// A refusal of one value: a diagnosis code and the end of a sentence about the field.
#[derive(Debug)]
pub struct Bad {
    pub code: &'static str,
    pub msg: String,
}

pub const P_REQUIRED: &str = "P0101";
pub const P_TYPE: &str = "P0102";
pub const P_UNKNOWN: &str = "P0103";
pub const P_RANGE: &str = "P0104";
pub const P_ENUM: &str = "P0105";
pub const P_NAME: &str = "P0106";

fn bad(code: &'static str, msg: String) -> Bad {
    Bad { code, msg }
}

pub fn valid_name(s: &str) -> bool {
    let b = s.as_bytes();
    !b.is_empty()
        && b.len() <= 63
        && b.iter().all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || *c == b'-')
        && b[0] != b'-'
        && b[b.len() - 1] != b'-'
}

fn valid_key(s: &str) -> bool {
    let b = s.as_bytes();
    !b.is_empty()
        && b.len() <= 253
        && (b[0].is_ascii_alphabetic() || b[0] == b'_')
        && b.iter().all(|c| c.is_ascii_alphanumeric() || matches!(c, b'_' | b'.' | b'-'))
}

// ---- Walker 1: convert an authored value to its stored form, or refuse it. ----

pub fn convert(t: &Type, raw: &Json) -> Result<Value, Bad> {
    let got = || format!(", got {raw}");
    match t {
        Type::Str { max_len } => {
            let s = raw.as_str().ok_or_else(|| bad(P_TYPE, format!("must be {}{}", describe(t), got())))?;
            if let Some(m) = max_len
                && s.len() > *m
            {
                return Err(bad(P_RANGE, format!("must be at most {m} bytes long, got {}", s.len())));
            }
            Ok(Value::Str(s.to_owned()))
        }
        Type::Int { min, max } => {
            let n = raw.as_i64().ok_or_else(|| bad(P_TYPE, format!("must be {}{}", describe(t), got())))?;
            range(n, *min, *max, raw)?;
            Ok(Value::Int(n))
        }
        Type::Bool => raw.as_bool().map(Value::Bool).ok_or_else(|| bad(P_TYPE, format!("must be true or false{}", got()))),
        Type::Enum { values } => {
            let s = raw.as_str().ok_or_else(|| bad(P_TYPE, format!("must be {}{}", describe(t), got())))?;
            if !values.iter().any(|v| v == s) {
                return Err(bad(P_ENUM, format!("must be one of {}, got {s:?}", values.join(", "))));
            }
            Ok(Value::Str(s.to_owned()))
        }
        Type::Quantity { unit, min, max } => {
            let n = match (raw.as_i64(), raw.as_str()) {
                (Some(n), _) => n,
                (None, Some(s)) => quantity(*unit, s).map_err(|e| bad(P_TYPE, format!("must be {}: {e}", describe(t))))?,
                _ => return Err(bad(P_TYPE, format!("must be {}{}", describe(t), got()))),
            };
            if n < 0 {
                return Err(bad(P_RANGE, format!("must not be negative{}", got())));
            }
            range(n, *min, *max, raw)?;
            Ok(Value::Int(n))
        }
        Type::Ref { target } => {
            let s = raw.as_str().ok_or_else(|| bad(P_TYPE, format!("must be {}{}", describe(t), got())))?;
            if !valid_name(s) {
                return Err(bad(P_NAME, format!("refers to {s:?}, which is not a valid {target} name")));
            }
            Ok(Value::Str(s.to_owned()))
        }
        Type::List { elem } => {
            let xs = raw.as_array().ok_or_else(|| bad(P_TYPE, format!("must be {}{}", describe(t), got())))?;
            let mut out = Vec::with_capacity(xs.len());
            for (i, x) in xs.iter().enumerate() {
                out.push(convert(elem, x).map_err(|b| bad(b.code, format!("[{i}] {}", b.msg)))?);
            }
            Ok(Value::List(out))
        }
        Type::Map { elem } => {
            let m = raw.as_object().ok_or_else(|| bad(P_TYPE, format!("must be {}{}", describe(t), got())))?;
            let mut out = BTreeMap::new();
            for (k, x) in m {
                if !valid_key(k) {
                    return Err(bad(P_NAME, format!("has the key {k:?}, which is not a valid name")));
                }
                out.insert(k.clone(), convert(elem, x).map_err(|b| bad(b.code, format!("[{k:?}] {}", b.msg)))?);
            }
            Ok(Value::Map(out))
        }
        Type::Record { fields } => {
            let m = raw.as_object().ok_or_else(|| bad(P_TYPE, format!("must be {}{}", describe(t), got())))?;
            let mut out = BTreeMap::new();
            for s in fields {
                match m.get(&s.name) {
                    None | Some(Json::Null) if s.required => {
                        return Err(bad(P_REQUIRED, format!(".{} is required", s.name)));
                    }
                    None | Some(Json::Null) => {
                        if let Some(d) = &s.default {
                            out.insert(s.id, d.clone());
                        }
                    }
                    Some(x) => {
                        out.insert(s.id, convert(&s.ty, x).map_err(|b| bad(b.code, format!(".{} {}", s.name, b.msg)))?);
                    }
                }
            }
            if let Some(k) = m.keys().find(|k| !fields.iter().any(|s| &s.name == *k)) {
                return Err(bad(P_UNKNOWN, format!(" has no sub-field {k:?}; a record here is {}", describe(t))));
            }
            Ok(Value::Record(out))
        }
    }
}

fn range(n: i64, min: Option<i64>, max: Option<i64>, raw: &Json) -> Result<(), Bad> {
    if min.is_some_and(|m| n < m) || max.is_some_and(|m| n > m) {
        let b = match (min, max) {
            (Some(a), Some(b)) => format!("between {a} and {b}"),
            (Some(a), None) => format!("at least {a}"),
            (None, Some(b)) => format!("at most {b}"),
            (None, None) => unreachable!(),
        };
        return Err(bad(P_RANGE, format!("must be {b}, got {raw}")));
    }
    Ok(())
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
        _ => return Err(format!("{s:?} has no unit this field takes")),
    };
    n.checked_mul(mult).ok_or_else(|| format!("{s:?} is too large"))
}

// ---- Walker 2: a stored value in its authored form, as the API shows it. ----

pub fn display(t: &Type, v: &Value) -> Json {
    if let Value::Absent = v {
        return Json::Null;
    }
    match (t, v) {
        (Type::Str { .. } | Type::Enum { .. } | Type::Ref { .. }, Value::Str(s)) => Json::from(s.as_str()),
        (Type::Int { .. } | Type::Quantity { .. }, Value::Int(n)) => Json::from(*n),
        (Type::Bool, Value::Bool(b)) => Json::from(*b),
        (Type::List { elem }, Value::List(xs)) => Json::Array(xs.iter().map(|x| display(elem, x)).collect()),
        (Type::Map { elem }, Value::Map(m)) => {
            Json::Object(m.iter().map(|(k, x)| (k.clone(), display(elem, x))).collect::<Map<_, _>>())
        }
        (Type::Record { fields }, Value::Record(m)) => Json::Object(
            fields.iter().filter_map(|s| m.get(&s.id).map(|x| (s.name.clone(), display(&s.ty, x)))).collect(),
        ),
        // A value that does not fit its type is a store fault, shown as it is.
        (Type::Str { .. } | Type::Enum { .. } | Type::Ref { .. } | Type::Int { .. } | Type::Quantity { .. }, _)
        | (Type::Bool | Type::List { .. } | Type::Map { .. } | Type::Record { .. }, _) => canonical(v),
    }
}

/// A value in a canonical JSON form, for the diff hash. Matched on the value, not the type.
pub fn canonical(v: &Value) -> Json {
    match v {
        Value::Absent => serde_json::json!({"a": true}),
        Value::Int(n) => serde_json::json!({"i": n}),
        Value::Bool(b) => serde_json::json!({"b": b}),
        Value::Str(s) => serde_json::json!({"s": s}),
        Value::List(xs) => serde_json::json!({"l": xs.iter().map(canonical).collect::<Vec<_>>()}),
        Value::Map(m) => serde_json::json!({"m": m.iter().map(|(k, x)| (k.clone(), canonical(x))).collect::<Map<_, _>>()}),
        Value::Record(m) => {
            serde_json::json!({"r": m.iter().map(|(k, x)| (k.to_string(), canonical(x))).collect::<Map<_, _>>()})
        }
    }
}

// ---- Walker 3: the references a value holds. ----

/// One reference: the field it is held in (its name, or "field.sub" inside a record), its
/// position (the list index, the record's index, or a map key's place in sorted order), and
/// the target's kind and name.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct RefUse {
    pub field: String,
    pub pos: usize,
    pub kind: String,
    pub name: String,
}

pub fn refs(field: &str, t: &Type, v: &Value, pos: usize, out: &mut Vec<RefUse>) {
    match (t, v) {
        (_, Value::Absent) => {}
        (Type::Ref { target }, Value::Str(s)) => {
            out.push(RefUse { field: field.to_owned(), pos, kind: target.clone(), name: s.clone() })
        }
        (Type::List { elem }, Value::List(xs)) => {
            for (i, x) in xs.iter().enumerate() {
                refs(field, elem, x, i, out);
            }
        }
        (Type::Map { elem }, Value::Map(m)) => {
            for (i, x) in m.values().enumerate() {
                refs(field, elem, x, i, out);
            }
        }
        (Type::Record { fields }, Value::Record(m)) => {
            for s in fields {
                if let Some(x) = m.get(&s.id) {
                    refs(&format!("{field}.{}", s.name), &s.ty, x, pos, out);
                }
            }
        }
        // No reference in a scalar, nor in a value that does not fit its type.
        (Type::Str { .. } | Type::Int { .. } | Type::Bool | Type::Enum { .. } | Type::Quantity { .. }, _)
        | (Type::Ref { .. } | Type::List { .. } | Type::Map { .. } | Type::Record { .. }, _) => {}
    }
}

// ---- Walker 4: a type in words, for refusals. ----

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
        Type::Map { elem } => format!("a map of {} by name", describe(elem)),
        Type::Record { fields } => {
            let parts: Vec<String> = fields.iter().map(|s| format!("{}: {}", s.name, describe(&s.ty))).collect();
            format!("records {{{}}}", parts.join(", "))
        }
    }
}

// ---- Walker 5: the kind check gives every sub-field an identity and converts defaults. ----

fn assign(t: &mut Type, next: &mut FieldId) -> Result<(), String> {
    match t {
        Type::Str { .. } | Type::Int { .. } | Type::Bool | Type::Enum { .. } | Type::Quantity { .. } | Type::Ref { .. } => {
            Ok(())
        }
        Type::List { elem } | Type::Map { elem } => assign(elem, next),
        Type::Record { fields } => {
            for s in fields.iter_mut() {
                *next += 1;
                s.id = *next;
                assign(&mut s.ty, next)?;
                s.default = match &s.default_json {
                    None => None,
                    Some(j) => Some(convert(&s.ty, j).map_err(|b| format!("{}: default {}", s.name, b.msg))?),
                };
            }
            Ok(())
        }
    }
}

/// Checks a kind definition, as the kind that describes kinds would: field identities from 1,
/// top-level first, then nested; every default converts to its stored form.
pub fn check_kind(name: &str, def: &Json, root_only: bool) -> Result<Kind, String> {
    #[derive(Deserialize)]
    #[serde(deny_unknown_fields)]
    struct Def {
        fields: Vec<SubField>,
    }
    let mut d: Def = serde_json::from_value(def.clone()).map_err(|e| format!("kind {name}: {e}"))?;
    let mut next: FieldId = 0;
    for f in d.fields.iter_mut() {
        next += 1;
        f.id = next;
        if !valid_name(&f.name.replace('_', "-")) {
            return Err(format!("kind {name}: field name {:?}", f.name));
        }
    }
    for f in d.fields.iter_mut() {
        assign(&mut f.ty, &mut next).map_err(|e| format!("kind {name}.{}: {e}", f.name))?;
        f.default = match &f.default_json {
            None => None,
            Some(j) => Some(convert(&f.ty, j).map_err(|b| format!("kind {name}.{}: default {}", f.name, b.msg))?),
        };
    }
    Ok(Kind { name: name.to_owned(), fields: d.fields, root_only })
}
