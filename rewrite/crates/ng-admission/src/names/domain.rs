//! What a plan accepts of a domain (ADR 0025), and what it tells of the certificate that one gives.

use super::{Domains, Gateway, Names, Read, covering, is_name, not_a_name, of_put, signs_in_at, text, those, wrongs};
use crate::eval::Item;
use ng_kinds::codes;
use ng_model::Id;
use std::collections::BTreeMap;

pub(super) struct Domain {
    pub id: Id,
    pub object: String,
    pub domain: String,
    pub certificates: String,
}

impl Domain {
    pub fn read(id: Id, name: &str, read: &Read<'_>) -> Self {
        Self { id, object: name.to_owned(), domain: text(&read("domain")), certificates: text(&read("certificates")) }
    }

    /// What a plan tells of a route under a domain that the cluster gives no certificate. None: it
    /// gives one.
    pub fn without(&self, host: &str) -> Option<String> {
        (self.certificates != "cluster").then(|| format!("this release obtains no certificate for {}, so {host} is not served until one does: nothing is served without TLS", self.domain))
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
        Ok(())
    }
}
