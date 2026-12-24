//! An authority outside that issues certificates by ACME (RFC 8555), as the runtime asks it.

// What it will speak through, named here so that nothing but this file changes when it does.
use instant_acme as _;
use ng_control::{System, unanswered};
use ng_model::Id;
use ng_secrets::Secrets;
use serde_json::Value as Json;
use std::pin::Pin;

#[expect(dead_code, reason = "declared, not built")]
pub(crate) struct Acme {
    /// With the account's key, the certificate's, and the credential of the domain's DNS.
    pub secrets: Secrets,
}

impl System for Acme {
    fn name(&self) -> &'static str {
        "acme"
    }

    fn take(&self, _: Id, _: Json) -> Pin<Box<dyn Future<Output = Json> + Send + '_>> {
        Box::pin(async { unanswered("this release obtains no certificate by ACME") })
    }
}
