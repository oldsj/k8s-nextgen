//! What a release may bring to a kind it made (ADR 0002, ADR 0020): its own definition against
//! the one it wrote last, field by field, by the identities the seed states. A compatible change
//! rewrites no object. Anything else is refused with a code, and the store stays as it was.

use crate::codes;
use crate::kind::{KindBad, KindDef, kb, still_reads};
use crate::types::field_json;
use serde_json::Value as Json;
use std::collections::BTreeSet;

/// A kind of the store brought to a release's definition. `wrote` is the definition a release
/// last wrote, and `have` the one the store holds: a person may have added fields to it since,
/// and those are kept. None when the store's definition is the release's already.
pub fn carry(want: &KindDef, wrote: &KindDef, have: &KindDef) -> Result<Option<KindDef>, Vec<KindBad>> {
    let mut out = Vec::new();
    for (what, differs) in [
        ("class", want.class != wrote.class),
        ("converges", want.converges != wrote.converges),
        ("copies", !copies_grow(want, wrote)),
        ("root_only", want.root_only != wrote.root_only),
    ] {
        if differs {
            out.push(kb(codes::KIND_SHAPE, what, "a release does not change it".into()));
        }
    }
    let list = |d: &KindDef| d.fields.iter().map(field_json).collect::<Vec<_>>();
    fields("", &list(wrote), &list(want), true, &mut out);
    let code = |d: &Json| d.get("code").cloned();
    for d in &wrote.diagnoses {
        let still = want.diagnoses.iter().find(|n| code(n) == code(d)).is_some_and(|n| facts_grow(d, n));
        if !still {
            out.push(kb(codes::DIAGNOSIS_GONE, "diagnoses", format!("a release does not remove the diagnosis {}, or take away or change a fact of it", d["code"])));
        }
    }
    let mut def = want.clone();
    for f in have.fields.iter().filter(|f| wrote.by_id(f.id).is_none()) {
        if want.field(&f.name).is_some() {
            out.push(kb(codes::KIND_TAKEN, &f.name, "a person added a field of this name to the kind".into()));
        }
        def.fields.push(f.clone());
    }
    if !out.is_empty() {
        return Err(out);
    }
    def.next_field = want.next_field.max(have.next_field);
    def.accepts = have.accepts;
    still_reads(&mut def, have, &BTreeSet::new());
    let same = KindDef { migration: have.migration.clone(), ..def.clone() } == *have;
    Ok((!same).then_some(def))
}

/// Whether the copied facts are those of before, with none after them but of fields that are new
/// in this definition. A new field may be one a node must act on, so its copy arrives with it. The
/// decisions made before hold none, and what compares them says what that counts as.
fn copies_grow(want: &KindDef, wrote: &KindDef) -> bool {
    let new = |copy: &String| copy.split_once('.').is_some_and(|(_, f)| want.field(f).is_some() && wrote.field(f).is_none());
    want.copies.strip_prefix(wrote.copies.as_slice()).is_some_and(|more| more.iter().all(new))
}

/// Whether every fact a diagnosis had is there still, of the same type. One stored before is read by
/// the new definition, so a fact it may lack is not required: a new one is optional, and one that
/// was required may become so.
fn facts_grow(old: &Json, new: &Json) -> bool {
    let list = |d: &Json| d["facts"].as_array().cloned().unwrap_or_default();
    let required = |f: &Json| f.get("required") == Some(&Json::Bool(true));
    let named = |facts: &[Json], f: &Json| facts.iter().find(|x| x["name"] == f["name"]).cloned();
    let (was, is) = (list(old), list(new));
    let kept = was.iter().all(|f| named(&is, f).is_some_and(|n| n["type"] == f["type"]));
    kept && is.iter().filter(|f| required(f)).all(|f| named(&was, f).is_some_and(|o| required(&o)))
}

