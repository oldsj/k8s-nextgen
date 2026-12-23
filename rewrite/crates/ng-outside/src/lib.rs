//! Steps with systems outside the cluster: ACME, DNS records, identity providers and sign-in, each
//! a step record that is safe to repeat (ADR 0030). Declared, not built (P0525).
#![forbid(unsafe_code)]

use ng_control::{Control, Controller, System};
use ng_nodeproto::v1::{Exchange, Exchanged, Fault};
use ng_secrets::Secrets;
use std::sync::Arc;

/// The systems that this crate speaks with: a certificate authority, DNS hosts, identity providers.
/// Each reads its credential from `secrets`, and no step holds one. None is built.
pub fn systems(_secrets: &Secrets) -> Vec<Arc<dyn System>> {
    Vec::new()
}

/// The controllers this crate holds. None is built.
pub fn controllers() -> Vec<Box<dyn Controller>> {
    Vec::new()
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
