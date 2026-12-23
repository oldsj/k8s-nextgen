//! The authority of the cluster's own domain (ADR 0025). Declared, not built (P0525).

use crate::{CryptoError, RootKey};
use std::convert::Infallible;

/// Signs the certificates of routes under the cluster's own domain. Its key is derived from the root
/// key under a label of its own and is never stored. One root key and one domain give one root, byte
/// for byte, so that a device that trusts it goes on doing so after a restore.
pub struct RouteAuthority(Infallible);

/// A certificate that was just issued. Its key is new, and is in no `Debug`.
pub struct Issued {
    /// The certificate, then those that signed it, each as DER.
    pub chain: Vec<Vec<u8>>,
    /// PKCS #8 DER.
    pub key: Vec<u8>,
}

impl RouteAuthority {
    /// Its root has a critical name constraint: this domain, in lowercase, and no address.
    pub fn new(_root: &RootKey, _domain: &str) -> Result<RouteAuthority, CryptoError> {
        Err(CryptoError::new("the cluster's authority for routes", "declared, not built (P0525)"))
    }

    /// Its certificate, as DER.
    pub fn root(&self) -> &[u8] {
        match self.0 {}
    }

    /// For these names, each the domain or below it. Both times are in milliseconds since 1970.
    pub fn issue(&self, _names: &[&str], _from_ms: i64, _until_ms: i64) -> Result<Issued, CryptoError> {
        match self.0 {}
    }
}
