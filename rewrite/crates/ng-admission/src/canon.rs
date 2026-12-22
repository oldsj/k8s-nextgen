//! The canonical diff: what a changeset does, in a form that does not depend on the order of
//! its changes or on the identities it draws for new objects, and its SHA-256.
//!
//! Objects are sorted by kind and name. A new object is "new:KIND/NAME" wherever it is named,
//! so two evaluations of one changeset hash the same though each draws fresh identities. An
//! existing object is named by identity and the revision it follows, so a changeset approved
//! against one revision of an object does not hash the same against another, nor against a
//! new object of the same name.

use ng_model::{Hash, Id, Raw};
use serde_json::{Map, Value as Json, json};
use sha2::{Digest, Sha256};
use std::collections::HashMap;

pub(crate) struct Obj {
    pub op: &'static str,
    pub kind: String,
    pub name: String,
    pub id: Id,
    pub prev: u64,
    /// Changed fields: identity, old value (None for a new object), new value.
    pub fields: Vec<(u32, Option<Raw>, Raw)>,
}

pub(crate) struct RefSet {
    pub from: Id,
    pub field: u32,
    /// Position, target kind, scope tenant, target name, target.
    pub refs: Vec<(u32, Id, Id, String, Option<Id>)>,
}

pub(crate) struct Resolve {
    pub from: Id,
    pub field: u32,
    pub pos: u32,
    pub target: Id,
}

fn hex(b: &[u8]) -> String {
    b.iter().map(|x| format!("{x:02x}")).collect()
}

/// The canonical diff of a changeset in the tenant `home`, as JSON text, and its hash. `new` names
/// each identity drawn for a new object as "new:KIND/NAME". A reference that leaves `home` is
/// there by its kind and name alone, for every caller: whether the name exists would otherwise
/// show in the hash (ADR 0022).
pub(crate) fn canonical(home: Id, objs: &[Obj], refs: &[RefSet], resolves: &[Resolve], new: &HashMap<Id, String>) -> (String, Hash) {
    let name = |id: &Id| new.get(id).cloned().unwrap_or_else(|| hex(&id.0));
    let mut objects: Vec<(String, String, Json)> = objs
        .iter()
        .map(|o| {
            let mut fields: Vec<&(u32, Option<Raw>, Raw)> = o.fields.iter().collect();
            fields.sort_by_key(|f| f.0);
            let fields: Vec<Json> =
                fields.iter().map(|(id, old, new)| json!([id, old.as_ref().map(|r| hex(&r.0)), hex(&new.0)])).collect();
            let mut m = Map::new();
            m.insert("op".into(), json!(o.op));
            m.insert("kind".into(), json!(o.kind));
            m.insert("name".into(), json!(o.name));
            m.insert("id".into(), json!(name(&o.id)));
            m.insert("prev".into(), json!(o.prev));
            m.insert("fields".into(), Json::Array(fields));
            (o.kind.clone(), o.name.clone(), Json::Object(m))
        })
        .collect();
    objects.sort_by(|a, b| (&a.0, &a.1).cmp(&(&b.0, &b.1)));
    let mut sets: Vec<(String, u32, Json)> = refs
        .iter()
        .map(|s| {
            let mut rs: Vec<&(u32, Id, Id, String, Option<Id>)> = s.refs.iter().collect();
            rs.sort_by_key(|r| r.0);
            let rs: Vec<Json> = rs
                .iter()
                .map(|(pos, kind, tenant, n, target)| {
                    let target = if *tenant == home { json!(target.as_ref().map(&name)) } else { json!("outside") };
                    json!([pos, hex(&kind.0), hex(&tenant.0), n, target])
                })
                .collect();
            (name(&s.from), s.field, json!([name(&s.from), s.field, rs]))
        })
        .collect();
    sets.sort_by(|a, b| (&a.0, a.1).cmp(&(&b.0, b.1)));
    let mut res: Vec<(String, u32, u32, Json)> = resolves
        .iter()
        .map(|r| (name(&r.from), r.field, r.pos, json!([name(&r.from), r.field, r.pos, name(&r.target)])))
        .collect();
    res.sort_by(|a, b| (&a.0, a.1, a.2).cmp(&(&b.0, b.1, b.2)));
    let doc = json!([
        objects.into_iter().map(|o| o.2).collect::<Vec<_>>(),
        sets.into_iter().map(|s| s.2).collect::<Vec<_>>(),
        res.into_iter().map(|r| r.3).collect::<Vec<_>>(),
    ]);
    let text = doc.to_string();
    let h: [u8; 32] = Sha256::digest(text.as_bytes()).into();
    (text, Hash(h))
}

/// A hash as the API shows it.
pub(crate) fn hash_text(h: &Hash) -> String {
    format!("sha256:{}", hex(&h.0))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn obj(kind: &str, name: &str, id: u8, value: u8) -> Obj {
        Obj { op: "insert", kind: kind.into(), name: name.into(), id: Id([id; 16]), prev: 0, fields: vec![(1, None, Raw(vec![value]))] }
    }

    fn news(pairs: &[(u8, &str)]) -> HashMap<Id, String> {
        pairs.iter().map(|(i, n)| (Id([*i; 16]), format!("new:workload/{n}"))).collect()
    }

    #[test]
    fn order_and_new_identities_do_not_count() {
        let a = canonical(Id([0; 16]), &[obj("workload", "api", 1, 7), obj("workload", "web", 2, 7)], &[], &[], &news(&[(1, "api"), (2, "web")]));
        let b = canonical(Id([0; 16]), &[obj("workload", "web", 9, 7), obj("workload", "api", 8, 7)], &[], &[], &news(&[(8, "api"), (9, "web")]));
        assert_eq!(a.1, b.1);
    }

    #[test]
    fn a_value_or_an_old_identity_counts() {
        let a = canonical(Id([0; 16]), &[obj("workload", "api", 1, 7)], &[], &[], &news(&[(1, "api")]));
        let b = canonical(Id([0; 16]), &[obj("workload", "api", 1, 8)], &[], &[], &news(&[(1, "api")]));
        assert_ne!(a.1, b.1);
        let c = canonical(Id([0; 16]), &[obj("workload", "api", 1, 7)], &[], &[], &HashMap::new());
        assert_ne!(a.1, c.1);
    }
}
