//! What a plan accepts of a name (ADR 0025): one route for a host in the whole cluster, under a
//! domain that is declared, on a port that its workload declares, at a gateway that serves it. And
//! of the identity provider: there is one at most, and a route for groups needs it.
//! Each rule is judged of what the changeset leaves, from whichever side it is broken: a domain
//! that goes, a sign-in host that is taken, a workload that drops its port, a provider that goes.
//!
//! Whoever may not read another tenant is told that a host is taken, since they may not have it,
//! and nothing of who has it. A gateway that they may not read is not judged at all, because the
//! answer would say whether it is there (ADR 0022).

mod domain;
mod notes;

use crate::eval::{Action, Ctx, Item, each, left};
use crate::gateway::nearest;
use crate::ledger::Ledger;
use domain::Domain;
use ng_authz::{Catalog, Sight};
use ng_kinds::{KindDef, SubField, Value, codes, display};
use ng_model::{Change, Id, Page, RefRow, Row, State};
use serde_json::Value as Json;
use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet};
use std::net::IpAddr;

/// The most routes a refusal names. It counts the rest of those that the writer may read.
const MAX_SAID: usize = 8;
/// The most groups that a route lets in. A person is in no more of a provider's.
const MAX_GROUPS: usize = 64;

/// A live route, as far as names go.
struct Route {
    tenant: Id,
    name: String,
    host: String,
    port: i64,
    /// Empty: the one of the nearest tenant above that names one.
    gateway: String,
    certificate: String,
    signs_in: bool,
    /// It lets in the members of groups alone, whom only an identity provider names.
    groups: bool,
    /// It lets in everyone who is signed in.
    open: bool,
}

/// Every live route of the cluster, kept in step with the store by the ledger's fold. The store has
/// no index on a field, and to ask each of 20,000 tenants for its routes would hold up every
/// writer. A look by host takes as long whichever tenant has it.
#[derive(Default)]
pub(crate) struct Routes {
    all: HashMap<Id, Route>,
    by_host: HashMap<String, BTreeSet<Id>>,
}

/// The routes that some changes touched, as they are now. None: it is not live.
pub(crate) struct Moved(Vec<(Id, Option<Route>)>);

impl Routes {
    pub fn read<'c>(c: &Catalog<'_>, changes: impl Iterator<Item = &'c Change>) -> Result<Moved, String> {
        let Some(kind) = c.kind_row(c.root, "route")? else { return Ok(Moved(Vec::new())) };
        let ids: BTreeSet<Id> = changes.filter(|ch| ch.kind == kind.id).map(|ch| ch.id).collect();
        let now = |id: Id| -> Result<_, String> {
            let Some(row) = c.get(id)?.filter(|r| r.state == State::Live) else { return Ok((id, None)) };
            let def = c.kind_of(&row)?.1;
            Ok((id, Some(route(row.tenant, &row.name, &of_row(&def, &row)))))
        };
        ids.into_iter().map(now).collect::<Result<_, _>>().map(Moved)
    }

    pub fn follow(&mut self, moved: Moved) {
        for (id, now) in moved.0 {
            if let Some(was) = self.all.remove(&id)
                && let Some(ids) = self.by_host.get_mut(&was.host)
            {
                ids.remove(&id);
                if ids.is_empty() {
                    self.by_host.remove(&was.host);
                }
            }
            if let Some(now) = now {
                self.by_host.entry(now.host.clone()).or_default().insert(id);
                self.all.insert(id, now);
            }
        }
    }
}

/// A field of an object, in the form a person writes.
type Read<'a> = dyn Fn(&str) -> Json + 'a;

pub(crate) fn of_row<'a>(def: &'a KindDef, row: &'a Row) -> impl Fn(&str) -> Json + 'a {
    let read = |f: &SubField| display(&f.ty, &def.read(f, row.fields.get(&f.id)));
    move |name| def.field(name).map_or(Json::Null, read)
}

/// The same of an object that the changeset puts. None: it puts none.
fn of_put(it: &Item) -> Option<impl Fn(&str) -> Json + '_> {
    let (Action::Insert { values } | Action::Update { values, .. }) = &it.action else { return None };
    let read = |f: &SubField| display(&f.ty, values.get(&f.id).map_or(&Value::Absent, |(v, _)| v));
    Some(move |name: &str| it.def.field(name).map_or(Json::Null, read))
}

