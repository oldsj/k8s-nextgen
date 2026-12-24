//! What a plan accepts of a domain (ADR 0025), and what it tells of the certificate that one gives.

use super::{Domains, Gateway, Names, Read, changes, covering, is_name, not_a_name, of_put, of_row, signs_in_at, some, text, those, wrongs};
use crate::eval::Item;
use ng_kinds::codes;
use ng_model::{Id, Page, State};
use std::collections::{BTreeMap, BTreeSet};

pub(super) struct Domain {
    pub id: Id,
    pub object: String,
    pub domain: String,
    pub certificates: String,
    records: String,
    dns_server: String,
    dns_key_name: String,
    /// The method and the credential of the half for certificates, and of the one for records.
    halves: [(String, String); 2],
}

impl Domain {
    pub fn read(id: Id, name: &str, read: &Read<'_>) -> Self {
        let of = |field: &str| text(&read(field));
        // What a half does not name itself, both share.
        let or = |own: &str, shared: &str| Some(of(own)).filter(|v| !v.is_empty()).unwrap_or_else(|| of(shared));
        Self {
            id,
            object: name.to_owned(),
            domain: of("domain"),
            certificates: of("certificates"),
            records: of("records"),
            dns_server: of("dns_server"),
            dns_key_name: of("dns_key_name"),
            halves: [(or("certificates_dns", "dns"), or("certificates_credential", "credential")), (or("records_dns", "dns"), or("records_credential", "credential"))],
        }
    }

    /// What a plan tells of a route under a domain whose certificate is not the cluster's own to
    /// issue. None: it is.
    pub fn without(&self, host: &str) -> Option<String> {
        if self.certificates == "cluster" {
            return None;
        }
        let record = if self.records == "dns" { "the cluster writes its DNS record".to_owned() } else { format!("the cluster writes no DNS record under {}, so your own DNS has to lead {host} to the gateway", self.domain) };
        Some(format!("its certificate is the one of {} and *.{0}, from an authority outside, renewed by itself. Until that is issued, seconds or minutes after the domain is applied, {host} is not served: nothing is without TLS. {record}", self.domain))
    }
}

impl Names<'_, '_> {
    pub(super) fn domain(&mut self, it: &Item, all: &[Domain]) {
        let Some(d) = all.iter().find(|d| d.id == it.id) else { return };
        if !is_name(&d.domain) {
            self.refuse(codes::RANGE, "domain", &d.object, Some("domain"), not_a_name(&d.domain));
            return;
        }
        if let Some(other) = all.iter().find(|o| o.id != d.id && o.domain == d.domain) {
            self.refuse("R0406", "domain", &d.object, Some("domain"), format!("{} is already declared by domain {}: a domain is declared once, so change that one", d.domain, other.object));
        }
        let halves = [("certificates", d.certificates == "dns-challenge"), ("records", d.records == "dns")].into_iter().zip(&d.halves).filter(|((_, used), _)| *used);
        let mut updates = false;
        for ((half, _), (method, credential)) in halves {
            for (missing, _) in [("DNS method", method), ("credential", credential)].into_iter().filter(|(_, is)| is.is_empty()) {
                self.refuse("R0404", "domain", &d.object, Some(half), format!("{half} needs a DNS method and a credential, and has no {missing}: set dns and credential, which both halves share, or {half}_dns and {half}_credential"));
            }
            updates |= method == "rfc2136";
        }
        for (missing, _) in [("dns_server", &d.dns_server), ("dns_key_name", &d.dns_key_name)].into_iter().filter(|(_, is)| updates && is.is_empty()) {
            self.refuse("R0405", "domain", &d.object, Some(missing), format!("dns rfc2136 needs dns_server (the primary's host:port) and dns_key_name (the TSIG key's name); {missing} is empty"));
        }
        if d.certificates != "cluster" {
            return;
        }
        if !d.domain.ends_with(".internal") {
            let msg = format!("{} is not under .internal, which is kept for private use: the cluster's authority vouches for no name that public DNS could hold, so use one such as home.internal", d.domain);
            self.refuse(codes::RANGE, "domain", &d.object, Some("certificates"), msg);
        }
        if let Some(other) = all.iter().find(|o| o.id != d.id && o.certificates == "cluster") {
            let msg = format!("domain {} ({}) has certificates: cluster already, and a cluster has one domain of its own", other.object, other.domain);
            self.refuse(codes::RANGE, "domain", &d.object, Some("certificates"), msg);
        }
    }

    /// The routes and sign-in hosts that a change of the domains leaves without what they had.
    pub(super) fn domains_left(&mut self, before: &Domains<'_>, after: &Domains<'_>, gateways: &[Gateway]) -> Result<(), String> {
        let mut lost: BTreeMap<Id, (Vec<String>, bool)> = BTreeMap::new();
        // The domain that covered the host, or the new one that covers it instead.
        let to_blame = |host: &str| [covering(before, host), covering(after, host)].into_iter().flatten().map(|d| d.id).find(|id| self.changed.contains(id));
        for (_, r) in self.ledger.routes.all.iter().filter(|(id, _)| !self.changed.contains(id)) {
            let in_root = r.tenant == self.c.root;
            let stands = |domains: &Domains<'_>| wrongs(domains, &r.host, &r.certificate, in_root).is_empty();
            if !stands(before) || stands(after) {
                continue;
            }
            let Some(d) = to_blame(&r.host) else { continue };
            let (seen, hidden) = lost.entry(d).or_default();
            if self.sees(r.tenant) {
                seen.push(format!("route {} of tenant {} ({})", r.name, self.c.tenant_path(r.tenant)?, r.host));
            } else {
                *hidden = true;
            }
        }
        for g in gateways.iter().filter(|g| !self.changed.contains(&g.id)) {
            if signs_in_at(before, &g.sign_in_host)
                && !signs_in_at(after, &g.sign_in_host)
                && let Some(d) = to_blame(&g.sign_in_host)
            {
                lost.entry(d).or_default().0.push(format!("the sign-in host of gateway {} ({})", g.name, g.sign_in_host));
            }
        }
        for (id, (seen, hidden)) in lost {
            let Some(it) = self.items.iter().find(|it| it.id == id) else { continue };
            let what = those(seen, hidden);
            if of_put(it).is_some() {
                self.refuse("R0408", "domain", &it.name, None, format!("this change leaves {what} with no certificate: change or delete that first"));
            } else {
                self.refuse("R0407", "domain", &it.name, None, format!("no other declared domain gives a certificate to {what}: delete that first, or declare a domain that covers it"));
            }
        }
        self.would_wait(before, after, gateways)?;
        self.records_left()
    }

