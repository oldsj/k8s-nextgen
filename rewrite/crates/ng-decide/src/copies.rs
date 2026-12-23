//! The facts a placement copies from its workload, and whether what runs is what is declared.

use alloc::string::{String, ToString};

/// By name. With [`ADDED`] it is the list `copies` of the kind `placement`, and a fact that is in
/// neither changes nothing that runs.
pub const COPIES: [&str; 12] = [
    "image",
    "command",
    "ports",
    "isolation",
    "lifecycle",
    "memory",
    "env",
    "mounts",
    "secrets",
    "secret_versions",
    "user",
    "files",
];

/// The facts that joined them since, each with the default its field came with, as JSON. A
/// placement made before has no copy, and its instance has run with that default: compared as
/// absent, the first start of a release would restart every instance there is. The value here
/// stays when the field's default moves later.
pub const ADDED: [(&str, &str); 2] = [("root_size", "268435456"), ("scratch", "[]")];

/// One copied fact's value. A fact a side does not hold reads as absent.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Fact {
    Absent,
    Json(String),
}

fn fact<'a>(facts: &'a [(String, Fact)], name: &str) -> &'a Fact {
    facts.iter().find(|(n, _)| n == name).map_or(&Fact::Absent, |(_, f)| f)
}

/// A placement runs a revision when every copied fact equals the revision's.
pub fn runs(placement: &[(String, Fact)], revision: &[(String, Fact)]) -> bool {
    let added = |facts, name, before: &str| match fact(facts, name) {
        Fact::Absent => Fact::Json(before.to_string()),
        held @ Fact::Json(_) => held.clone(),
    };
    COPIES.iter().all(|name| fact(placement, name) == fact(revision, name))
        && ADDED.iter().all(|(name, before)| added(placement, name, before) == added(revision, name, before))
}
