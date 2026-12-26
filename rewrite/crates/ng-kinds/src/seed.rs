//! The seed: what the release writes in the bootstrap entry, and brings to an older store in one
//! finalize entry: its kinds and its controllers' declarations. It is read from the data file
//! `rewrite/seed/kinds.json` and checked at start. The kinds are data, not Rust types. The file
//! states the identity of every field and sub-field, so that a new store and one carried here by
//! releases hold the same definitions (ADR 0020). An identity that a field had is not given again:
//! 13 and 14 of `secret`, and 5 and 7 of `volume`, are such.

use crate::controller::{CONTROLLER, Declaration, check_declarations};
use crate::kind::{KIND_KIND, KindDef, PERSON_FIELDS, Writer, check_kind};
use crate::migrate::stated;
use crate::types::Type;
use crate::value::Value;
use crate::written::insert_fields;
use ng_model::Fields;
use ng_model::raise::RELEASE;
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

/// One controller's declaration, and the fields of the `controller` object that holds it.
#[derive(Clone, Debug)]
pub struct SeedController {
    pub declaration: Declaration,
    pub fields: Fields,
}

/// A reference a person's object must resolve at once, by a rule of the release that stands
/// in for policy (ADR 0008): its kind, its field path ("secrets.secret") and the code.
#[derive(Clone, Debug)]
pub struct MustResolve {
    pub kind: String,
    pub field: String,
    pub code: String,
}

/// A kind, one field of one, or some values of a field, that a person may not write yet: the seed
/// declares its shape and this release has nothing that acts on it, or the field is the turn's to
/// record. A put is refused rather than kept with no effect.
#[derive(Clone, Debug)]
pub struct NotBuilt {
    pub kind: String,
    pub field: Option<String>,
    /// The values of the field that are refused. None is named: every one but the default.
    pub values: Vec<String>,
    pub what: String,
}

#[derive(Clone, Debug)]
pub struct Seed {
    pub cluster_version: u32,
    pub kinds: Vec<SeedKind>,
    pub controllers: Vec<SeedController>,
    pub must_resolve: Vec<MustResolve>,
    pub not_built: Vec<NotBuilt>,
}

impl Seed {
    pub fn kind(&self, name: &str) -> Option<&SeedKind> {
        self.kinds.iter().find(|k| k.name == name)
    }
}

fn text<'a>(m: &'a Map<String, Json>, k: &str, what: &str) -> Result<&'a str, String> {
    m.get(k).and_then(Json::as_str).ok_or_else(|| format!("seed: {what} has no {k}"))
}

/// The first field or sub-field, by its path, whose identity a field list does not state, or
/// states in the range a person's fields take.
fn unstated(j: &Json, at: &str) -> Option<String> {
    let inner = j.get("elem").and_then(|e| unstated(e, at));
    inner.or_else(|| {
        j.get("fields").and_then(Json::as_array)?.iter().find_map(|f| {
            let at = format!("{at}.{}", f["name"].as_str().unwrap_or("?"));
            let id = f.get("id").and_then(Json::as_u64).filter(|n| *n > 0 && *n < u64::from(PERSON_FIELDS));
            if id.is_none() { Some(at) } else { unstated(&f["type"], &at) }
        })
    })
}

/// This release's seed.
pub fn seed() -> Result<Seed, String> {
    // The file says it too, and a test holds the two together; a build with `next-release` is ahead of it.
    Ok(Seed { cluster_version: RELEASE, ..parse_seed(SEED)? })
}