    /// Refuses a change that takes from a host the certificate that it is served with, while the
    /// domain that covers it then has none yet (R0409).
    fn would_wait(&mut self, before: &Domains<'_>, after: &Domains<'_>, gateways: &[Gateway]) -> Result<(), String> {
        let mut issued = BTreeSet::new();
        for d in before.values() {
            if !self.written_for(d.id, "certificate", |read| !text(&read("chain")).is_empty() && read("names")[0] == d.domain.as_str())?.is_empty() {
                issued.insert(d.id);
            }
        }
        // A certificate is for its domain and the hosts one label below, so no more than two are for a host.
        let served_by = |domains: &Domains<'_>, host: &str| {
            let above = host.split_once('.').map(|(_, rest)| rest);
            let has = |d: &&Domain| issued.contains(&d.id) && d.certificates != "none" && before.get(d.domain.as_str()).is_some_and(|was| was.id == d.id);
            [Some(host), above].into_iter().flatten().filter_map(|name| domains.get(name).copied()).find(has).map(|d| d.id)
        };
        // The changed domain, and the one that covers the host then. A host that none covers is told of
        // already.
        let waits = |host: &str| served_by(before, host).filter(|_| served_by(after, host).is_none()).zip(covering(after, host).filter(|d| d.certificates != "none"));
        let mut found: BTreeMap<Id, (&Domain, Vec<String>, bool)> = BTreeMap::new();
        for (_, r) in self.ledger.routes.all.iter().filter(|(id, _)| !self.changed.contains(id)) {
            let Some((id, other)) = waits(&r.host) else { continue };
            let (_, seen, hidden) = found.entry(id).or_insert((other, Vec::new(), false));
            if self.sees(r.tenant) {
                seen.push(format!("route {} of tenant {} ({})", r.name, self.c.tenant_path(r.tenant)?, r.host));
            } else {
                *hidden = true;
            }
        }
        for g in gateways.iter().filter(|g| !self.changed.contains(&g.id)) {
            if let Some((id, other)) = waits(&g.sign_in_host) {
                found.entry(id).or_insert((other, Vec::new(), false)).1.push(format!("the sign-in host of gateway {} ({})", g.name, g.sign_in_host));
            }
        }
        for (id, (other, seen, hidden)) in found {
            let Some(it) = self.items.iter().find(|it| it.id == id) else { continue };
            let msg = format!("{} would move to domain {}'s certificate, which is not issued, and would not be served until it is: declare domain {1} first and wait until nextgen get certificate shows its certificate, then change or delete this one", those(seen, hidden), other.object);
            self.refuse("R0409", "domain", &it.name, None, msg);
        }
        Ok(())
    }

    /// Refuses to delete a domain whose DNS records are written, or to take away what they are changed
    /// with: nothing would remove them later, or know that they were the cluster's.
    fn records_left(&mut self) -> Result<(), String> {
        let c = self.c;
        let domains = c.kind_row(c.root, "domain")?.map(|k| k.id);
        for it in self.items.iter().filter(|it| Some(it.krow.id) == domains && changes(it)) {
            let left = of_put(it).map(|read| Domain::read(it.id, &it.name, &read));
            let gone = match &left {
                None => "once it is gone",
                // With `records: dns`, R0404 says what is missing.
                Some(d) if d.records == "dns" => continue,
                Some(Domain { halves: [_, (method, _)], .. }) if method.is_empty() => "without the DNS method",
                Some(Domain { halves: [_, (_, credential)], .. }) if credential.is_empty() => "without the credential",
                Some(_) => continue,
            };
            let records = self.written_for(it.id, "dns_record", |_| true)?;
            if !records.is_empty() {
                let msg = format!("the cluster's DNS records {} are in its zone, and nothing would remove them {gone}: apply it with records: none and with its DNS method and credential as they are, and make this change when nextgen list dns_record shows none of it", some(records));
                self.refuse("P0410", "domain", &it.name, None, msg);
            }
        }
        Ok(())
    }

    /// The names of the live rows of a kind that a controller wrote about a domain, of those that hold.
    fn written_for(&self, domain: Id, kind: &str, holds: impl Fn(&Read<'_>) -> bool) -> Result<Vec<String>, String> {
        let c = self.c;
        let Some(kind) = c.kind_row(c.root, kind)? else { return Ok(Vec::new()) };
        let (mut out, mut after) = (Vec::new(), None);
        loop {
            let page = c.reader().about(domain, Page { after, limit: 0 }).map_err(|e| format!("the store's read failed: {e:?}"))?;
            for row in page.items.iter().filter(|r| r.kind == kind.id && r.state == State::Live) {
                let def = c.kind_of(row)?.1;
                if holds(&of_row(&def, row)) {
                    out.push(row.name.clone());
                }
            }
            after = page.next;
            if after.is_none() {
                return Ok(out);
            }
        }
    }
}
