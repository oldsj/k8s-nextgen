//! The type system: the type tree and the value tree as closed enums, their walkers, the
//! check of a kind object, the seed, and the encoding of a value to `Raw`.
#![forbid(unsafe_code)]

pub mod codes;
mod kind;
mod seed;
mod types;
mod value;

pub use kind::{Convert, Converges, KIND_KIND, KindBad, KindDef, Writer, check_kind, kind_kind, migration_steps};
pub use seed::{MustResolve, Seed, SeedKind, seed};
pub use types::{
    Bad, Effect, RefUse, SubField, Type, Unit, convert, describe, display, field_json, parse_field, parse_type, ref_paths, refs,
    same_type, type_json, valid_field_name, valid_name,
};
pub use value::{DecodeError, Value, decode, encode};

/// The mistake of `checks/compile/wildcard`: a wildcard arm on each of the four enums the plan
/// names. Clippy must refuse each one; without the feature the code is clean.
#[cfg(feature = "mistake-wildcard")]
pub mod mistake_wildcard {
    use super::{Type, Value};
    use ng_model::{Op, Verdict};

    pub fn on_type(t: &Type) -> bool {
        match t {
            Type::Bool => true,
            _ => false,
        }
    }

    pub fn on_value(v: &Value) -> bool {
        match v {
            Value::Absent => true,
            _ => false,
        }
    }

    pub fn on_op(o: Op) -> bool {
        match o {
            Op::Insert => true,
            _ => false,
        }
    }

    pub fn on_verdict(v: Verdict) -> bool {
        match v {
            Verdict::Applied => true,
            _ => false,
        }
    }
}
