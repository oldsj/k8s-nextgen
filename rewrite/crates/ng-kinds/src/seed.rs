//! The seed: the kinds the release writes in the bootstrap entry, read from the data file
//! `rewrite/seed/kinds.json` and checked by the kind that describes kinds at start. The kinds
//! are data, not Rust types; the file holds the kinds the conformance cases touch.

use crate::kind::{KindDef, Writer, check_kind};
use serde_json::{Map, Value as Json};

const SEED: &str = include_str!("../../../seed/kinds.json");

/// One seed kind and the fields the release's code reads. A person may change no field of it,
/// and is told which rule refuses: P0501 for a field the code reads, P0519 for any other.
#[derive(Clone, Debug)]
pub struct SeedKind {
    pub name: String,
    pub def: KindDef,
    pub reads: Vec<String>,
}

/// A reference a person's object must resolve at once, by a rule of the release that stands
/// in for policy (ADR 0008): its kind, its field path ("secrets.secret") and the code.
#[derive(Clone, Debug)]
pub struct MustResolve {
    pub kind: String,
    pub field: String,
    pub code: String,
}

#[derive(Clone, Debug)]
pub struct Seed {
    pub cluster_version: u32,
    pub kinds: Vec<SeedKind>,
    pub must_resolve: Vec<MustResolve>,
}

impl Seed {
    pub fn kind(&self, name: &str) -> Option<&SeedKind> {
        self.kinds.iter().find(|k| k.name == name)
    }
}

fn text<'a>(m: &'a Map<String, Json>, k: &str, what: &str) -> Result<&'a str, String> {
    m.get(k).and_then(Json::as_str).ok_or_else(|| format!("seed: {what} has no {k}"))
}

/// Reads and checks the seed. A kind's `reads` lists the fields the release's code reads; with
/// no list, the code reads every field of the kind.
pub fn seed() -> Result<Seed, String> {
    let j: Json = serde_json::from_str(SEED).map_err(|e| format!("seed: {e}"))?;
    let top = j.as_object().ok_or("seed: not an object")?;
    let cluster_version = top
        .get("cluster_version")
        .and_then(Json::as_u64)
        .and_then(|n| u32::try_from(n).ok())
        .ok_or("seed: no cluster_version")?;
    let mut kinds = Vec::new();
    for k in top.get("kinds").and_then(Json::as_array).ok_or("seed: no kinds")? {
        let m = k.as_object().ok_or("seed: a kind is not an object")?;
        let name = text(m, "name", "a kind")?.to_owned();
        let mut authored = Map::new();
        for key in ["class", "converges", "fields"] {
            if let Some(v) = m.get(key) {
                authored.insert(key.to_owned(), v.clone());
            }
        }
        let mut def = check_kind(&name, &authored, None, Writer::Release).map_err(|e| format!("seed kind {name}: {e:?}"))?;
        def.root_only = m.get("root_only").and_then(Json::as_bool).unwrap_or(false);
        let reads: Vec<String> = match m.get("reads").and_then(Json::as_array) {
            Some(list) => list.iter().filter_map(Json::as_str).map(str::to_owned).collect(),
            None => def.fields.iter().map(|f| f.name.clone()).collect(),
        };
        if let Some(r) = reads.iter().find(|r| def.field(r).is_none()) {
            return Err(format!("seed kind {name}: reads names {r}, which is not one of its fields"));
        }
        if kinds.iter().any(|x: &SeedKind| x.name == name) || name == crate::kind::KIND_KIND {
            return Err(format!("seed: kind {name} given twice"));
        }
        kinds.push(SeedKind { name, def, reads });
    }
    let mut must_resolve = Vec::new();
    for r in top.get("must_resolve").and_then(Json::as_array).ok_or("seed: no must_resolve")? {
        let m = r.as_object().ok_or("seed: a must_resolve is not an object")?;
        must_resolve.push(MustResolve {
            kind: text(m, "kind", "a must_resolve")?.to_owned(),
            field: text(m, "field", "a must_resolve")?.to_owned(),
            code: text(m, "code", "a must_resolve")?.to_owned(),
        });
    }
    Ok(Seed { cluster_version, kinds, must_resolve })
}

#[cfg(test)]
mod tests {
    #[test]
    fn seed_checks() {
        let s = super::seed().expect("seed");
        let w = s.kind("workload").expect("workload");
        assert_eq!(w.def.field("image").map(|f| f.id.0), Some(1));
        assert!(s.kind("gateway").is_some_and(|g| g.def.root_only));
    }
}
