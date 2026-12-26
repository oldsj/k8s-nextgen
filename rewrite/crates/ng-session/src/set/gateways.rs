//! A gateway of the node, and what it serves: its routes, the certificates of their domains, and
//! who is signed in there (ADR 0025). A gateway is sent the keys of the names it serves and no
//! other. A route that cannot be served as it is declared is left out: it is never served without
//! its certificate, or to more people than it lets in.

use super::calls::instances;
use super::domains::{Domains, chain};
use super::instances::port;
use super::{Area, Made, On};
use ng_control::{LeftOut, Members, Named, SIGN_IN_KEY, Seen, time_ms, vouches};
use ng_crypto::hmac_sha384;
use ng_model::Id;
use ng_nodeproto::bounded::{Bytes, Secret};
use ng_nodeproto::v1::{Admitted, Backend, Certificate, Delivers, Gateway, Item, ItemId, LiveSignIn, Provider, Route, SignIn, SignInKey, Vouched, Who};
use ng_secrets::Secrets;
use serde_json::Value as Json;
use std::collections::{BTreeMap, BTreeSet};

/// The field of a controller's own secret that has its key.
const KEY: &str = "key";
/// A code opens a browser's sign-in for this long after it was admitted.
const CODE_MS: i64 = 5 * 60_000;

/// The key that one gateway signs with, made of the one that is kept, which stays here. Whoever takes
/// a gateway's process can sign for that gateway and for no other.
pub(super) fn key_of(gateway: Id, kept: &[u8]) -> Option<Secret<32, 32>> {
    let message = [b"nextgen sign-in v1 gateway\n", &gateway.0[..]].concat();
    Secret::new(hmac_sha384(kept, &message)[..32].to_vec())
}

pub(super) struct Gateways(pub Secrets);

