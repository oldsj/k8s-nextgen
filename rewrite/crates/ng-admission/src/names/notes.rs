//! What a plan tells of a route that it takes (ADR 0025): where it is served, whom it lets in, what
//! its certificate is good for, and what a device needs before a browser opens it.

use super::{Domain, Domains, Gateway, Lost, Names, Provider, covering, of_put, of_row, route, some};
use crate::eval::{Item, left};
use crate::files::unbase64;
use crate::gateway::Members;
use crate::signin::LIFE_MS;
use ng_model::{CALLBACK, Id, Page, State};
use serde_json::{Value as Json, json};
use sha2::{Digest, Sha256};
use std::collections::BTreeSet;
use std::net::IpAddr;

/// Where a gateway gives the root of the cluster's authority to anyone, on port 80.
const ROOT: &str = "/.nextgen/root.pem";

fn one_of(groups: Vec<String>) -> String {
    if groups.len() == 1 { format!("the group {}", some(groups)) } else { format!("one of the groups {}", some(groups)) }
}

/// What a plan tells whoever declares a provider, or a gateway that signs people in by one: what is
/// to be registered there, and how long someone stays signed in.
pub(super) fn sign_in<'i>(items: impl Iterator<Item = &'i Item>, providers: &[Provider], gateways: &[Gateway]) -> Vec<Json> {
    let mut out = Vec::new();
    for it in items {
        let object = format!("{}/{}", it.krow.name, it.name);
        let is = providers.iter().find(|p| p.id == it.id);
        // A gateway tells its own address, and a provider every gateway's.
        for g in gateways.iter().filter(|g| !g.sign_in_host.is_empty() && !providers.is_empty() && (is.is_some() || g.id == it.id)) {
            let url = format!("https://{}{CALLBACK}", g.sign_in_host);
            let words = format!("register {url} at the provider as the client's redirect URI: people who sign in at gateway {} come back there", g.name);
            out.push(json!({"object": object, "code": "callback", "words": words, "facts": {"url": url, "gateway": g.name}}));
        }
        if let Some(p) = is {
            let minutes = p.lasts_ms.min(LIFE_MS) / 60_000;
            let words = format!("who signs in stays so for {minutes} min, 12 h at the most. Someone who is removed at the provider, or taken out of a group there, keeps what they had until then, or until an administrator of the root ends the sign-in");
            out.push(json!({"object": object, "code": "lasts", "words": words, "facts": {"minutes": minutes}}));
        }
    }
    out
}

impl Names<'_, '_> {
    /// What a plan tells of a provider that is new, or has another issuer: the routes that let in
    /// whoever is signed in, which is then everyone whom that provider signs in.
    pub(super) fn opened(&self, before: &[Provider], after: &[Provider]) -> Result<Option<Json>, String> {
        let Some(p) = after.iter().find(|p| !before.iter().any(|b| b.id == p.id && b.issuer == p.issuer)) else { return Ok(None) };
        let mut open = Lost::default();
        for (_, r) in self.ledger.routes.all.iter().filter(|(id, r)| r.open && !self.changed.contains(id)) {
            self.lose(&mut open, r)?;
        }
        for it in self.put.values().flatten() {
            if let Some(r) = of_put(it).map(|read| route(self.tenant, &it.name, &read)).filter(|r| r.open) {
                self.lose(&mut open, &r)?;
            }
        }
        let facts = json!({"issuer": p.issuer, "routes": open.seen.len(), "more": open.hidden});
        Ok(open.said().map(|those| {
            let words = format!("everyone who has an account at {} gets in where a route has who: signed-in and no groups: {those}. To let in fewer, give such a route groups, or who: members", p.issuer);
            json!({"object": format!("identity_provider/{}", p.name), "code": "opens", "words": words, "facts": facts})
        }))
    }