/// The changes between two field lists in their definition form: a kind's own fields when `top`,
/// else a record's sub-fields.
fn fields(at: &str, old: &[Json], new: &[Json], top: bool, out: &mut Vec<KindBad>) {
    let find = |list: &[Json], f: &Json| list.iter().find(|x| x["id"] == f["id"]).cloned();
    let name = |f: &Json| format!("{at}{} (field {})", f["name"].as_str().unwrap_or_default(), f["id"]);
    let on = |f: &Json, k: &str| f.get(k) == Some(&Json::Bool(true));
    for o in old {
        let at = name(o);
        let Some(n) = find(new, o) else {
            out.push(kb(codes::FIELD_REMOVED, &at, "a release does not remove a field".into()));
            continue;
        };
        types(&at, &o["type"], &n["type"], out);
        let (was, is) = (on(o, "required"), on(&n, "required"));
        if is && !was {
            out.push(kb(codes::NARROWED, &at, "it becomes required".into()));
        }
        // A new default is compatible for a field of the kind that had one: each object holds the
        // value it was given (ADR 0002). A record holds no such list, so its defaults stand.
        let moved = top && !was && !is && o.get("default").is_some() && n.get("default").is_some();
        if o.get("default") != n.get("default") && !moved && !(top && was && !is) {
            out.push(kb(codes::NOT_COMPATIBLE, &at, "a default is added, taken away or changed where an object would read another value".into()));
        }
        if o["name"] != n["name"] || o["effect"] != n["effect"] {
            out.push(kb(codes::NOT_COMPATIBLE, &at, "its name or its effect changes".into()));
        }
    }
    for n in new.iter().filter(|n| find(old, n).is_none()) {
        if on(n, "required") {
            out.push(kb(codes::FIELD_REQUIRED, &name(n), "a new field is not required: the objects there are have no value of it".into()));
        } else if !top && n.get("default").is_some() {
            out.push(kb(codes::NOT_COMPATIBLE, &name(n), "a new sub-field has no default: the records there are would read none".into()));
        }
    }
}

