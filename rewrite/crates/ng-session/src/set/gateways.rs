//! A gateway of the node, and what it serves: its routes, the certificates of their domains, and
//! who is signed in there (ADR 0025). A gateway is sent the keys of the names it serves and no
//! other. A route that cannot be served as it is declared is left out: it is never served without
//! its certificate, or to more people than it lets in.

use super::calls::instances;
use super::instances::port;
use super::{Area, Made, On};
use ng_control::{LeftOut, Members, Named, SIGN_IN_KEY, Seen, time_ms};
use ng_crypto::from_pem;
use ng_model::Id;
use ng_nodeproto::bounded::{Bytes, Secret};
use ng_nodeproto::v1::{Backend, Certificate, Delivers, Gateway, Item, ItemId, LiveSignIn, Route, SignIn, SignInBy, SignInKey, Who};
use ng_secrets::Secrets;
use serde_json::Value as Json;
use std::collections::{BTreeMap, BTreeSet};

/// The field of a controller's own secret that has its key.
const KEY: &str = "key";
/// A code opens a browser's sign-in for this long after it was admitted.
const CODE_MS: i64 = 5 * 60_000;

pub(super) struct Gateways(pub Secrets);

/// A declared domain, and the certificate that was issued for it.
struct Domain {
    of: Seen,
    certificate: Option<Seen>,
}

impl Area for Gateways {
    fn root(&self) -> &'static str {
        "gateway"
    }

    fn kinds(&self) -> &'static [&'static str] {
        &["tenant", "route", "workload", "instance", "domain", "certificate", "secret", "grant", "actor", "sign_in"]
    }

    fn items(&self, on: &On<'_, '_>, gateway: &Seen) -> Result<Made, String> {
        let (look, mut made) = (on.look, Made::default());
        let left = |object, item, why| LeftOut { object, item, why };
        let Ok(address) = gateway.text("address").parse() else {
            made.left_out.push(left(gateway.id, ItemId::Gateway(gateway.id), format!("the gateway {}: its address is none", gateway.name)));
            return Ok(made);
        };
        // A new object under one of these can be served here, or change who serves what is. A row of
        // a tenant is no reason: everything in it would be one.
        let every = |tenant, kind: &str| Named { tenant, kind: kind.to_owned(), name: String::new() };
        made.waits.extend(["domain", "certificate"].map(|kind| every(look.root, kind)));
        made.waits.extend(look.every("tenant")?.iter().map(|t| every(t.id, "tenant")));
        let mut routes = look.referring(gateway.id, "route", "gateway")?;
        for tenant in look.tenants_of(gateway.id)? {
            made.waits.insert(every(tenant, "route"));
            routes.extend(look.within(tenant, "route")?.into_iter().filter(|r| r.text("gateway").is_empty()));
        }

        let mut domains = Vec::new();
        for of in look.within(look.root, "domain")? {
            let certificate = look.referring(of.id, "certificate", "domain")?.pop();
            domains.push(Domain { of, certificate });
        }
        let own = domains.iter().find(|d| d.of.text("certificates") == "cluster").and_then(|d| d.certificate.as_ref());
        let root = own.and_then(|c| chain(c).pop());
        made.items.push(Item::Gateway(Gateway { id: gateway.id, address, root: root.and_then(Bytes::new) }));

        let (mut used, mut members) = (BTreeSet::new(), None);
        for r in &routes {
            // One that is deleted, or goes to another gateway, refers to this one no more.
            made.from.insert(r.id);
            match route(on, gateway, r, &domains, &mut members, &mut made)? {
                Ok(route) => {
                    used.extend(route.certificate);
                    made.items.push(Item::Route(route));
                }
                Err(why) => made.left_out.push(left(r.id, ItemId::Route(r.id), format!("the route {}: {why}", r.name))),
            }
        }
        if members.is_some() {
            made.waits.insert(every(look.root, "grant"));
        }
        if !gateway.text("sign_in_host").is_empty() {
            match self.sign_in(on, gateway, &domains, &mut made)? {
                Ok(by) => {
                    used.extend(by.certificate);
                    made.items.push(Item::SignIn(by));
                    made.waits.insert(every(look.root, "sign_in"));
                    signed_in(on, &mut made)?;
                }
                Err(why) => made.left_out.push(left(gateway.id, ItemId::SignIn(gateway.id), format!("the sign-in of gateway {}: {why}", gateway.name))),
            }
        }
        for d in &domains {
            let Some(c) = d.certificate.as_ref().filter(|c| used.contains(&c.id)) else { continue };
            let secret = look.named("secret", c.text("key_secret"))?;
            made.from.extend(secret.iter().map(|s| s.id));
            let key = secret.and_then(|s| self.key(s.id, c.value("key_version").as_u64()?)).and_then(Secret::new);
            match (chain(c).into_iter().map(Bytes::new).collect::<Option<Vec<_>>>().filter(|c| !c.is_empty()), key) {
                (Some(chain), Some(key)) => made.items.push(Item::Certificate(Certificate { id: c.id, chain, key })),
                (_, _) => {
                    made.again = true;
                    made.left_out.push(left(d.of.id, ItemId::Certificate(c.id), format!("the certificate of {}: its chain is not read, or the value of its key is not here", d.of.text("domain"))));
                }
            }
        }
        Ok(made)
    }
}