    pub(super) fn notes(&self, routes: &[&Item], domains: &Domains<'_>, gateways: &[Gateway]) -> Result<Vec<Json>, String> {
        let members = Members::read(self.c.reader())?;
        let mut out = Vec::new();
        for it in routes {
            let mut read = |code: &str, words: String, facts: Json| out.push(json!({"object": format!("route/{}", it.name), "code": code, "words": words, "facts": facts}));
            let field = |name: &str| left(self.c, self.items, it.id, name).map(Option::unwrap_or_default);
            let of = ["host", "port", "gateway", "certificate", "who", "groups"].map(|name| field(name).map(|v| (name, v)));
            let of = of.into_iter().collect::<Result<Vec<_>, _>>()?;
            let r = route(self.tenant, &it.name, &|name| of.iter().find(|(n, _)| *n == name).map(|(_, v)| v.clone()).unwrap_or_default());
            let (host, url) = (&r.host, format!("https://{}", r.host));

            // Nobody is served without one, so there is one.
            let Some(name) = self.gateway_of(r.tenant, &r.gateway)? else { continue };
            let by = if r.gateway.is_empty() { ", its tenant's default" } else { "" };
            let gateway = gateways.iter().find(|g| g.name == name).filter(|_| self.is_given(&r.gateway));
            match gateway {
                Some(g) => read("served", format!("{url} is served by gateway {name}{by}, at {} on port 443; port 80 sends a browser there", g.address), json!({"url": url, "gateway": name, "address": g.address})),
                None => read("served", format!("{url} is served by gateway {name}{by}; whoever runs the cluster says at which address"), json!({"url": url, "gateway": name})),
            }

            let who = field("who")?;
            match who.as_str() {
                Some("public") => read("lets-in", "anyone who reaches the gateway, with no sign-in".into(), json!({"who": who})),
                Some("members") => {
                    let (named, more) = self.members(&members)?;
                    let path = self.c.tenant_path(self.tenant)?;
                    let whom = match (named.is_empty(), more) {
                        (true, 0) => format!("nobody yet: no person has a role on {path} or above it"),
                        (false, 0) => some(named.clone()),
                        (true, _) => format!("{more} that this token may not read"),
                        (false, _) => format!("{}, and {more} that this token may not read", some(named.clone())),
                    };
                    read("lets-in", format!("the persons with a role on {path} or above it, once they are signed in: {whom}. They sign in by a code, which takes a token of their own on the root: one below the root admits no browser"), json!({"who": who, "members": named, "more": more}));
                }
                _ if r.groups => {
                    let groups = field("groups")?;
                    let named = groups.as_array().into_iter().flatten().filter_map(Json::as_str).map(|g| format!("{g:?}")).collect();
                    read("lets-in", format!("whoever the identity provider says is in {}, as it said when they signed in; a code lets in nobody here", one_of(named)), json!({"who": who, "groups": groups}));
                }
                _ => read("lets-in", "every person who is signed in, by a code or by the identity provider if one is declared".into(), json!({"who": who})),
            }

            let Some(d) = covering(domains, host) else { continue };
            if let Some(words) = d.without(host) {
                read("certificate", words, json!({"domain": d.domain, "certificates": d.certificates}));
                continue;
            }
            let words = format!("its certificate is the cluster's own, renewed by itself. A browser warns until its device trusts the cluster's root, which vouches for {} and what is under it, and for nothing else", d.domain);
            read("certificate", words, json!({"domain": d.domain, "certificates": d.certificates}));
            let Some(g) = gateway else { continue };
            let names = if r.signs_in && !g.sign_in_host.is_empty() { format!("{host} {}", g.sign_in_host) } else { host.clone() };
            let line = format!("{} {names}", g.address);
            read("hosts", format!("no DNS holds the name: a device finds it by this line in its hosts file, or by a resolver that has the same: {line}"), json!({"line": line}));
            let at = match g.address.parse() {
                Ok(IpAddr::V6(a)) => format!("[{a}]"),
                Ok(IpAddr::V4(_)) | Err(_) => g.address.clone(),
            };
            let root = format!("http://{at}{ROOT}");
            let (is, facts) = match self.fingerprint(d)? {
                Some(sha256) => (format!("its fingerprint is {sha256}"), json!({"url": root, "sha256": sha256})),
                None => ("its fingerprint is in the plan of this route once the domain's certificate is issued, seconds after the domain is applied".into(), json!({"url": root})),
            };
            read("root", format!("a device gets the root at {root}, and {is}. Trust it only if the device shows the same: it comes over plain HTTP, which can be changed on its way"), facts);
        }
        Ok(out)
    }

    /// Whether the writer may be told of the gateway behind a name. One who reads the root may. So
    /// may one whose tenant was given the gateway by whoever is above them. One who wrote the name
    /// themselves would learn whether there is such a gateway (ADR 0022).
    fn is_given(&self, own: &str) -> bool {
        let named = |t: &Id| left(self.c, self.items, *t, "gateway").is_ok_and(|g| g.is_some_and(|g| !g.is_null()));
        self.root || own.is_empty() && self.ledger.up(self.tenant).find(named).is_some_and(|t| !self.ledger.up(t).nth(1).is_some_and(|above| self.sees(above)))
    }

    /// Whom a route for members lets in here: the names that the writer may read, and how many more.
    fn members(&self, members: &Members) -> Result<(Vec<String>, usize), String> {
        let line: Vec<Id> = self.ledger.up(self.tenant).collect();
        let all = members.of(line.iter().copied());
        let seen: BTreeSet<Id> = line.iter().filter(|t| self.sees(**t)).flat_map(|t| members.on(*t)).collect();
        let mut names = Vec::new();
        for id in &seen {
            names.extend(self.c.get(*id)?.map(|a| a.name));
        }
        names.sort();
        Ok((names, all.len() - seen.len()))
    }

    /// Of the root that signed a domain's certificate, which is the last of its chain. None: none is
    /// issued yet. It is no secret: the gateway sends it to whoever connects.
    fn fingerprint(&self, d: &Domain) -> Result<Option<String>, String> {
        let c = self.c;
        let Some(kind) = c.kind_row(c.root, "certificate")? else { return Ok(None) };
        let rows = c.reader().about(d.id, Page { after: None, limit: 0 }).map_err(|e| format!("the store's read failed: {e:?}"))?.items;
        let Some(row) = rows.iter().find(|r| r.kind == kind.id && r.state == State::Live) else { return Ok(None) };
        let def = c.kind_of(row)?.1;
        let chain = super::text(&of_row(&def, row)("chain"));
        let last = chain.rsplit("-----BEGIN CERTIFICATE-----").next().and_then(|rest| rest.split_once("-----END")).and_then(|(text, _)| unbase64(text));
        Ok(last.filter(|der| !der.is_empty()).map(|der| {
            let hex: String = Sha256::digest(&der).iter().map(|b| format!("{b:02x}")).collect();
            format!("sha256:{hex}")
        }))
    }
}
