//! What a device needs to trust the cluster: `GET /v1/authority`. None of it is a secret.

use ng_apitypes::{Authority, Digest, Root};
use ng_control::Control;
use ng_crypto::{RouteAuthority, from_pem, pem, sha256};
use ng_model::Hash;

#[derive(Clone)]
pub struct Trust {
    control: Control,
    /// Of the authority that the API's own listener is checked against.
    pin: String,
}

impl Trust {
    pub fn new(control: Control, pin: String) -> Trust {
        Trust { control, pin }
    }

    /// The root is the one that the gateways serve: the last of the chain in the certificate of the
    /// cluster's own domain. None: that has no certificate yet, or there is no such domain.
    pub async fn authority(&self) -> Result<Authority, String> {
        let served = self.control.read(|look| {
            let domains = look.within(look.root, "domain")?;
            let Some(own) = domains.iter().find(|d| d.text("certificates") == "cluster") else { return Ok(None) };
            let row = look.referring(own.id, "certificate", "domain")?.pop();
            Ok(row.map(|row| (own.text("domain").to_owned(), row.text("chain").to_owned())))
        });
        let mut root = None;
        if let Some((name, chain)) = served.await? {
            let last = from_pem(&chain).map_err(|e| e.to_string())?.pop();
            root = last.map(|der| Root { pem: pem(&der), sha256: Digest(Hash(sha256(&der))), names: vec![name], not_after: RouteAuthority::ends_ms() });
        }
        Ok(Authority { pin: self.pin.clone(), root })
    }
}
