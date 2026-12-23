//! What a file declared, as the control plane takes it: a reference becomes its target's name,
//! once it is seen to be a handle of the kind the field refers to.

use crate::child::Object;
use crate::refusal::{Code, Position, Refusal};
use ng_apitypes::Kind;
use serde_json::{Map, Value as Json};
use std::collections::BTreeMap;

/// Names a kind's function may not take: words of the language, and the other calls.
const RESERVED: &str = " break case catch class const continue debugger default delete do else enum export extends false \
finally for function if import in instanceof new null return super switch this throw true try typeof var void while with \
implements interface let package private protected public static yield await async of get set type namespace module abstract \
any boolean number string symbol object never unknown undefined bigint keyof readonly infer is asserts unique satisfies \
accessor declare ref override objects eval escape unescape arguments constructor prototype require ";

/// The function that declares an object of a kind: `identityProvider` for `identity_provider`.
/// A kind with none is declared with `declare(KIND, NAME, FIELDS)`.
pub fn function(kind: &Kind) -> Option<String> {
    let mut name = String::new();
    for (i, part) in kind.name.split('_').enumerate() {
        let (first, rest) = part.split_at_checked(1)?;
        name.push_str(&if i == 0 {
            first.to_owned()
        } else {
            first.to_uppercase()
        });
        name.push_str(rest);
    }
    let plain = name.starts_with(|c: char| c.is_ascii_lowercase())
        && name.chars().all(|c| c.is_ascii_alphanumeric());
    (kind.class == "declared" && plain && !RESERVED.contains(&format!(" {name} "))).then_some(name)
}

/// Where the value of `field` was written: the override that wrote it, or the declaring call.
/// `field` is a path as a rejection names it, such as `ports[0].port`.
pub fn written(over: &BTreeMap<String, Position>, field: &str) -> Option<Position> {
    let within = |name: &str| {
        field
            .strip_prefix(name)
            .is_some_and(|rest| rest.is_empty() || rest.starts_with(['.', '[', ' ']))
    };
    over.iter()
        .filter(|(name, _)| within(name))
        .max_by_key(|(name, _)| name.len())
        .map(|(_, at)| at.clone())
}

/// The fields of `object` with names in place of references.
pub fn fields(object: &Object, kind: Option<&Kind>) -> Result<Map<String, Json>, Vec<Refusal>> {
    let mut refusals = Vec::new();
    let declared = kind.map(|k| k.fields.as_slice()).unwrap_or_default();
    let lowered = object.fields.iter().map(|(name, value)| {
        let mut bad = |path: &str, problem: String| {
            let over = written(&object.over, path);
            let mut refusal = Refusal::new(
                Code::T0105,
                format!("{} {}, {path}: {problem}", object.kind, object.name),
                over.clone().or_else(|| object.at.clone()),
            );
            refusal.also = over
                .and(object.at.clone())
                .map(|at| ("declared".to_owned(), at));
            refusals.push(refusal);
        };
        (
            name.clone(),
            lower(field(declared, name), value, name, &mut bad),
        )
    });
    let lowered = lowered.collect();
    if refusals.is_empty() {
        Ok(lowered)
    } else {
        Err(refusals)
    }
}

/// The type of the field `name` among `fields`, as a kind's object holds them.
fn field<'a>(fields: &'a [Json], name: &str) -> Option<&'a Json> {
    fields
        .iter()
        .find(|f| f["name"] == name)
        .map(|f| &f["type"])
}

fn lower(kind: Option<&Json>, value: &Json, path: &str, bad: &mut dyn FnMut(&str, String)) -> Json {
    let base = kind.and_then(|t| t["base"].as_str()).unwrap_or_default();
    let refers = kind.and_then(|t| t["ref"].as_str()).unwrap_or_default();
    match value {
        Json::Object(marked) => {
            if let Some(r) = marked.get("r") {
                let (of, name) = (
                    r[0].as_str().unwrap_or_default(),
                    r[1].as_str().unwrap_or_default(),
                );
                let given = if r[2] == true {
                    format!("the handle of {of} {name}")
                } else {
                    format!("ref({of:?}, {name:?})")
                };
                // A field the kind does not have is the control plane's to refuse.
                if base == "ref" && of != refers {
                    bad(
                        path,
                        format!("it holds a reference to a {refers}, and was given {given}"),
                    );
                } else if kind.is_some() && base != "ref" {
                    bad(
                        path,
                        format!("it holds no reference, and was given {given}"),
                    );
                }
                return Json::String(name.to_owned());
            }
            let inner = |k: &str| {
                let kind = kind?;
                match base {
                    "map" => kind.get("elem"),
                    "record" => field(kind["fields"].as_array()?, k),
                    _ => None,
                }
            };
            let Some(Json::Object(fields)) = marked.get("o") else {
                return Json::Null;
            };
            Json::Object(
                fields
                    .iter()
                    .map(|(k, v)| (k.clone(), lower(inner(k), v, &format!("{path}.{k}"), bad)))
                    .collect(),
            )
        }
        Json::Array(items) => {
            let elem = kind.filter(|_| base == "list").and_then(|t| t.get("elem"));
            Json::Array(
                items
                    .iter()
                    .enumerate()
                    .map(|(i, v)| lower(elem, v, &format!("{path}[{i}]"), bad))
                    .collect(),
            )
        }
        Json::String(name) if base == "ref" => {
            bad(
                path,
                format!(
                    "a reference to a {refers} is a handle or ref({refers:?}, {name:?}), and it was given the bare name {name:?}"
                ),
            );
            value.clone()
        }
        Json::String(_) | Json::Number(_) | Json::Bool(_) | Json::Null => value.clone(),
    }
}
