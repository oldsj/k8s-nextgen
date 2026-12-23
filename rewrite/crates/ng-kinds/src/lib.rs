//! The type system: the type tree and the value tree as closed enums, their walkers, the
//! check of a kind object, the seed, and the encoding of a value to `Raw`.
#![forbid(unsafe_code)]

pub mod codes;
mod controller;
pub mod image;
mod kind;
mod migrate;
mod release;
mod seed;
mod types;
mod value;
mod written;

pub use controller::{ANY_KIND, CONTROLLER, Check, Clock, Declaration, Due, DueForm, ENDS, FieldRead, OWN_SECRETS, Observation, PathStep, ReadField, Runs, order};
pub use kind::{Converges, KIND_KIND, KindBad, KindDef, PERSON_FIELDS, Writer, check_kind, kind_kind};
pub use migrate::{FieldBad, Step, convert_value, describe_steps, forward, stated};
use ng_model::Class;
pub use release::carry;
pub use seed::{MustResolve, NotBuilt, Seed, SeedController, SeedKind, parse_seed, seed};
pub use types::{
    Bad, Effect, RefUse, Room, SubField, Type, Unit, convert, describe, display, field_json, parse_field, parse_type, ref_paths, refs,
    same_type, type_json, valid_field_name, valid_name,
};
pub use value::{DecodeError, Value, decode, encode};
pub use written::{WRITTEN, Written, insert_fields};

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