/// Reads and checks a seed. A kind's `reads` lists the fields the release's code reads; with no
/// list, the code reads every field of the kind.
pub fn parse_seed(json: &str) -> Result<Seed, String> {
    let j: Json = serde_json::from_str(json).map_err(|e| format!("seed: {e}"))?;
    let top = j.as_object().ok_or("seed: not an object")?;
    let cluster_version = top
        .get("cluster_version")
        .and_then(Json::as_u64)
        .and_then(|n| u32::try_from(n).ok())
        .ok_or("seed: no cluster_version")?;
    let mut kinds: Vec<SeedKind> = Vec::new();
    for k in top.get("kinds").and_then(Json::as_array).ok_or("seed: no kinds")? {
        let mut authored = k.as_object().ok_or("seed: a kind is not an object")?.clone();
        let name = text(&authored, "name", "a kind")?.to_owned();
        if let Some(at) = unstated(k, &name) {
            return Err(format!("seed: {at} states no identity below {PERSON_FIELDS}"));
        }
        authored.remove("name");
        let reads = authored.remove("reads");
        let root_only = authored.remove("root_only").and_then(|b| b.as_bool()).unwrap_or(false);
        let mut def = check_kind(&name, &authored, None, Writer::Release).map_err(|e| format!("seed kind {name}: {e:?}"))?;
        def.root_only = root_only;
        let reads: Vec<String> = match reads.as_ref().and_then(Json::as_array) {
            Some(list) => list.iter().filter_map(Json::as_str).map(str::to_owned).collect(),
            None => def.fields.iter().map(|f| f.name.clone()).collect(),
        };
        if let Some(r) = reads.iter().find(|r| def.field(r).is_none()) {
            return Err(format!("seed kind {name}: reads names {r}, which is not one of its fields"));
        }
        if kinds.iter().any(|x| x.name == name) || name == KIND_KIND {
            return Err(format!("seed: kind {name} given twice"));
        }
        kinds.push(SeedKind { name, def, reads });
    }
    // A copied fact is a field of both kinds.
    for k in &kinds {
        for c in &k.def.copies {
            let from = c.split_once('.').and_then(|(of, f)| kinds.iter().find(|x| x.name == of)?.def.field(f));
            if from.is_none_or(|f| k.def.field(&f.name).is_none()) {
                return Err(format!("seed kind {}: it copies {c}, which is not a field of both kinds", k.name));
            }
        }
    }
    let mut controllers: Vec<SeedController> = Vec::new();
    for c in top.get("controllers").and_then(Json::as_array).into_iter().flatten() {
        let mut fields = c.as_object().ok_or("seed: a controller is not an object")?.clone();
        let name = text(&fields, "name", "a controller")?.to_owned();
        fields.remove("name");
        let kind = kinds.iter().find(|k| k.name == CONTROLLER).ok_or("seed: there are controllers and no controller kind")?;
        let values = stated(CONTROLLER, &kind.def, &fields).map_err(|b| format!("seed controller {name}: {b:?}"))?;
        let named: Vec<(&str, Value)> = values.into_iter().filter_map(|(id, v)| Some((kind.def.by_id(id)?.name.as_str(), v))).collect();
        let fields = insert_fields(&kind.def, &named);
        if controllers.iter().any(|x| x.declaration.name == name) {
            return Err(format!("seed: controller {name} given twice"));
        }
        controllers.push(SeedController { declaration: Declaration::of(&name, &kind.def, &fields).map_err(|e| format!("seed: {e}"))?, fields });
    }
    let ds: Vec<_> = controllers.iter().map(|c| c.declaration.clone()).collect();
    check_declarations(&ds, &|n| kinds.iter().find(|k| k.name == n).map(|k| k.def.clone())).map_err(|e| format!("seed: {}", e.join("; ")))?;
    let mut must_resolve = Vec::new();
    for r in top.get("must_resolve").and_then(Json::as_array).ok_or("seed: no must_resolve")? {
        let m = r.as_object().ok_or("seed: a must_resolve is not an object")?;
        must_resolve.push(MustResolve {
            kind: text(m, "kind", "a must_resolve")?.to_owned(),
            field: text(m, "field", "a must_resolve")?.to_owned(),
            code: text(m, "code", "a must_resolve")?.to_owned(),
        });
    }
    let mut not_built = Vec::new();
    for r in top.get("not_built").and_then(Json::as_array).into_iter().flatten() {
        let m = r.as_object().ok_or("seed: a not_built is not an object")?;
        let kind = text(m, "kind", "a not_built")?.to_owned();
        let field = m.get("field").and_then(Json::as_str).map(str::to_owned);
        let def = kinds.iter().find(|k| k.name == kind).map(|k| &k.def).ok_or_else(|| format!("seed: not_built names {kind}, which is not a kind"))?;
        if let Some(f) = field.as_ref().filter(|f| def.field(f).is_none()) {
            return Err(format!("seed: not_built names {kind}.{f}, which does not exist"));
        }
        let values: Vec<String> = m.get("values").and_then(Json::as_array).into_iter().flatten().map(|v| v.as_str().unwrap_or_default().to_owned()).collect();
        let of = field.as_ref().and_then(|f| def.field(f)).map(|f| &f.ty);
        if let Some(v) = values.iter().find(|v| !matches!(of, Some(Type::Enum { values }) if values.contains(v))) {
            return Err(format!("seed: not_built names the value {v:?} of {kind}, which is none of a field it names"));
        }
        not_built.push(NotBuilt { kind, field, values, what: text(m, "what", "a not_built")?.to_owned() });
    }
    Ok(Seed { cluster_version, kinds, controllers, must_resolve, not_built })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::codes;
    use serde_json::json;

    #[test]
    fn seed_checks() {
        let s = seed().expect("seed");
        let w = s.kind("workload").expect("workload");
        assert_eq!(w.def.field("image").map(|f| f.id.0), Some(1));
        assert!(s.kind("gateway").is_some_and(|g| g.def.root_only));
    }

    /// A field with no identity, a sub-field with none, one in a person's range, and a
    /// declaration that names no field: the seed is refused.
    #[test]
    fn a_seed_states_every_identity() {
        let kind = |f: Json| json!({"cluster_version": 1, "must_resolve": [], "kinds": [{"name": "k", "class": "declared", "fields": [f]}]}).to_string();
        let int = json!({"base": "int"});
        let rec = |sub: Json| json!({"base": "list", "elem": {"base": "record", "fields": [sub]}});
        assert!(parse_seed(&kind(json!({"id": 1, "name": "a", "type": rec(json!({"id": 2, "name": "b", "type": int}))}))).is_ok());
        for bad in [
            json!({"name": "a", "type": int}),
            json!({"id": PERSON_FIELDS, "name": "a", "type": int}),
            json!({"id": 1, "name": "a", "type": rec(json!({"name": "b", "type": int}))}),
            json!({"id": 1, "name": "a", "type": rec(json!({"id": 1, "name": "b", "type": int}))}),
        ] {
            assert!(parse_seed(&kind(bad.clone())).is_err(), "{bad}");
        }
    }

    #[test]
    fn a_declaration_names_what_exists_and_makes_no_cycle() {
        let mut j: Json = serde_json::from_str(SEED).expect("json");
        j["controllers"][1]["reads"][0]["field"] = json!("no_such");
        assert!(parse_seed(&j.to_string()).is_err_and(|e| e.contains(codes::DECL_UNKNOWN)));
        j["controllers"][1]["reads"][0]["field"] = json!("");
        j["controllers"][1]["observes"][0] = json!("node.weather");
        assert!(parse_seed(&j.to_string()).is_err_and(|e| e.contains(codes::DECL_UNKNOWN)));
        let reads = |k: &str| json!([{"kind": k, "path": "all"}]);
        j["controllers"] = json!([
            {"name": "a", "writes": ["instance"], "reads": reads("outcome")},
            {"name": "b", "writes": ["outcome"], "reads": reads("instance")}]);
        assert!(parse_seed(&j.to_string()).is_err_and(|e| e.contains(codes::DECL_CYCLE)));
    }
}