fn text(j: &Json) -> String {
    j.as_str().unwrap_or_default().to_owned()
}

fn route(tenant: Id, name: &str, read: &Read<'_>) -> Route {
    let of = |field: &str| text(&read(field));
    let groups = read("groups").as_array().is_some_and(|g| !g.is_empty());
    Route {
        tenant,
        name: name.to_owned(),
        host: of("host"),
        port: read("port").as_i64().unwrap_or(0),
        gateway: of("gateway"),
        certificate: of("certificate"),
        signs_in: of("who") != "public",
        groups,
        open: of("who") == "signed-in" && !groups,
    }
}

struct Gateway {
    id: Id,
    name: String,
    address: String,
    sign_in_host: String,
}

fn gateway(id: Id, name: &str, read: &Read<'_>) -> Gateway {
    Gateway { id, name: name.to_owned(), address: text(&read("address")), sign_in_host: text(&read("sign_in_host")) }
}

struct Provider {
    id: Id,
    name: String,
    issuer: String,
    lasts_ms: i64,
}

fn provider(id: Id, name: &str, read: &Read<'_>) -> Provider {
    Provider { id, name: name.to_owned(), issuer: text(&read("issuer")), lasts_ms: read("signed_in_for").as_i64().unwrap_or(0) }
}

/// Why a text is no issuer that a provider's own description can be compared with and asked at.
fn not_an_issuer(issuer: &str) -> Option<&'static str> {
    let Some(rest) = issuer.strip_prefix("https://") else { return Some("it does not begin with https://, over which its description and its keys are read") };
    let (host, port) = rest.split('/').next().map(|h| h.split_once(':').map_or((h, None), |(h, p)| (h, Some(p)))).unwrap_or_default();
    if !issuer.bytes().all(|b| b.is_ascii_graphic()) || issuer.contains(['?', '#', '@', '\\']) {
        Some("it has a query, a fragment, a login, a space or a character that a URL does not have")
    } else if !is_name(host) {
        Some("its host is not a DNS name in lowercase letters")
    } else if port.is_some_and(|p| p.starts_with('0') || p.parse::<u16>().is_err()) {
        Some("its port is none")
    } else {
        None
    }
}

/// The objects of a kind of the root before the changeset, and as it leaves them.
fn both<T>(c: &Catalog<'_>, kind: Id, items: &[Item], make: fn(Id, &str, &Read<'_>) -> T) -> Result<(Vec<T>, Vec<T>), String> {
    let (mut before, mut after) = (Vec::new(), Vec::new());
    let changed: HashSet<Id> = items.iter().filter(|it| changes(it)).map(|it| it.id).collect();
    each(c, c.root, kind, |row| {
        let def = c.kind_of(&row)?.1;
        let read = of_row(&def, &row);
        before.push(make(row.id, &row.name, &read));
        if !changed.contains(&row.id) {
            after.push(make(row.id, &row.name, &read));
        }
        Ok(true)
    })?;
    for it in items.iter().filter(|it| it.krow.id == kind) {
        if let Some(read) = of_put(it) {
            after.push(make(it.id, &it.name, &read));
        }
    }
    Ok((before, after))
}

fn changes(it: &Item) -> bool {
    !matches!(it.action, Action::Unchanged)
}

/// Whether this is a name as DNS and a certificate hold it, in the one spelling that the gateway
/// compares: two spellings of one name would be two names here and one there. A last label that is
/// a number makes it an address to a browser.
fn is_name(h: &str) -> bool {
    let label = |l: &str| {
        let plain = |b: u8| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-';
        !l.is_empty() && l.len() <= 63 && l.bytes().all(plain) && !l.starts_with('-') && !l.ends_with('-')
    };
    let number = |l: &str| l.bytes().all(|b| b.is_ascii_digit()) || l.strip_prefix("0x").is_some_and(|x| x.bytes().all(|b| b.is_ascii_hexdigit()));
    h.len() <= 253 && h.split('.').all(label) && h.rsplit_once('.').is_some_and(|(_, last)| !number(last))
}

fn not_a_name(h: &str) -> String {
    format!("{h:?} is not a DNS name: two labels or more of lowercase letters, digits and hyphens, 63 bytes at most each and 253 together, with no dot at the end, no * and no address")
}

