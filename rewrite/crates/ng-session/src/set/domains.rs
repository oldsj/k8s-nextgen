//! The declared domains with the certificate that was issued for each, and which of these a name is
//! served with.

use super::Made;
use ng_control::{Look, Named, Seen, time_ms};
use ng_crypto::from_pem;
use ng_model::Id;
use serde_json::Value as Json;
use std::time::{SystemTime, UNIX_EPOCH};

pub(super) struct Domain {
    pub of: Seen,
    pub certificate: Option<Seen>,
}

pub(super) struct Domains(Vec<Domain>);

impl Domains {
    pub fn read(look: &Look<'_>, made: &mut Made) -> Result<Domains, String> {
        // A new one of either can change what a name is served with.
        made.waits.extend(["domain", "certificate"].map(|kind| Named { tenant: look.root, kind: kind.into(), name: String::new() }));
        let mut all = Vec::new();
        for of in look.within(look.root, "domain")? {
            let certificate = look.referring(of.id, "certificate", "domain")?.pop();
            all.push(Domain { of, certificate });
        }
        // Two certificates are for the name of a domain that lies one label below another. Which one it
        // is served with changes when one ends, with no change of these rows.
        let has = |name: &str| all.iter().any(|d: &Domain| d.of.text("domain") == name && d.certificate.as_ref().is_some_and(|c| !c.text("chain").is_empty()));
        let nested = |d: &Domain| d.of.text("domain").split_once('.').is_some_and(|(_, above)| has(above) && has(d.of.text("domain")));
        made.again |= all.iter().any(nested);
        Ok(Domains(all))
    }

    pub fn all(&self) -> &[Domain] {
        &self.0
    }

    /// The root of the cluster's own authority, as DER. None: no domain has its certificates from it.
    pub fn root(&self) -> Option<Vec<u8>> {
        let own = self.0.iter().find(|d| d.of.text("certificates") == "cluster")?;
        chain(own.certificate.as_ref()?).pop()
    }

    /// The certificate that a name is served with: that of the domain which covers it most closely
    /// among those that have one for it that has not ended. One that has is served only where there is
    /// no other.
    pub fn covering(&self, host: &str) -> Result<Id, String> {
        let under = |d: &&Domain| host.strip_suffix(d.of.text("domain")).is_some_and(|before| before.is_empty() || before.ends_with('.'));
        let long = |d: &&Domain| d.of.text("domain").len();
        let below = host.split_once('.').map(|(_, rest)| format!("*.{rest}"));
        let named = |c: &&Seen| c.value("names").as_array().into_iter().flatten().filter_map(Json::as_str).any(|n| n == host || Some(n) == below.as_deref());
        let certificate = |d: &&Domain| d.certificate.as_ref().filter(|c| !c.text("chain").is_empty()).filter(named).map(|c| c.id);
        let now = SystemTime::now().duration_since(UNIX_EPOCH).ok().and_then(|d| i64::try_from(d.as_millis()).ok()).unwrap_or(0);
        let valid = |d: &&Domain| d.certificate.as_ref().and_then(|c| time_ms(c.text("not_after"))).is_some_and(|ends| ends > now);
        if let Some(id) = self.0.iter().filter(under).filter(|d| certificate(d).is_some()).max_by_key(|d| (valid(d), long(d))).and_then(|d| certificate(&d)) {
            return Ok(id);
        }
        let d = self.0.iter().filter(under).max_by_key(long).ok_or("no declared domain covers it")?;
        Err(format!("no certificate is issued for {} yet", d.of.text("domain")))
    }
}

/// A certificate's chain, each as DER. One that is not read is none, and nothing is served with it.
pub(super) fn chain(certificate: &Seen) -> Vec<Vec<u8>> {
    from_pem(certificate.text("chain")).unwrap_or_default()
}
