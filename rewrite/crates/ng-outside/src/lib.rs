//! Steps with systems outside the cluster: ACME, DNS records, identity providers and sign-in, each
//! a step record that is safe to repeat (ADR 0030). Built of them: the cluster's own authority,
//! which signs for its own domain, the orders at an authority outside, the DNS records of routes,
//! what `sign-in` says of gateways and routes, and the one client that everything outside is asked
//! with.
#![forbid(unsafe_code)]

mod acme;
mod authority;
mod certificates;
mod cloudflare;
mod cluster;
mod dns;
mod https;
mod orders;
mod own;
mod provider;
mod records;
mod rfc2136;
mod sign_in;

pub use authority::Trust;
pub use https::{Client, Failed};
pub use provider::Providers;

use ng_control::{Controller, System};
use ng_crypto::{CryptoError, RecordKey, RootKey, RouteKey};
use ng_secrets::Secrets;
use std::sync::Arc;

/// What the systems here need of the root key.
pub struct Keys {
    routes: RouteKey,
    records: RecordKey,
}

impl Keys {
    pub fn new(root: &RootKey) -> Result<Keys, CryptoError> {
        Ok(Keys { routes: RouteKey::new(root)?, records: RecordKey::new(root)? })
    }
}

/// The systems that this crate speaks with. Each reads its credential from `secrets`, and no step
/// holds one.
pub fn systems(secrets: &Secrets, keys: Keys) -> Vec<Arc<dyn System>> {
    vec![
        Arc::new(cluster::Cluster { key: Arc::new(keys.routes), secrets: secrets.clone() }),
        Arc::new(acme::Acme { secrets: secrets.clone() }),
        Arc::new(dns::Dns::new(keys.records, secrets.clone())),
        Arc::new(provider::Description),
    ]
}

/// The controllers this crate holds.
pub fn controllers() -> Vec<Box<dyn Controller>> {
    vec![Box::new(certificates::Certificates), Box::new(records::Records), Box::new(sign_in::SignIn)]
}
