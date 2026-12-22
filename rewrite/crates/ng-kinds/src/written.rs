//! What an object records of how it was written, under field identity 0, which no kind can use
//! (ADR 0002): the fields a default filled, and the kind revision its input was written in when
//! that was an older shape. The store keeps it as any other value.

use crate::kind::KindDef;
use crate::value::{Value, decode, encode};
use ng_model::{FieldId, Fields, Raw};
use std::collections::{BTreeMap, BTreeSet};

/// The identity the record is stored under.
pub const WRITTEN: FieldId = FieldId(0);
const DEFAULTED: FieldId = FieldId(1);
const SHAPE: FieldId = FieldId(2);

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Written {
    /// The fields whose stored value is a default nobody chose.
    pub defaulted: BTreeSet<FieldId>,
    /// The kind revision the input was written in, when it was an older shape.
    pub shape: Option<u64>,
}

impl Written {
    /// The record of an object's stored fields; an object without one has an empty record.
    pub fn of(fields: &Fields) -> Written {
        let Some(Ok(Value::Record(m))) = fields.get(&WRITTEN).map(decode) else { return Written::default() };
        let mut out = Written::default();
        if let Some(Value::List(ids)) = m.get(&DEFAULTED) {
            for id in ids {
                if let Value::Int(n) = id {
                    out.defaulted.extend(u32::try_from(*n).ok().map(FieldId));
                }
            }
        }
        if let Some(Value::Int(n)) = m.get(&SHAPE) {
            out.shape = u64::try_from(*n).ok();
        }
        out
    }

    /// The record as a value: absent when it says nothing.
    pub fn value(&self) -> Value {
        let mut m = BTreeMap::new();
        if !self.defaulted.is_empty() {
            m.insert(DEFAULTED, Value::List(self.defaulted.iter().map(|f| Value::Int(i64::from(f.0))).collect()));
        }
        if let Some(n) = self.shape {
            m.insert(SHAPE, Value::Int(i64::try_from(n).unwrap_or(i64::MAX)));
        }
        if m.is_empty() { Value::Absent } else { Value::Record(m) }
    }

    fn raw(&self) -> Option<Raw> {
        (self.value() != Value::Absent).then(|| encode(&self.value()))
    }
}

/// A new object's stored fields from the values given by name: a field left out takes its
/// default, and the object records that it did. For what the release itself writes.
pub fn insert_fields(def: &KindDef, given: &[(&str, Value)]) -> Fields {
    let mut out = Fields::new();
    let mut written = Written::default();
    for f in &def.fields {
        match (given.iter().find(|(n, _)| *n == f.name), &f.default) {
            (Some((_, v)), _) => {
                out.insert(f.id, encode(v));
            }
            (None, Some(d)) => {
                out.insert(f.id, encode(d));
                written.defaulted.insert(f.id);
            }
            (None, None) => {}
        }
    }
    out.extend(written.raw().map(|r| (WRITTEN, r)));
    out
}
