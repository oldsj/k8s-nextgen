//! A tenant's right to a private registry (ADR 0029): what a `registry` may say, and which images
//! a workload that names one may run. One with no login only lists its address. A node is given the
//! login with such a workload, so what is accepted here decides which host it can be sent to.

use crate::eval::Values;
use crate::files::{Refusal, value};
use ng_authz::Catalog;
use ng_kinds::{KindDef, Value, codes, image};
use ng_model::{Id, Row};

pub(crate) const KIND: &str = "registry";
/// The field a workload names one in.
pub(crate) const NAMED: &str = "registry";
/// Two fields that do not go together, or one that is there without the other.
const TOGETHER: &str = "P0108";

fn text<'v>(def: &KindDef, values: &'v Values, name: &str) -> &'v str {
    if let Some(Value::Str(s)) = value(def, values, name) { s } else { "" }
}

/// The registry that a workload names. None: it names none.
pub(crate) fn named<'v>(def: &KindDef, values: &'v Values) -> Option<&'v str> {
    Some(text(def, values, NAMED)).filter(|name| !name.is_empty())
}

/// Checks a registry's address and user. `cur` is the object as it is.
pub(crate) fn check(def: &KindDef, values: &Values, cur: Option<&Row>) -> Vec<Refusal> {
    let mut out: Vec<Refusal> = Vec::new();
    let address = text(def, values, "address");
    let before = cur.and_then(|row| def.field("address").map(|f| def.read(f, row.fields.get(&f.id))));
    match before {
        // What names it was judged by the address it had.
        Some(Value::Str(was)) if was != address => {
            out.push((codes::RANGE, "address".into(), format!("a registry's address never changes, and this one's is {was}: declare another registry, and name it in the workloads that it is for")));
        }
        Some(_) | None => out.extend(image::address_fault(address).map(|why| (codes::RANGE, "address".into(), why))),
    }
    let user = text(def, values, "user");
    if user.is_empty() != text(def, values, "password").is_empty() {
        out.push((TOGETHER, "user".into(), "a login is a user and a password: give both, or neither".into()));
    }
    // The two are sent as one text, parted by the first colon.
    if user.contains(':') || user.chars().any(char::is_control) {
        out.push((codes::RANGE, "user".into(), "a user has no colon and no control character".into()));
    }
    out
}

/// Refuses a workload whose image is not at or below the address of the registry it names, or the
/// registry's login could be led to another host. `address` is that of a registry this changeset
/// makes.
pub(crate) fn covered(c: &Catalog<'_>, tenant: Id, def: &KindDef, values: &Values, address: impl Fn(&str) -> Option<String>) -> Result<Option<Refusal>, String> {
    let Some(name) = named(def, values) else { return Ok(None) };
    let address = match address(name) {
        Some(made) => Some(made),
        None => {
            let kind = c.kind_row(c.root, KIND)?.ok_or("there is no registry kind")?;
            match c.find(tenant, kind.id, name)? {
                Some(row) => {
                    let def = c.kind_of(&row)?.1;
                    def.field("address").and_then(|f| if let Value::Str(s) = def.read(f, row.fields.get(&f.id)) { Some(s) } else { None })
                }
                None => None,
            }
        }
    };
    // One that is not there is refused with the reference.
    let Some(address) = address else { return Ok(None) };
    let (repository, _) = image::image(text(def, values, "image"));
    Ok((!image::covers(&address, repository)).then(|| {
        (TOGETHER, NAMED.into(), format!("image {repository} is not at or below {address}, the address of registry {name}, and its login is given for no other image"))
    }))
}