impl Area for Gateways {
    fn root(&self) -> &'static str {
        "gateway"
    }

    fn kinds(&self) -> &'static [&'static str] {
        &["tenant", "route", "workload", "instance", "domain", "certificate", "secret", "grant", "actor", "sign_in", "identity_provider", "provider_metadata"]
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
        made.waits.extend(look.every("tenant")?.iter().map(|t| every(t.id, "tenant")));
        let mut routes = look.referring(gateway.id, "route", "gateway")?;
        for tenant in look.tenants_of(gateway.id)? {
            made.waits.insert(every(tenant, "route"));
            routes.extend(look.within(tenant, "route")?.into_iter().filter(|r| r.text("gateway").is_empty()));
        }

        let domains = Domains::read(look, &mut made)?;
        made.items.push(Item::Gateway(Gateway { id: gateway.id, address, root: domains.root().and_then(Bytes::new) }));

        // One at most is declared (R0605).
        let provider = look.within(look.root, "identity_provider")?.into_iter().find(Seen::live);
        let signs_in = routes.iter().any(|r| r.text("who") != "public") || !gateway.text("sign_in_host").is_empty();
        if signs_in {
            made.waits.insert(every(look.root, "identity_provider"));
            made.from.extend(provider.iter().map(|p| p.id));
        }

        let (mut used, mut members) = (BTreeSet::new(), None);
        for r in &routes {
            // One that is deleted, or goes to another gateway, refers to this one no more.
            made.from.insert(r.id);
            match route(on, gateway, r, &domains, &mut members, provider.is_some(), &mut made)? {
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
            match self.sign_in(on, gateway, &domains, provider.as_ref(), &mut made)? {
                Ok(by) => {
                    used.extend(by.certificate);
                    made.items.push(Item::SignIn(by));
                    made.waits.insert(every(look.root, "sign_in"));
                    signed_in(on, provider.as_ref(), &mut made)?;
                }
                Err(why) => made.left_out.push(left(gateway.id, ItemId::SignIn(gateway.id), format!("the sign-in of gateway {}: {why}", gateway.name))),
            }
        }
        for d in domains.all() {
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
    fn sign_in(&self, on: &On<'_, '_>, gateway: &Seen, domains: &Domains, by: Option<&Seen>, made: &mut Made) -> Result<Result<SignIn, String>, String> {
        let host = gateway.text("sign_in_host");
        if !on.delivers(Delivers::SignIn) {
            return Ok(Err("its node does not sign people in".into()));
        }
        let certificate = match domains.covering(host) {
            Ok(id) => id,
            Err(why) => return Ok(Err(why)),
        };
        made.waits.insert(Named { tenant: on.look.root, kind: "secret".into(), name: SIGN_IN_KEY.into() });
        let secret = on.look.named("secret", SIGN_IN_KEY)?;
        made.from.extend(secret.iter().map(|s| s.id));
        // Whoever knows a key can sign in as anyone, so one that a person wrote is none.
        let own = |v: &&Json| v["by"] == "controller:sign-in" && v["destroyed_at"].as_str().is_none_or(str::is_empty);
        let versions = secret.iter().flat_map(|s| s.value("versions").as_array()).flatten().filter(own).filter_map(|v| v["n"].as_u64());
        let mut keys: Vec<SignInKey> = versions.filter_map(|version| Some(SignInKey { version, key: key_of(gateway.id, &self.key(secret.as_ref()?.id, version)?)? })).collect();
        keys.sort_by_key(|k| std::cmp::Reverse(k.version));
        if keys.is_empty() {
            made.again = true;
            return Ok(Err("the key it signs with is not here".into()));
        }
        let provider = by.map(|p| provider(on, p, made)).transpose()?.flatten();
        Ok(host.parse().map(|host| SignIn { gateway: gateway.id, host, certificate: Some(certificate), keys, provider }).map_err(|e| format!("{host}: {e}")))
    }
}

/// Where a gateway sends a browser to sign in by the provider, as the provider said it last. None:
/// its description was never read, or is that of another issuer than is declared now.
fn provider(on: &On<'_, '_>, p: &Seen, made: &mut Made) -> Result<Option<Provider>, String> {
    let root = on.look.root;
    made.waits.insert(Named { tenant: root, kind: "provider_metadata".into(), name: String::new() });
    let Some(says) = on.look.referring(p.id, "provider_metadata", "provider")?.into_iter().next() else { return Ok(None) };
    made.from.insert(says.id);
    let Some(authorize) = says.text("authorization_endpoint").parse().ok().filter(|_| says.text("issuer") == p.text("issuer")) else { return Ok(None) };
    Ok(Some(Provider {
        id: p.id,
        authorize,
        client: p.text("client_id").to_owned(),
        scopes: texts(says.value("scopes")),
        pkce: says.text("pkce") == "s256",
        end_session: says.text("end_session_endpoint").parse().ok(),
    }))
}

fn texts(list: &Json) -> Vec<String> {
    list.as_array().into_iter().flatten().filter_map(Json::as_str).map(str::to_owned).collect()
}

/// The groups that a route lets in alone, if it names any, or why it cannot be served by them: without
/// them it would let in more than it says.
fn grouped(who: &str, groups: &Json, judged: bool) -> Result<Option<Vec<String>>, String> {
    let names = texts(groups);
    if groups.as_array().is_some_and(Vec::is_empty) {
        return Ok(None);
    }
    if names.is_empty() || Some(names.len()) != groups.as_array().map(Vec::len) {
        return Err("it lets in groups whose names cannot be read".into());
    }
    if who != "signed-in" {
        return Err(format!("it lets in groups, and those of {who:?} have none"));
    }
    if !judged {
        return Err("it lets in groups, and no identity provider is declared that names them".into());
    }
    Ok(Some(names))
}

/// A route as its gateway serves it, or why it is not served. `judged`: a provider is declared, whose
/// groups there are.
fn route(on: &On<'_, '_>, gateway: &Seen, r: &Seen, domains: &Domains, members: &mut Option<Members>, judged: bool, made: &mut Made) -> Result<Result<Route, String>, String> {
    let host = r.text("host");
    let groups = match grouped(r.text("who"), r.value("groups"), judged) {
        Ok(groups) => groups,
        Err(why) => return Ok(Err(why)),
    };
    let who = match r.text("who") {
        "public" => Who::Public,
        _ if gateway.text("sign_in_host").is_empty() => return Ok(Err("it signs people in, and its gateway has no sign-in host".into())),
        _ if !on.delivers(Delivers::SignIn) => return Ok(Err("it signs people in, and its gateway's node does not".into())),
        "signed-in" => groups.map_or(Who::SignedIn, Who::Groups),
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
    let certificate = match domains.covering(host) {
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
/// the times at which they end, so nothing has to come to take them back. A code that is over is not
/// sent, and neither is one whom a provider vouched for that is declared no longer, also when another
/// has its issuer.
fn signed_in(on: &On<'_, '_>, provider: Option<&Seen>, made: &mut Made) -> Result<(), String> {
    for s in on.look.within(on.look.root, "sign_in")? {
        made.from.insert(s.id);
        match live(on, &s, provider, made)? {
            Some(live) => made.items.push(Item::LiveSignIn(live)),
            None => made.left_out.push(LeftOut { object: s.id, item: ItemId::LiveSignIn(s.id), why: "the sign-in has no person, no time or no code that can be sent, or is by a provider that is not declared".into() }),
        }
    }
    Ok(())
}

fn live(on: &On<'_, '_>, s: &Seen, provider: Option<&Seen>, made: &mut Made) -> Result<Option<LiveSignIn>, String> {
    let Some((admitted, ends_ms)) = time_ms(s.text("made")).zip(time_ms(s.text("ends"))) else { return Ok(None) };
    let issuer = s.text("issuer");
    if !issuer.is_empty() {
        // Whoever has the same name in the store is someone else, so no person goes with it.
        let by = provider.is_some_and(|p| vouches(p, s)) && !s.text("subject").is_empty();
        let vouched = Some(Vouched { issuer: issuer.to_owned(), subject: s.text("subject").to_owned() });
        return Ok(by.then(|| LiveSignIn { id: s.id, person: None, name: s.text("name").to_owned(), vouched, groups: texts(s.value("groups")), ends_ms, code: None }));
    }
    let mut persons = BTreeMap::new();
    for id in on.look.refs(s, "person")?.to.into_values() {
        made.from.insert(id);
        persons.extend(on.object(id)?.filter(|p| p.live()).map(|p| (id, p.name.clone())));
    }
    let person = persons.into_iter().next().zip(Secret::new(s.text("code").as_bytes().to_vec()));
    Ok(person.map(|((person, name), code)| {
        let code = Some(Admitted { code, ends_ms: admitted + CODE_MS }).filter(|c| on.wall < c.ends_ms);
        LiveSignIn { id: s.id, person: Some(person), name, vouched: None, groups: Vec::new(), ends_ms, code }
    }))
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    /// Plans refuse each of these. What a store holds all the same is served to nobody.
    #[test]
    fn a_route_for_groups_is_served_by_its_groups_or_not_at_all() {
        let friends = json!(["friends"]);
        assert_eq!(grouped("signed-in", &friends, true), Ok(Some(vec!["friends".to_owned()])));
        for who in ["public", "members", "signed-in"] {
            assert_eq!(grouped(who, &json!([]), false), Ok(None));
        }
        for (who, groups, judged) in [("signed-in", &friends, false), ("public", &friends, true), ("members", &friends, true), ("signed-in", &json!(["friends", 1]), true), ("signed-in", &json!([1]), true), ("signed-in", &Json::Null, true)] {
            assert!(grouped(who, groups, judged).is_err(), "{who} {groups} {judged}");
        }
    }
}