/// The declared domains by name.
type Domains<'a> = BTreeMap<&'a str, &'a Domain>;

fn by_name(all: &[Domain]) -> Domains<'_> {
    all.iter().map(|d| (d.domain.as_str(), d)).collect()
}

/// The declared domain that a host is under or is, the longest there is.
fn covering<'a>(domains: &Domains<'a>, host: &str) -> Option<&'a Domain> {
    let mut at = Some(host);
    while let Some(name) = at {
        if let Some(d) = domains.get(name) {
            return Some(d);
        }
        at = name.split_once('.').map(|(_, rest)| rest);
    }
    None
}

/// The labels of a host in front of its domain, with no dot at the end. Empty: it is the apex.
fn labels<'a>(host: &'a str, d: &Domain) -> &'a str {
    host.strip_suffix(&d.domain).map_or(host, |l| l.trim_end_matches('.'))
}

/// Why a host may not be routed under the domains there are.
enum Wrong<'a> {
    Undeclared,
    Deep(&'a Domain),
    Apex(&'a Domain),
    NoCertificates(&'a Domain),
    NotTheClusters,
    TheClusters(&'a Domain),
}

/// All that is wrong of a route's host and of the certificate it asks for.
fn wrongs<'a>(domains: &Domains<'a>, host: &str, certificate: &str, in_root: bool) -> Vec<Wrong<'a>> {
    let cluster = certificate == "cluster";
    let Some(d) = covering(domains, host) else { return vec![if cluster { Wrong::NotTheClusters } else { Wrong::Undeclared }] };
    let mut out = Vec::new();
    let before = labels(host, d);
    if before.is_empty() && !in_root {
        out.push(Wrong::Apex(d));
    }
    if before.contains('.') {
        out.push(Wrong::Deep(d));
    }
    match (cluster, d.certificates.as_str()) {
        (true, "cluster") => {}
        (true, _) => out.push(Wrong::NotTheClusters),
        (false, "cluster") => out.push(Wrong::TheClusters(d)),
        (false, "none") => out.push(Wrong::NoCertificates(d)),
        (false, _) => {}
    }
    out
}

/// Whether a gateway can sign people in at a host: one label below a domain with certificates.
fn signs_in_at(domains: &Domains<'_>, host: &str) -> bool {
    covering(domains, host).is_some_and(|d| {
        let before = labels(host, d);
        d.certificates != "none" && !before.is_empty() && !before.contains('.')
    })
}

struct Refusal {
    code: &'static str,
    kind: &'static str,
    object: String,
    field: Option<&'static str>,
    message: String,
}

struct Names<'a, 'r> {
    c: &'a Catalog<'r>,
    items: &'a [Item],
    ledger: &'a Ledger,
    sight: &'a Sight,
    tenant: Id,
    /// Whether the writer may read the root, where domains and gateways are.
    root: bool,
    /// What the changeset puts or deletes: the ledger's routes stand for the rest.
    changed: HashSet<Id>,
    /// The hosts of the routes it puts.
    put: HashMap<String, Vec<&'a Item>>,
    out: Vec<Refusal>,
}

pub(crate) fn judge(cx: &mut Ctx<'_, '_>, items: &[Item], ledger: &Ledger, sight: &Sight) -> Result<(), String> {
    let c = cx.c;
    let kind = |name: &str| c.kind_row(c.root, name).map(|k| k.map(|k| k.id));
    let (Some(routes), Some(workloads), Some(domains), Some(gateways)) = (kind("route")?, kind("workload")?, kind("domain")?, kind("gateway")?) else { return Ok(()) };
    let Some(providers) = kind("identity_provider")? else { return Ok(()) };
    let of = |kind: Id| items.iter().filter(move |it| it.krow.id == kind && changes(it));
    let mut n = Names { c, items, ledger, sight, tenant: cx.tenant, root: sight.sees(c, c.root)?, changed: HashSet::new(), put: HashMap::new(), out: Vec::new() };
    n.changed.extend(items.iter().filter(|it| changes(it)).map(|it| it.id));
    for it in of(routes) {
        if let Some(read) = of_put(it) {
            n.put.entry(text(&read("host"))).or_default().push(it);
        }
    }
    for it in of(workloads) {
        n.ports_left(it)?;
    }
    // One that is asked for as it is already is told of too.
    let put: Vec<&Item> = items.iter().filter(|it| it.krow.id == routes && !matches!(it.action, Action::Delete { .. })).collect();
    let mut told = Vec::new();
    if !put.is_empty() || [routes, domains, gateways, providers, c.tenant_kind].iter().any(|k| of(*k).next().is_some()) {
        let (domains_before, domains_after) = both(c, domains, items, Domain::read)?;
        let (gateways_before, gateways_after) = both(c, gateways, items, gateway)?;
        let (providers_before, providers_after) = both(c, providers, items, provider)?;
        let (before, after) = (by_name(&domains_before), by_name(&domains_after));
        for it in of(routes) {
            if let Some(read) = of_put(it) {
                n.route(it, &read, workloads, &after, &gateways_after)?;
                n.groups(it, &read, !providers_after.is_empty());
            }
        }
        for it in of(providers) {
            n.provider(it, &providers_before, &providers_after)?;
        }
        for it in of(domains).filter(|it| of_put(it).is_some()) {
            n.domain(it, &domains_after);
        }
        if of(domains).next().is_some() {
            n.domains_left(&before, &after, &gateways_before)?;
        }
        for it in of(gateways) {
            n.gateway(it, &gateways_before, &gateways_after)?;
            n.sign_in_host(it, &after, &gateways_after)?;
        }
        n.defaults_left(of(c.tenant_kind), &gateways_after)?;
        if n.out.is_empty() {
            if !put.is_empty() {
                told = n.notes(&put, &after, &gateways_after)?;
            }
            let shown = items.iter().filter(|it| (it.krow.id == providers || it.krow.id == gateways) && !matches!(it.action, Action::Delete { .. }));
            told.extend(notes::sign_in(shown, &providers_after, &gateways_after));
            told.extend(n.opened(&providers_before, &providers_after)?);
        }
    }
    for r in n.out {
        cx.reject(r.code, r.kind, &r.object, r.field, r.message);
    }
    cx.notes.extend(told);
    Ok(())
}

impl Names<'_, '_> {
    fn sees(&self, tenant: Id) -> bool {
        self.sight.sees_line(self.ledger.up(tenant))
    }

    fn refuse(&mut self, code: &'static str, kind: &'static str, object: &str, field: Option<&'static str>, message: String) {
        self.out.push(Refusal { code, kind, object: object.to_owned(), field, message });
    }

    fn route(&mut self, it: &Item, read: &Read<'_>, workloads: Id, domains: &Domains<'_>, gateways: &[Gateway]) -> Result<(), String> {
        let c = self.c;
        let r = route(self.tenant, &it.name, read);
        let host = &r.host;
        if is_name(host) {
            for w in wrongs(domains, host, &r.certificate, self.tenant == c.root) {
                let (code, field, msg) = self.said(host, &w, domains)?;
                self.refuse(code, "route", &r.name, Some(field), msg);
            }
            if let Some(other) = self.routed_by(host, Some(it.id))? {
                self.refuse("R0203", "route", &r.name, Some("host"), format!("{host} is already routed by {other}: a host has one route in the cluster, so give this route another"));
            }
            if let Some(g) = gateways.iter().find(|g| g.sign_in_host == *host) {
                let whose = if self.root { format!("gateway {}'s sign-in host", g.name) } else { "a gateway's sign-in host".into() };
                self.refuse("R0209", "route", &r.name, Some("host"), format!("{host} is {whose}, which no route takes: give the route another host"));
            }
        } else {
            self.refuse(codes::RANGE, "route", &r.name, Some("host"), not_a_name(host));
        }

        // The port. A workload that is not there yet is judged when it is made.
        let to = text(&read("to"));
        let workload = match self.items.iter().find(|w| w.krow.id == workloads && w.name == to) {
            Some(w) => Some(w.id),
            None => c.find(self.tenant, workloads, &to)?.map(|w| w.id),
        };
        if let Some(ports) = workload.map(|w| left(c, self.items, w, "ports")).transpose()?.flatten()
            && let Some(msg) = undeclared(&ports, r.port)
        {
            self.refuse("R0204", "route", &r.name, Some("port"), format!("workload {to} does not declare port {}: {msg}", r.port));
        }

        // The gateway. Whether one that the writer may not read is there, they are not told.
        let Some(named) = self.gateway_of(r.tenant, &r.gateway)? else {
            let msg = format!("no gateway serves it in tenant {}: name one in the route's gateway field, or in the gateway field of the tenant or of one above it", c.tenant_path(r.tenant)?);
            self.refuse("R0206", "route", &r.name, Some("gateway"), msg);
            return Ok(());
        };
        if !self.root {
            return Ok(());
        }
        match gateways.iter().find(|g| g.name == named) {
            None => {
                let msg = format!("no gateway serves it in tenant {}: {named} is not a gateway in the root tenant", c.tenant_path(r.tenant)?);
                self.refuse("R0206", "route", &r.name, Some("gateway"), msg);
            }
            Some(g) if g.sign_in_host.is_empty() && r.signs_in => {
                let such = covering(domains, host).map(|d| format!(", such as sign-in.{}", d.domain)).unwrap_or_default();
                self.refuse("R0211", "route", &r.name, Some("who"), format!("it signs people in, and gateway {named} has no sign-in host: set sign_in_host on the gateway{such}"));
            }
            Some(_) => {}
        }
        Ok(())
    }

    /// Whom a route for groups lets in is a provider's to say. Whether one is declared is told to
    /// every writer, since the route would open to nobody without, and not which one.
    fn groups(&mut self, it: &Item, read: &Read<'_>, declared: bool) {
        let groups = read("groups");
        let groups = groups.as_array().map(Vec::as_slice).unwrap_or_default();
        if groups.is_empty() {
            return;
        }
        let mut no = |code, message: String| self.refuse(code, "route", &it.name, Some("groups"), message);
        let who = text(&read("who"));
        if who != "signed-in" {
            no("P0524", format!("groups narrow who: signed-in, and this route has who: {who}: set who to signed-in, or take groups out"));
        }
        let shows = |g: &Json| g.as_str().is_some_and(|g| !g.is_empty() && g.trim() == g && !g.chars().any(char::is_control));
        if groups.len() > MAX_GROUPS || !groups.iter().all(shows) {
            no(codes::RANGE, format!("a route takes at most {MAX_GROUPS} groups, each as the provider writes it, and none that is empty or has a space at an end or a character that does not show"));
        }
        if !declared {
            no("R0210", "groups are read from an identity provider, and none is declared: the cluster's own sign-in by a code knows no groups. An identity_provider in the root tenant declares one; without it, take groups out".into());
        }
    }

    /// One provider at most, and the routes for groups when the last one goes.
    fn provider(&mut self, it: &Item, before: &[Provider], after: &[Provider]) -> Result<(), String> {
        const KIND: &str = "identity_provider";
        if let Some(p) = after.iter().find(|p| p.id == it.id) {
            if let Some(why) = not_an_issuer(&p.issuer) {
                self.refuse(codes::RANGE, KIND, &p.name, Some("issuer"), format!("{:?} is no issuer: {why}", p.issuer));
            }
            if let Some(other) = after.iter().find(|o| o.id != p.id) {
                self.refuse("R0605", KIND, &p.name, None, format!("{} is already the cluster's identity provider, and nothing chooses between two at sign-in: change that one instead", other.name));
            }
        } else if after.is_empty() && before.iter().any(|p| p.id == it.id) {
            let mut lost = Lost::default();
            for r in self.ledger.routes.all.iter().filter(|(id, r)| r.groups && !self.changed.contains(id)).map(|(_, r)| r) {
                self.lose(&mut lost, r)?;
            }
            if let Some(those) = lost.said() {
                let msg = format!("{those}: it lets in groups, which only an identity provider names, and this is the last one. Take groups out there first, or delete the route");
                self.refuse("R0210", KIND, &it.name, None, msg);
            }
        }
        Ok(())
    }

    /// What a route's writer is told of its host. The domain that covers it is named to everyone:
    /// it is a part of the host they wrote. The others are the root's.
    fn said(&self, host: &str, wrong: &Wrong<'_>, domains: &Domains<'_>) -> Result<(&'static str, &'static str, String), String> {
        Ok(match wrong {
            Wrong::Undeclared => {
                let above = host.split_once('.').map_or(host, |(_, rest)| rest);
                let mut msg = format!("no declared domain covers {host}. Declare one, a domain object for {above} in the root tenant, or use a host under one that is declared, or under the cluster's own with certificate: cluster");
                if self.root && !domains.is_empty() {
                    msg.push_str(&format!(": {}", some(domains.keys().map(|d| (*d).to_owned()).collect())));
                }
                ("R0201", "host", msg)
            }
            Wrong::Deep(d) => {
                let d = &d.domain;
                let near = labels(host, domains[d.as_str()]).replace('.', "-");
                ("R0202", "host", format!("{host} is more than one label below {d}, so the domain's certificate, which names {d} and *.{d}, does not cover it: use a host such as {near}.{d}, or declare a domain for the labels above it"))
            }
            Wrong::Apex(d) => {
                let msg = format!("{host} is the apex of domain {}, which only a route in the root tenant may use, and this one is in tenant {}: use a host one label below it", d.domain, self.c.tenant_path(self.tenant)?);
                ("R0214", "host", msg)
            }
            Wrong::NoCertificates(d) => {
                let object = if self.root { format!(": set certificates on domain {}", d.object) } else { String::new() };
                ("R0208", "host", format!("{host} is under domain {}, which obtains no certificates, and a route is never served without TLS{object}", d.domain))
            }
            Wrong::NotTheClusters => {
                let own = domains.values().find(|d| self.root && d.certificates == "cluster").map(|d| format!(", {}", d.domain)).unwrap_or_default();
                ("R0215", "certificate", format!("{host} is not under the cluster's own domain{own}, and the root of the cluster's authority vouches only for names under that: use a host under it, or leave certificate at shared under a domain of your own"))
            }
            Wrong::TheClusters(d) => {
                let msg = format!("{host} is under {}, whose certificates come from the cluster's own authority, and a route asks for one by name: set certificate to cluster, and a browser warns until the cluster's root is trusted on its device", d.domain);
                ("R0216", "certificate", msg)
            }
        })
    }

    /// Who else routes a host once the changeset is in: one that the writer may read, if there is one.
    fn routed_by(&self, host: &str, but: Option<Id>) -> Result<Option<String>, String> {
        if let Some(it) = self.put.get(host).into_iter().flatten().find(|it| Some(it.id) != but) {
            return Ok(Some(format!("route {} of this changeset", it.name)));
        }
        let mut hidden = None;
        let others = self.ledger.routes.by_host.get(host).into_iter().flatten().filter(|id| !self.changed.contains(id));
        for r in others.filter_map(|id| self.ledger.routes.all.get(id)) {
            if self.sees(r.tenant) {
                return Ok(Some(format!("route {} of tenant {}", r.name, self.c.tenant_path(r.tenant)?)));
            }
            hidden = Some("a route in another tenant".to_owned());
        }
        Ok(hidden)
    }

    /// The gateway that serves a tenant's route, as the changeset leaves it: its own, else that of the
    /// nearest tenant at or above it that names one. None: nothing names any.
    fn gateway_of(&self, tenant: Id, own: &str) -> Result<Option<String>, String> {
        if !own.is_empty() {
            return Ok(Some(own.to_owned()));
        }
        nearest(self.ledger.up(tenant), |t| Ok(left(self.c, self.items, t, "gateway")?.and_then(|name| name.as_str().map(str::to_owned))))
    }

    /// The address, and the routes that sign people in at a gateway whose sign-in host goes.
    fn gateway(&mut self, it: &Item, before: &[Gateway], after: &[Gateway]) -> Result<(), String> {
        let Some(g) = after.iter().find(|g| g.id == it.id) else { return Ok(()) };
        if !g.address.parse::<IpAddr>().is_ok_and(|a| !a.is_unspecified() && !a.is_multicast()) {
            let msg = format!("{:?} is not an address that a node can hold: write one as 192.0.2.10 or 2001:db8::10, with no port", g.address);
            self.refuse(codes::RANGE, "gateway", &g.name, Some("address"), msg);
        }
        if g.sign_in_host.is_empty() && before.iter().any(|b| b.id == g.id && !b.sign_in_host.is_empty()) {
            let mut lost = Lost::default();
            for r in self.ledger.routes.all.iter().filter(|(id, r)| r.signs_in && !self.changed.contains(id)).map(|(_, r)| r) {
                if self.gateway_of(r.tenant, &r.gateway)?.as_ref() == Some(&g.name) {
                    self.lose(&mut lost, r)?;
                }
            }
            if let Some(those) = lost.said() {
                let msg = format!("{those}: people are signed in there, and a gateway with no sign-in host signs nobody in. Keep the sign-in host, or change or delete that first");
                self.refuse("R0211", "gateway", &g.name, Some("sign_in_host"), msg);
            }
        }
        Ok(())
    }

    /// Adds a route to those that a change leaves without what they had.
    fn lose(&self, lost: &mut Lost, r: &Route) -> Result<(), String> {
        if self.sees(r.tenant) {
            lost.seen.push(format!("route {} of tenant {}", r.name, self.c.tenant_path(r.tenant)?));
        } else {
            lost.hidden = true;
        }
        Ok(())
    }

    fn sign_in_host(&mut self, it: &Item, domains: &Domains<'_>, gateways: &[Gateway]) -> Result<(), String> {
        let Some(g) = gateways.iter().find(|g| g.id == it.id && !g.sign_in_host.is_empty()) else { return Ok(()) };
        let (host, field) = (&g.sign_in_host, Some("sign_in_host"));
        if !is_name(host) {
            self.refuse(codes::RANGE, "gateway", &g.name, field, not_a_name(host));
            return Ok(());
        }
        if !signs_in_at(domains, host) {
            let such = covering(domains, host).or_else(|| domains.values().next().copied()).filter(|d| d.certificates != "none");
            let such = such.map(|d| format!(": use one such as sign-in.{}", d.domain)).unwrap_or_default();
            self.refuse("R0701", "gateway", &g.name, field, format!("sign-in host {host} is not one label below a declared domain that obtains certificates{such}"));
        }
        if let Some(other) = self.routed_by(host, None)? {
            self.refuse("R0702", "gateway", &g.name, field, format!("{host} is already routed by {other}: choose another sign-in host, or change that route"));
        }
        if let Some(other) = gateways.iter().find(|o| o.id != g.id && o.sign_in_host == *host) {
            self.refuse(codes::RANGE, "gateway", &g.name, field, format!("{host} is gateway {}'s sign-in host, and each gateway has its own", other.name));
        }
        Ok(())
    }

    /// The routes that rely on a tenant's default gateway, and that no gateway would serve after its
    /// change, or one that cannot sign their people in.
    fn defaults_left<'i>(&mut self, tenants: impl Iterator<Item = &'i Item>, gateways: &[Gateway]) -> Result<(), String> {
        for it in tenants {
            let Action::Update { changed, .. } = &it.action else { continue };
            if !it.def.field("gateway").is_some_and(|f| changed.contains(&f.id)) {
                continue;
            }
            let (mut unserved, mut no_sign_in) = (Lost::default(), Lost::default());
            let mut named: HashMap<Id, Option<String>> = HashMap::new();
            for (id, r) in &self.ledger.routes.all {
                if !r.gateway.is_empty() || self.changed.contains(id) || !self.ledger.up(r.tenant).any(|t| t == it.id) {
                    continue;
                }
                let name = match named.get(&r.tenant) {
                    Some(name) => name.clone(),
                    None => named.entry(r.tenant).or_insert(self.gateway_of(r.tenant, "")?).clone(),
                };
                match name.map(|name| gateways.iter().find(|g| g.name == name)) {
                    // As for a route: one that the writer may not read is not judged.
                    Some(_) if !self.root => {}
                    Some(Some(g)) if r.signs_in && g.sign_in_host.is_empty() => self.lose(&mut no_sign_in, r)?,
                    Some(Some(_)) => {}
                    Some(None) | None => self.lose(&mut unserved, r)?,
                }
            }
            if let Some(those) = unserved.said() {
                let msg = format!("no gateway would serve {those}, which names none and relies on this one: set gateway to one in the root tenant, or name one there first");
                self.refuse("R0206", "tenant", &it.name, Some("gateway"), msg);
            }
            if let Some(those) = no_sign_in.said() {
                let msg = format!("{those}: people are signed in there, which names no gateway and relies on this one, and this one has no sign-in host: set sign_in_host on the gateway first");
                self.refuse("R0211", "tenant", &it.name, Some("gateway"), msg);
            }
        }
        Ok(())
    }

    /// The routes that a workload leaves on a port it does not declare, those that waited for a
    /// workload of its name among them.
    fn ports_left(&mut self, it: &Item) -> Result<(), String> {
        let new = match &it.action {
            Action::Insert { .. } => true,
            Action::Update { changed, .. } if it.def.field("ports").is_some_and(|f| changed.contains(&f.id)) => false,
            Action::Update { .. } | Action::Unchanged | Action::Delete { .. } => return Ok(()),
        };
        let Some(ports) = of_put(it).map(|read| read("ports")) else { return Ok(()) };
        let r = self.c.reader();
        let mut from: Vec<RefRow> = Vec::new();
        let mut after = None;
        loop {
            let page = Page { after: after.take(), limit: 0 };
            let p = if new { r.waiting(self.tenant, it.krow.id, &it.name, page) } else { r.refs_to(it.id, page) }.map_err(|e| format!("the store's read failed: {e:?}"))?;
            from.extend(p.items);
            match p.next {
                Some(n) => after = Some(n),
                None => break,
            }
        }
        for id in from.iter().map(|r| r.from) {
            if let Some(r) = self.ledger.routes.all.get(&id).filter(|_| !self.changed.contains(&id))
                && let Some(msg) = undeclared(&ports, r.port)
            {
                let msg = format!("route {} is to port {}, which it does not declare: {msg}", r.name, r.port);
                self.refuse("R0204", "workload", &it.name, Some("ports"), msg);
            }
        }
        Ok(())
    }
}