impl Gateways {
    fn key(&self, secret: Id, version: u64) -> Option<Vec<u8>> {
        self.0.delivered(secret, version).ok()?.into_iter().find(|f| f.name == KEY).map(|f| f.value.expose().to_vec())
    }

    /// How the gateway signs people in, or why it cannot.
    fn sign_in(&self, on: &On<'_, '_>, gateway: &Seen, domains: &[Domain], made: &mut Made) -> Result<Result<SignIn, String>, String> {
        let host = gateway.text("sign_in_host");
        if !on.delivers(Delivers::SignIn) {
            return Ok(Err("its node does not sign people in".into()));
        }
        let certificate = match covering(domains, host) {
            Ok(id) => id,
            Err(why) => return Ok(Err(why)),
        };
        made.waits.insert(Named { tenant: on.look.root, kind: "secret".into(), name: SIGN_IN_KEY.into() });
        let secret = on.look.named("secret", SIGN_IN_KEY)?;
        made.from.extend(secret.iter().map(|s| s.id));
        // Whoever knows a key can sign in as anyone, so one that a person wrote is none.
        let own = |v: &&Json| v["by"] == "controller:sign-in" && v["destroyed_at"].as_str().is_none_or(str::is_empty);
        let versions = secret.iter().flat_map(|s| s.value("versions").as_array()).flatten().filter(own).filter_map(|v| v["n"].as_u64());
        let mut keys: Vec<SignInKey> = versions.filter_map(|version| Some(SignInKey { version, key: Secret::new(self.key(secret.as_ref()?.id, version)?)? })).collect();
        keys.sort_by_key(|k| std::cmp::Reverse(k.version));
        if keys.is_empty() {
            made.again = true;
            return Ok(Err("the key it signs with is not here".into()));
        }
        Ok(host.parse().map(|host| SignIn { gateway: gateway.id, host, certificate: Some(certificate), keys, by: SignInBy::Code }).map_err(|e| format!("{host}: {e}")))
    }
}

/// A certificate's chain, each as DER. One that is not read is none, and nothing is served with it.
fn chain(certificate: &Seen) -> Vec<Vec<u8>> {
    from_pem(certificate.text("chain")).unwrap_or_default()
}

