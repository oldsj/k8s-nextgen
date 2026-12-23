//! A placement on the node, as an instance to run. What needs an item of its own beside it, a
//! volume or a secret's value, is another area's.

use super::{Area, Made, On};
use ng_control::{LeftOut, Named, Seen, parse_id, user};
use ng_model::{Hash, Id};
use ng_nodeproto::bounded::UpTo;
use ng_nodeproto::v1::{At, FileAt, Image, Instance, Isolation, Item, ItemId, Lifecycle, MountAt, Outside, Port, Reach, Variable};
use serde_json::Value as Json;
use std::collections::BTreeMap;
use std::net::Ipv4Addr;
use std::num::NonZeroU16;

/// The root's size of an instance placed before a placement held one.
const ROOT: u64 = 256 << 20;

pub(super) struct Instances;

impl Area for Instances {
    fn root(&self) -> &'static str {
        "placement"
    }

    fn kinds(&self) -> &'static [&'static str] {
        &["instance", "workload", "volume"]
    }

    fn items(&self, on: &On<'_, '_>, p: &Seen) -> Result<Made, String> {
        let mut made = Made::default();
        let (workload, instance) = (p.target, parse_id(p.text("instance")));
        made.from.extend(workload.into_iter().chain(instance));
        let object = |id: Option<Id>| Ok::<_, String>(id.map(|id| on.object(id)).transpose()?.flatten());
        let (Some(workload), Some(instance)) = (object(workload)?, object(instance)?) else { return Ok(made) };
        // What a placement copied refers to nothing in the store, so its volumes are found by name.
        let mut volumes = BTreeMap::new();
        for name in p.value("mounts").as_array().into_iter().flatten().filter_map(|m| m["volume"].as_str()) {
            let named = Named { tenant: p.tenant, kind: "volume".to_owned(), name: name.to_owned() };
            match on.look.called(&named)? {
                Some(id) => {
                    made.from.insert(id);
                    volumes.insert(named.name, id);
                }
                None => {
                    made.waits.insert(named);
                }
            }
        }
        let id = ItemId::Instance(instance.id);
        let mut leave = |why| made.left_out.push(LeftOut { object: workload.id, item: id, why });
        let mut may = Vec::new();
        for o in workload.value("outside").as_array().into_iter().flatten() {
            match reach(o) {
                _ if !on.delivers("outside") => leave(format!("what it may reach outside the cluster: its node does not deliver that, for {}", o["destination"])),
                None => leave(format!("one destination outside the cluster: {o}")),
                Some(o) => may.push(o),
            }
        }
        match item(p, &instance, &workload, &volumes, may) {
            Ok(i) => made.items.push(Item::Instance(i)),
            Err(what) => leave(format!("the placement {} has no {what} that can be sent", p.name)),
        }
        Ok(made)
    }
}

/// One instance at the generation its placement is. All of it is the placement's, copied from the
/// workload when it was made, but for the time it has to stop and what it may reach outside. Err:
/// what of the placement cannot be sent.
fn item(p: &Seen, instance: &Seen, workload: &Seen, volumes: &BTreeMap<String, Id>, outside: Vec<Outside>) -> Result<Instance, &'static str> {
    let list = |field: &str| p.value(field).as_array().into_iter().flatten();
    let texts = |field: &str| list(field).filter_map(Json::as_str).map(str::to_owned).collect();
    let port = |x: &Json| Some(Port { port: port(&x["port"])?, ipv4: x["ipv4"] == Json::Bool(true) });
    let variable = |(name, v): (&String, &Json)| Variable { name: name.clone(), value: v.as_str().unwrap_or_default().to_owned() };
    let mount = |m: &Json| Some(MountAt { volume: *volumes.get(m["volume"].as_str()?)?, path: m["path"].as_str()?.to_owned() });
    if list("secrets").next().is_some() {
        return Err("secrets");
    }
    Ok(Instance {
        id: instance.id,
        workload: workload.id,
        generation: u64::try_from(p.int("generation")).map_err(|_| "generation")?,
        image: image(p.text("image")),
        login: None,
        command: texts("command"),
        env: p.value("env").as_object().into_iter().flatten().map(variable).collect(),
        user: match p.text("user") {
            "" => None,
            text => Some(user(text).ok_or("user")?),
        },
        ports: list("ports").map(port).collect::<Option<_>>().ok_or("ports")?,
        memory: u64::try_from(p.int("memory")).map_err(|_| "memory")?,
        root_bytes: p.value("root_size").as_u64().unwrap_or(ROOT),
        scratch: texts("scratch"),
        mounts: list("mounts").map(mount).collect::<Option<_>>().ok_or("mounts")?,
        files: list("files").map(file).collect::<Option<_>>().ok_or("files")?,
        secrets: Vec::new(),
        outside,
        address: instance.text("address").parse().map_err(|_| "address")?,
        isolation: Isolation::Sandbox,
        lifecycle: if p.text("lifecycle") == "job" { Lifecycle::Job } else { Lifecycle::Service },
        stop_grace_ms: u32::try_from(workload.int("stop_grace")).map_err(|_| "stop_grace")?,
    })
}

