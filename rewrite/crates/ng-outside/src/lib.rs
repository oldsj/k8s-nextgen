//! Steps with systems outside the cluster: ACME, DNS records, identity providers and sign-in, each
//! a step record that is safe to repeat (ADR 0030). Built of them: the cluster's own authority,
//! which signs for its own domain, and what `sign-in` says of gateways and routes.
#![forbid(unsafe_code)]

mod authority;
mod certificates;
mod cluster;
mod own;
mod sign_in;

pub use authority::Trust;

use ng_control::{Control, Controller, System};
use ng_crypto::RouteKey;
use ng_nodeproto::v1::{Exchange, Exchanged, Fault};
use ng_secrets::Secrets;
use std::sync::Arc;

/// The systems that this crate speaks with. Each reads its credential from `secrets`, and no step
/// holds one.
pub fn systems(secrets: &Secrets, key: RouteKey) -> Vec<Arc<dyn System>> {
    vec![Arc::new(cluster::Cluster { key: Arc::new(key), secrets: secrets.clone() })]
}

/// The controllers this crate holds.
pub fn controllers() -> Vec<Box<dyn Controller>> {
    vec![Box::new(certificates::Certificates), Box::new(sign_in::SignIn)]
}

/// Exchanges what a browser brought back from an identity provider for who its person is.
#[expect(dead_code, reason = "declared, not built")]
pub struct Providers {
    control: Control,
    secrets: Secrets,
}

impl Providers {
    pub fn new(control: Control, secrets: Secrets) -> Providers {
        Providers { control, secrets }
    }

    /// Whoever calls it has judged that the node may ask for this gateway.
    pub async fn exchange(&self, _ask: Exchange) -> Exchanged {
        Exchanged::No(Fault::not_built())
    }
}