/// The certificate that a name is served with: that of the domain which covers it most closely among
/// those that have one for it.
fn covering(domains: &[Domain], host: &str) -> Result<Id, String> {
    let under = |d: &&Domain| host.strip_suffix(d.of.text("domain")).is_some_and(|before| before.is_empty() || before.ends_with('.'));
    let long = |d: &&Domain| d.of.text("domain").len();
    let below = host.split_once('.').map(|(_, rest)| format!("*.{rest}"));
    let named = |c: &&Seen| c.value("names").as_array().into_iter().flatten().filter_map(Json::as_str).any(|n| n == host || Some(n) == below.as_deref());
    let certificate = |d: &&Domain| d.certificate.as_ref().filter(|c| !c.text("chain").is_empty()).filter(named).map(|c| c.id);
    if let Some(id) = domains.iter().filter(under).filter(|d| certificate(d).is_some()).max_by_key(long).and_then(|d| certificate(&d)) {
        return Ok(id);
    }
    let d = domains.iter().filter(under).max_by_key(long).ok_or("no declared domain covers it")?;
    Err(format!("no certificate is issued for {} yet", d.of.text("domain")))
}

/// A route as its gateway serves it, or why it is not served.
fn route(on: &On<'_, '_>, gateway: &Seen, r: &Seen, domains: &[Domain], members: &mut Option<Members>, made: &mut Made) -> Result<Result<Route, String>, String> {
    let host = r.text("host");
    let who = match r.text("who") {
        // What nobody judges would let in more than it says.
        _ if r.value("groups").as_array().is_none_or(|g| !g.is_empty()) => return Ok(Err("it lets in groups, and this release does not judge them".into())),
        "public" => Who::Public,
        _ if gateway.text("sign_in_host").is_empty() => return Ok(Err("it signs people in, and its gateway has no sign-in host".into())),
        _ if !on.delivers(Delivers::SignIn) => return Ok(Err("it signs people in, and its gateway's node does not".into())),
        "signed-in" => Who::SignedIn,
        "members" => {
            if members.is_none() {
                *members = Some(on.look.members()?);
            }
            let above = on.look.above(r.tenant)?;
            Who::Members(members.iter().flat_map(|m| m.of(above.iter().copied())).collect())
        }
        other => return Ok(Err(format!("it lets in {other:?}, which this release does not know"))),
    };
    if !matches!(r.text("certificate"), "shared" | "cluster") {
        return Ok(Err("it has a certificate of its own, which this release does not obtain".into()));
    }
    let certificate = match covering(domains, host) {
        Ok(id) => id,
        Err(why) => return Ok(Err(why)),
    };
    let (Ok(host), Some(port)) = (host.parse(), port(r.value("port"))) else { return Ok(Err("its host or its port cannot be sent".into())) };
    let to = on.look.refs(r, "to")?;
    made.waits.extend(to.waits);
    let mut backends = Vec::new();
    for workload in to.to.into_values() {
        made.from.insert(workload);
        // One whose address is none is told of where the instance itself is sent.
        backends.extend(instances(on, workload, &mut made.from)?.into_iter().filter_map(|i| Some(Backend { instance: i.id, address: i.text("address").parse().ok()? })));
    }
    Ok(Ok(Route { id: r.id, gateway: gateway.id, host, who, certificate: Some(certificate), port, backends }))
}

/// Everyone who is signed in, for a gateway that signs people in. The code and the sign-in go with
/// the times at which they end, so nothing has to come to take them back.
fn signed_in(on: &On<'_, '_>, made: &mut Made) -> Result<(), String> {
    for s in on.look.within(on.look.root, "sign_in")? {
        made.from.insert(s.id);
        let mut persons = BTreeMap::new();
        for id in on.look.refs(&s, "person")?.to.into_values() {
            made.from.insert(id);
            persons.extend(on.object(id)?.filter(|p| p.live()).map(|p| (id, p.name.clone())));
        }
        let times = time_ms(s.text("made")).zip(time_ms(s.text("ends")));
        match (persons.into_iter().next(), times, Secret::new(s.text("code").as_bytes().to_vec())) {
            (Some((person, name)), Some((admitted, ends_ms)), Some(code)) => {
                made.items.push(Item::LiveSignIn(LiveSignIn { id: s.id, person, name, ends_ms, code, code_ends_ms: admitted + CODE_MS }));
            }
            (_, _, _) => made.left_out.push(LeftOut { object: s.id, item: ItemId::LiveSignIn(s.id), why: "the sign-in has no person, no time or no code that can be sent".into() }),
        }
    }
    Ok(())
}