pub(super) fn port(x: &Json) -> Option<NonZeroU16> {
    x.as_u64().and_then(|n| u16::try_from(n).ok()).and_then(NonZeroU16::new)
}

/// A declared file, whose content is an object with its SHA-256 for a name.
fn file(f: &Json) -> Option<FileAt> {
    // A user past the highest a node takes is refused here, and none at all is the instance's own.
    let owner = match f.get("user") {
        Some(n) => Some(UpTo::new(u32::try_from(n.as_u64()?).ok()?)?),
        None => None,
    };
    Some(FileAt {
        path: f["path"].as_str()?.to_owned(),
        mode: UpTo::new(u32::from_str_radix(f["mode"].as_str()?, 8).ok()?)?,
        owner,
        sha256: Hash(unbase32(f["content"].as_str()?)?),
        bytes: u32::try_from(f["size"].as_u64()?).ok()?,
    })
}

/// The 32 bytes of 52 characters of base32 (RFC 4648, in lowercase, with no padding), the name
/// admission gives a content.
fn unbase32(s: &str) -> Option<[u8; 32]> {
    let (mut out, mut acc, mut bits) = (Vec::with_capacity(32), 0u32, 0);
    for c in s.bytes() {
        let digit = b"abcdefghijklmnopqrstuvwxyz234567".iter().position(|d| *d == c)?;
        acc = (acc << 5 | u32::try_from(digit).ok()?) & 0xfff;
        bits += 5;
        if bits >= 8 {
            bits -= 8;
            out.push(u8::try_from(acc >> bits & 0xff).ok()?);
        }
    }
    out.try_into().ok()
}

/// A destination as admission lets it be declared: `internet`, an IPv4 address or prefix, or a
/// name.
fn reach(o: &Json) -> Option<Outside> {
    let d = o["destination"].as_str()?;
    let (address, length) = d.split_once('/').unwrap_or((d, "32"));
    let to = match address.parse::<Ipv4Addr>() {
        Ok(address) => Reach::Ipv4 { address, length: UpTo::new(length.parse().ok()?)? },
        Err(_) if d == "internet" => Reach::Internet,
        Err(_) => Reach::Name(d.parse().ok()?),
    };
    Some(Outside { to, port: port(&o["port"])? })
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
    use serde_json::json;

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
    /// A wrong one would let an instance reach more than was declared.
    #[test]
    fn a_destination_is_sent_as_it_was_declared() {
        let of = |d: &str| reach(&json!({"destination": d, "port": 443})).map(|o| o.to);
        let net = |a: [u8; 4], length| Reach::Ipv4 { address: a.into(), length: UpTo::new(length).expect("32 at most") };
        assert_eq!(of("203.0.113.0/24"), Some(net([203, 0, 113, 0], 24)));
        assert_eq!(of("203.0.113.7"), Some(net([203, 0, 113, 7], 32)));
        assert_eq!(of("internet"), Some(Reach::Internet));
        assert_eq!(of("a.example"), Some(Reach::Name("a.example".parse().expect("a name"))));
        for none in ["203.0.113.0/33", "203.0.113.0/", "internet/8", "A.example", ""] {
            assert_eq!(of(none), None, "{none}");
        }
        assert_eq!(reach(&json!({"destination": "internet", "port": 0})), None);
    }

    #[test]
    fn a_content_is_known_by_its_name() {
        // SHA-256 of nothing, as admission names it.
        let name = "4oymiquy7qobjgx36tejs35zeqt24qpemsnzgtfeswmrw6csxbkq";
        let hex: String = unbase32(name).expect("32 bytes").iter().map(|b| format!("{b:02x}")).collect();
        assert_eq!(hex, "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855");
        assert_eq!(unbase32("4oymiquy"), None);
    }
}
