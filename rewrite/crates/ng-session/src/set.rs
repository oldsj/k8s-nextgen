//! What a node should run: every placement on it, as the items of its set.

use ng_control::{Look, Seen, parse_id, user};
use ng_crypto::sha256;
use ng_model::{Hash, Id, Index};
use ng_nodeproto::v1::{At, Image, Instance, Isolation, Item, ItemId, Lifecycle, Port, Variable};
use serde_json::Value as Json;
use std::collections::{BTreeMap, BTreeSet};
use std::num::NonZeroU16;

/// The root's size of an instance placed before a placement held one.
const ROOT: u64 = 256 << 20;

/// A node's whole set at one index.
pub(crate) struct Set {
    pub at: Index,
    pub items: BTreeMap<ItemId, Item>,
    pub hashes: BTreeMap<ItemId, Hash>,
    /// Why each placement that cannot be sent cannot be: the node has all the others.
    pub left_out: BTreeSet<String>,
}

/// Whether anything a set is made of may have changed after an index.
pub(crate) fn changed(look: &Look<'_>, after: Index) -> Result<bool, String> {
    let of_a_set = |(_, kind): &(Id, String)| matches!(kind.as_str(), "placement" | "instance" | "workload");
    Ok(look.changed(after)?.is_none_or(|changes| changes.iter().any(of_a_set)))
}

pub(crate) fn read(look: &Look<'_>, node: Id) -> Result<Set, String> {
    let mut set = Set { at: look.point, items: BTreeMap::new(), hashes: BTreeMap::new(), left_out: BTreeSet::new() };
    for p in look.placed_on(node)? {
        let of = |id: Option<Id>| id.map(|id| look.object(id)).transpose().map(Option::flatten);
        let (Some(instance), Some(workload)) = (of(parse_id(p.text("instance")))?, of(p.target)?) else { continue };
        let item = match item(&p, &instance, &workload) {
            Ok(i) => Item::Instance(i),
            Err(why) => {
                set.left_out.insert(why);
                continue;
            }
        };
        set.hashes.insert(item.id(), Hash(sha256(&item.json().map_err(|e| e.to_string())?)));
        set.items.insert(item.id(), item);
    }
    Ok(set)
}

/// One instance at the generation its placement is. All of it is the placement's, copied from the
/// workload when it was made, but for the time it has to stop.
fn item(p: &Seen, instance: &Seen, workload: &Seen) -> Result<Instance, String> {
    let bad = |what: &str| format!("the placement {} has no {what} that can be sent", p.name);
    let texts = |field: &str| p.value(field).as_array().into_iter().flatten().filter_map(Json::as_str).map(str::to_owned).collect();
    let port = |x: &Json| {
        let port = x["port"].as_u64().and_then(|n| u16::try_from(n).ok()).and_then(NonZeroU16::new)?;
        Some(Port { port, ipv4: x["ipv4"] == Json::Bool(true) })
    };
    let variable = |(name, v): (&String, &Json)| Variable { name: name.clone(), value: v.as_str().unwrap_or_default().to_owned() };
    Ok(Instance {
        id: instance.id,
        workload: workload.id,
        generation: u64::try_from(p.int("generation")).map_err(|_| bad("generation"))?,
        image: image(p.text("image")),
        command: texts("command"),
        env: p.value("env").as_object().into_iter().flatten().map(variable).collect(),
        user: match p.text("user") {
            "" => None,
            text => Some(user(text).ok_or_else(|| bad("user"))?),
        },
        ports: p.value("ports").as_array().into_iter().flatten().filter_map(port).collect(),
        memory: u64::try_from(p.int("memory")).map_err(|_| bad("memory"))?,
        root_bytes: p.value("root_size").as_u64().unwrap_or(ROOT),
        // What asks for any of these is placed on no node yet.
        scratch: Vec::new(),
        mounts: Vec::new(),
        files: Vec::new(),
        secrets: Vec::new(),
        outside: Vec::new(),
        address: instance.text("address").parse().map_err(|_| bad("address"))?,
        isolation: Isolation::Sandbox,
        lifecycle: if p.text("lifecycle") == "job" { Lifecycle::Job } else { Lifecycle::Service },
        stop_grace_ms: u32::try_from(workload.int("stop_grace")).map_err(|_| bad("stop_grace"))?,
    })
}

/// `REPOSITORY@sha256:DIGEST`, `REPOSITORY:TAG`, or a repository, whose tag is then `latest`.
fn image(text: &str) -> Image {
    if let Some((repository, digest)) = text.split_once("@sha256:")
        && let Ok(digest) = serde_json::from_value(digest.into())
    {
        return Image::Oci { repository: repository.to_owned(), at: At::Digest(digest) };
    }
    match text.rsplit_once(':') {
        // A colon before a slash is a registry's port.
        Some((repository, tag)) if !tag.contains('/') => Image::Oci { repository: repository.to_owned(), at: At::Tag(tag.to_owned()) },
        Some(_) | None => Image::Oci { repository: text.to_owned(), at: At::Tag("latest".to_owned()) },
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn an_image_is_a_digest_or_a_tag() {
        let of = |text: &str| match image(text) {
            Image::Oci { repository, at: At::Tag(t) } => (repository, t),
            Image::Oci { repository, at: At::Digest(_) } => (repository, "digest".to_owned()),
        };
        let own = |a: &str, b: &str| (a.to_owned(), b.to_owned());
        assert_eq!(of(&format!("a.example:5000/x/page@sha256:{}", "ab".repeat(32))), own("a.example:5000/x/page", "digest"));
        assert_eq!(of("a.example:5000/x/page"), own("a.example:5000/x/page", "latest"));
        assert_eq!(of("a.example:5000/x/page:2"), own("a.example:5000/x/page", "2"));
        assert_eq!(of("page"), own("page", "latest"));
    }
}
