//! An identity provider: what it says of itself, as the runtime asks for it, and the exchange of
//! what a browser brought back from it.

// What will check a provider's tokens, named here so that nothing but this file changes when it does.
use jsonwebtoken as _;
use ng_control::{Control, System, unanswered};
use ng_model::Id;
use ng_nodeproto::v1::{Exchange, Exchanged, Fault};
use ng_secrets::Secrets;
use serde_json::Value as Json;
use std::pin::Pin;

/// What a provider says of itself: its addresses, its keys, and what it offers.
pub(crate) struct Description;

impl System for Description {
    fn name(&self) -> &'static str {
        "provider"
    }

    fn take(&self, _: Id, _: Json) -> Pin<Box<dyn Future<Output = Json> + Send + '_>> {
        Box::pin(async { unanswered("this release reads no identity provider") })
    }
}

/// Exchanges what a browser brought back from an identity provider for a sign-in of its person.
#[derive(Clone)]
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
