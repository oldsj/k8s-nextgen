//! A placement on the node, as an instance to run. What needs an item of its own beside it, a
//! volume or a secret's value, is another area's.

use super::{Area, Made, On, secrets};
use ng_control::{LeftOut, Named, Seen, meant, parse_id, user};
use ng_kinds::image::{self, By};
use ng_model::{Hash, Id};
use ng_nodeproto::bounded::UpTo;
use ng_nodeproto::v1::{At, Delivers, FileAt, Image, Instance, Isolation, Item, ItemId, Lifecycle, MountAt, Outside, Port, Reach, RegistryLogin, SecretAt, Variable};
use serde_json::Value as Json;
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
        &["instance", "workload", "registry"]
    }

    fn items(&self, on: &On<'_, '_>, p: &Seen) -> Result<Made, String> {
        let mut made = Made::default();
        let (workload, instance) = (p.target, parse_id(p.text("instance")));
        made.from.extend(workload.into_iter().chain(instance));
        let object = |id: Option<Id>| Ok::<_, String>(id.map(|id| on.object(id)).transpose()?.flatten());
        let (Some(workload), Some(instance)) = (object(workload)?, object(instance)?) else { return Ok(made) };
        let id = ItemId::Instance(instance.id);
        let login = secrets::login(on, p, &workload, &mut made)?;
        let private = listed(on, p, &mut made)?;
        let secrets = secrets::of(on, p, &mut made)?;
        let mut leave = |why| made.left_out.push(LeftOut { object: workload.id, item: id, why });
        let mut may = Vec::new();
        for o in workload.value("outside").as_array().into_iter().flatten() {
            match reach(o) {
                _ if !on.delivers(Delivers::Outside) => leave(format!("what it may reach outside the cluster: its node does not deliver that, for {}", o["destination"])),
                None => leave(format!("one destination outside the cluster: {o}")),
                Some(o) => may.push(o),
            }
        }
        if login.is_some() && !on.delivers(Delivers::Secrets) {
            leave("the login of its registry: its node does not deliver secrets".to_owned());
        }
        match item(p, &instance, &workload, may, private, login.filter(|_| on.delivers(Delivers::Secrets)), secrets) {
            Ok(i) => made.items.push(Item::Instance(i)),
            Err(what) => leave(format!("the placement {} has no {what} that can be sent", p.name)),
        }
        Ok(made)
    }
}

/// Whether the root lists a registry at or above the placement's image, with a login or without. Any
/// tenant may then name one at a private address. A tenant's own `registry` lists nothing: it would
/// have the node ask whatever is in the home's network, and tell the tenant what answers.
fn listed(on: &On<'_, '_>, p: &Seen, made: &mut Made) -> Result<bool, String> {
    let root = on.look.root;
    made.waits.insert(Named { tenant: root, kind: "registry".to_owned(), name: String::new() });
    let repository = image::image(p.text("image")).0;
    Ok(on.look.within(root, "registry")?.iter().any(|r| image::covers(r.text("address"), repository)))
}

/// One instance at the generation its placement is. All of it is the placement's, copied from the
/// workload when it was made, but for the time it has to stop, what it may reach outside and the
/// login its image is asked for with. `private` is the root's to say. What it names is sent as the object that the name meant then.
/// Err: what of the placement cannot be sent.
fn item(p: &Seen, instance: &Seen, workload: &Seen, outside: Vec<Outside>, private: bool, login: Option<RegistryLogin>, secrets: Option<Vec<SecretAt>>) -> Result<Instance, &'static str> {
    let list = |field: &str| p.value(field).as_array().into_iter().flatten();
    let texts = |field: &str| list(field).filter_map(Json::as_str).map(str::to_owned).collect();
    let port = |x: &Json| Some(Port { port: port(&x["port"])?, ipv4: x["ipv4"] == Json::Bool(true) });
    let variable = |(name, v): (&String, &Json)| Variable { name: name.clone(), value: v.as_str().unwrap_or_default().to_owned() };
    let mount = |m: &Json| Some(MountAt { volume: meant(p, "volume", m["volume"].as_str()?)?, path: m["path"].as_str()?.to_owned() });
    Ok(Instance {
        id: instance.id,
        tenant: workload.tenant,
        workload: workload.id,
        generation: u64::try_from(p.int("generation")).map_err(|_| "generation")?,
        image: named(p.text("image")),
        private,
        login,
        command: texts("command"),
        env: p.value("env").as_object().into_iter().flatten().map(variable).collect(),
        user: match p.text("user") {
            "" => None,
            text => Some(user(text).ok_or("user")?),
        },
        ports: list("ports").map(port).collect::<Option<_>>().ok_or("ports")?,
        memory: u64::try_from(p.int("memory")).map_err(|_| "memory")?,
        limit: p.value("limit").as_u64().ok_or("limit")?,
        root_bytes: p.value("root_size").as_u64().unwrap_or(ROOT),
        scratch: texts("scratch"),
        mounts: list("mounts").map(mount).collect::<Option<_>>().ok_or("mounts")?,
        files: list("files").map(file).collect::<Option<_>>().ok_or("files")?,
        secrets: secrets.ok_or("secrets")?,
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
        sha256: hash_of(f["content"].as_str()?)?,
        bytes: u32::try_from(f["size"].as_u64()?).ok()?,
    })
}

/// The SHA-256 in the name that admission gives a content: 32 bytes in 52 characters of base32
/// (RFC 4648, in lowercase, with no padding).
pub(crate) fn hash_of(s: &str) -> Option<Hash> {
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
    out.try_into().ok().map(Hash)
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

fn named(text: &str) -> Image {
    let (repository, by) = image::image(text);
    let at = match by {
        // One that is no digest is no tag either, and the node says so.
        By::Digest(d) => serde_json::from_value(d.into()).map_or_else(|_| At::Tag(format!("sha256:{d}")), At::Digest),
        By::Tag(tag) => At::Tag(tag.to_owned()),
    };
    Image::Oci { repository: repository.to_owned(), at }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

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
        let hex: String = hash_of(name).expect("32 bytes").0.iter().map(|b| format!("{b:02x}")).collect();
        assert_eq!(hex, "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855");
        assert_eq!(hash_of("4oymiquy"), None);
    }
}