/// The changes between two types in their definition form.
fn types(at: &str, old: &Json, new: &Json, out: &mut Vec<KindBad>) {
    if ["base", "unit", "ref"].iter().any(|k| old.get(k) != new.get(k)) {
        out.push(kb(codes::FIELD_TYPE, at, "its type changes".into()));
        return;
    }
    let int = |j: &Json, k: &str| j.get(k).and_then(Json::as_i64);
    let above = |k: &str| int(new, k).is_some_and(|n| int(old, k).is_none_or(|o| n > o));
    let below = |k: &str| int(new, k).is_some_and(|n| int(old, k).is_none_or(|o| n < o));
    let values = |j: &Json| j.get("values").and_then(Json::as_array).cloned().unwrap_or_default();
    let kept = values(new);
    if above("min") || below("max") || below("max_len") || values(old).iter().any(|v| !kept.contains(v)) {
        out.push(kb(codes::NARROWED, at, "a constraint narrows, and a value there is may not fit".into()));
    }
    if let (Some(o), Some(n)) = (old.get("elem"), new.get("elem")) {
        types(at, o, n, out);
    }
    if let (Some(o), Some(n)) = (old.get("fields").and_then(Json::as_array), new.get("fields").and_then(Json::as_array)) {
        fields(&format!("{at}."), o, n, false, out);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::kind::{Writer, check_kind};
    use crate::value::Value;
    use ng_model::FieldId;
    use serde_json::json;

    fn def(fields: Json) -> KindDef {
        let j = json!({"class": "declared", "fields": fields});
        check_kind("k", j.as_object().expect("object"), None, Writer::Release).expect("a kind")
    }

    /// One change to a kind of three fields, and the code it is refused with.
    #[test]
    fn what_a_release_may_change() {
        let base = json!([
            {"id": 1, "name": "size", "type": {"base": "int", "min": 1, "max": 9}, "default": 3, "effect": "restart"},
            {"id": 2, "name": "word", "type": {"base": "enum", "values": ["a", "b"]}, "required": true},
            {"id": 3, "name": "rows", "type": {"base": "list", "elem": {"base": "record", "fields": [
                {"id": 4, "name": "n", "type": {"base": "int"}, "required": true}]}}}]);
        let old = def(base.clone());
        let with = |path: &str, v: Json| {
            let mut j = base.clone();
            *j.pointer_mut(path).expect("path") = v;
            carry(&def(j), &old, &old).map(|d| d.is_some()).map_err(|b| b[0].code)
        };
        assert_eq!(carry(&old, &old, &old), Ok(None));
        assert_eq!(with("/0/default", json!(5)), Ok(true));
        assert_eq!(with("/0/type/max", json!(10)), Ok(true));
        assert_eq!(with("/1/type/values", json!(["a", "b", "c"])), Ok(true));
        assert_eq!(with("/1/required", json!(false)), Ok(true));
        assert_eq!(with("/0/type/max", json!(8)), Err(codes::NARROWED));
        assert_eq!(with("/1/type/values", json!(["a"])), Err(codes::NARROWED));
        assert_eq!(with("/0/type", json!({"base": "quantity", "unit": "bytes"})), Err(codes::FIELD_TYPE));
        assert_eq!(with("/0/effect", json!("live")), Err(codes::NOT_COMPATIBLE));
        assert_eq!(with("/2/type/elem/fields/0/type", json!({"base": "string"})), Err(codes::FIELD_TYPE));
        assert_eq!(with("/0/id", json!(9)), Err(codes::FIELD_REMOVED));
    }

    /// The kind `placement` with a copy added, one taken away, and one of a field there was.
    #[test]
    fn copies_grow_by_new_fields_alone() {
        let kind = |fields: &[&str], copies: &[&str]| {
            let fields: Vec<Json> = (1..).zip(fields).map(|(i, name)| json!({"id": i, "name": name, "type": {"base": "int"}})).collect();
            KindDef { copies: copies.iter().map(|c| (*c).to_owned()).collect(), ..def(json!(fields)) }
        };
        let old = kind(&["a", "b"], &["w.a"]);
        let to = |want: KindDef| carry(&want, &old, &old).map(|d| d.is_some()).map_err(|b| b[0].code);
        assert_eq!(to(kind(&["a", "b", "c"], &["w.a", "w.c"])), Ok(true));
        assert_eq!(to(kind(&["a", "b", "c"], &["w.a", "w.b"])), Err(codes::KIND_SHAPE));
        assert_eq!(to(kind(&["a", "b", "c"], &["w.c"])), Err(codes::KIND_SHAPE));
        assert_eq!(to(kind(&["a", "b"], &["w.a", "w.d"])), Err(codes::KIND_SHAPE));
    }

    #[test]
    fn a_diagnosis_gains_facts_that_one_stored_before_may_lack() {
        let kind = |facts: Json| KindDef { diagnoses: vec![json!({"code": "R0001", "facts": facts})], ..def(json!([{"id": 1, "name": "a", "type": {"base": "int"}}])) };
        let fact = |name: &str, base: &str, required: bool| json!({"name": name, "required": required, "type": {"base": base}});
        let old = kind(json!([fact("a", "int", true), fact("b", "string", false)]));
        let to = |facts: Json| carry(&kind(facts), &old, &old).map(|d| d.is_some()).map_err(|b| b[0].code);
        assert_eq!(to(json!([fact("a", "int", false), fact("b", "string", false), fact("c", "int", false)])), Ok(true));
        for bad in [
            json!([fact("a", "int", true)]),
            json!([fact("a", "string", true), fact("b", "string", false)]),
            json!([fact("a", "int", true), fact("b", "string", true)]),
            json!([fact("a", "int", true), fact("b", "string", false), fact("c", "int", true)]),
        ] {
            assert_eq!(to(bad), Err(codes::DIAGNOSIS_GONE));
        }
    }

    #[test]
    fn a_moved_default_leaves_what_older_objects_read() {
        let field = |d: i64| json!([{"id": 1, "name": "size", "type": {"base": "int"}, "default": d}]);
        let (v1, v2) = (def(field(3)), def(field(5)));
        let up = carry(&v2, &v1, &v1).expect("compatible").expect("a change");
        assert_eq!(up.read(&up.fields[0], None), Value::Int(3));
        assert_eq!(up.fields[0].default, Some(Value::Int(5)));
        assert_eq!(KindDef::from_fields(&up.to_fields()), Ok(up.clone()));
        let back = carry(&v1, &up, &up).expect("compatible").expect("a change");
        assert_eq!((back.read(&back.fields[0], None), back.unset.get(&FieldId(1))), (Value::Int(3), None));
    }
}
