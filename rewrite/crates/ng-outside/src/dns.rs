//! The servers that hold a domain's records, as the runtime asks them.

// What it will speak through, named here so that nothing but this file changes when it does.
use hickory_proto as _;
use ng_control::{System, unanswered};
use ng_crypto::RecordKey;
use ng_model::Id;
use ng_secrets::Secrets;
use serde_json::Value as Json;
use std::pin::Pin;
use std::sync::Arc;

#[expect(dead_code, reason = "declared, not built")]
pub(crate) struct Dns {
    /// Tells the records that this cluster wrote from everybody else's.
    pub key: Arc<RecordKey>,
    /// With the credential of the domain's DNS.
    pub secrets: Secrets,
}

impl System for Dns {
    fn name(&self) -> &'static str {
        "dns"
    }

    fn take(&self, _: Id, _: Json) -> Pin<Box<dyn Future<Output = Json> + Send + '_>> {
        Box::pin(async { unanswered("this release writes no DNS records") })
    }
}