/// What a workload declares instead of a port. None: it declares the port.
fn undeclared(ports: &Json, port: i64) -> Option<String> {
    let have: Vec<i64> = ports.as_array().into_iter().flatten().filter_map(|p| p["port"].as_i64()).collect();
    if have.contains(&port) {
        return None;
    }
    Some(if have.is_empty() { "it declares none".into() } else { format!("it declares {}", some(have.iter().map(i64::to_string).collect())) })
}

/// A list no longer than a refusal gives one.
fn some(mut all: Vec<String>) -> String {
    let more = all.len().saturating_sub(MAX_SAID);
    all.truncate(MAX_SAID);
    let list = all.join(", ");
    if more > 0 { format!("{list} and {more} more") } else { list }
}

/// The routes that a change leaves without what they had: those that the writer may read, and whether
/// there are others.
#[derive(Default)]
struct Lost {
    seen: Vec<String>,
    hidden: bool,
}

impl Lost {
    fn said(self) -> Option<String> {
        (self.hidden || !self.seen.is_empty()).then(|| those(self.seen, self.hidden))
    }
}

/// The routes that the writer may read, by name. That there are others is said, and not how many.
fn those(mut seen: Vec<String>, hidden: bool) -> String {
    seen.sort();
    match (seen.is_empty(), hidden) {
        (false, false) => some(seen),
        (false, true) => format!("{}, and what this token may not read", some(seen)),
        (true, _) => "what this token may not read".into(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn an_issuer_is_one_address_over_tls() {
        for good in ["https://id.example.com", "https://id.example.com/", "https://id.example.com:8443/realms/home"] {
            assert_eq!(not_an_issuer(good), None, "{good}");
        }
        for bad in [
            "", "id.example.com", "http://id.example.com", "https://", "https:///a", "https://ID.example.com", "https://a@id.example.com", "https://id.example.com/?a", "https://id.example.com/#a",
            "https://id.example.com/a b", "https://id.example.com\\@elsewhere.example", "https://192.0.2.1", "https://id.example.com:", "https://id.example.com:0", "https://id.example.com:99999",
        ] {
            assert!(not_an_issuer(bad).is_some(), "{bad}");
        }
    }

    #[test]
    fn a_name_has_one_spelling() {
        let long = |n: usize| format!("{}.example.com", "a".repeat(n));
        let most = |last: usize| format!("{0}.{0}.{0}.{1}", "a".repeat(63), "b".repeat(last));
        for good in ["a.b", "web.example.com", "xn--bcher-kva.example.com", "1.example.com", "a--b.c-d.e1", &long(63), &most(61)] {
            assert!(is_name(good), "{good}");
        }
        for bad in [
            "", "web", "Web.example.com", "web.example.com.", ".example.com", "a..b", "*.example.com", "a_b.example.com", "-a.example.com", "a-.example.com", "bücher.example.com",
            "web.example.com:443", " web.example.com", "192.0.2.1", "2001:db8::1", "[::1]", "10.1", "127.0.0.0x1", &long(64), &most(62),
        ] {
            assert!(!is_name(bad), "{bad}");
        }
    }
}
