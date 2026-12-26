//! The cryptography of the platform, by the baseline of ADR 0018, and the only crate that names
//! the libraries that do it.
//!
//! - [`Pin`]: how a file names an authority. [`ClientTls`] and [`ClientStream`]: the end that
//!   checks it, blocking, for programs with no async runtime.
//! - [`NodeKey`]: the key a node proves itself with, and [`node_signed`], the check.
//! - [`sha256`], [`Sha256`], [`hmac_sha384`], [`random`].
//! - [`released`]: whether a bundle is one of ours.
//! - Feature `server`: `RootKey`, the cluster's one stored secret; `SealKey`, which seals the values
//!   of secrets under a key derived from it; `Authority`, which signs the control plane's
//!   certificate with another; `RouteAuthority`, which signs those of the cluster's own domain;
//!   `certificate_request`, for a key of ours that another authority signs for; `RecordKey`, by
//!   which the cluster knows the DNS records it wrote; `ServerTls`, the end that accepts.
//! - Feature `outward`: `OutwardTls`, the end that connects to a server outside.
//! - Feature `public`: `PublicTls`, the gateway's offer to the public's clients, and
//!   `websocket_accept`.
//!
//! Between our own programs there is one offer: TLS 1.3, `SecP384r1MLKEM1024`,
//! `TLS_AES_256_GCM_SHA384`, and a P-384 key that signs with SHA-384. `scripts/tls.sh` tries
//! the others from outside.
#![forbid(unsafe_code)]

#[cfg(any(test, feature = "server"))]
mod authority;
mod client;
mod keys;
#[cfg(feature = "outward")]
mod outward;
#[cfg(any(test, feature = "server", feature = "public", feature = "outward"))]
mod pem;
mod pin;
mod release;
#[cfg(feature = "public")]
mod public;
#[cfg(any(test, feature = "server"))]
mod root;
#[cfg(any(test, feature = "server"))]
mod route;
#[cfg(feature = "server")]
mod server;
mod tls;

#[cfg(feature = "server")]
pub use authority::Authority;
pub use client::{ClientStream, ClientTls, ConnectError};
pub use keys::{NodeKey, Sha256, hmac_sha384, hmac_sha384_holds, node_signed, random, sha256, signing_key};
#[cfg(feature = "outward")]
pub use outward::{OutwardStream, OutwardTls};
#[cfg(any(feature = "server", feature = "public", feature = "outward"))]
pub use pem::{base64, from_pem, pem};
pub use pin::{Pin, Pins};
pub use release::released;
#[cfg(feature = "public")]
pub use public::{PublicTls, RouteCertificate, websocket_accept};
#[cfg(feature = "server")]
pub use root::{JoinKey, RecordKey, Repository, RootKey, SealKey};
#[cfg(feature = "server")]
pub use route::{Issued, RouteAuthority, RouteKey, certificate_request, public_half};
#[cfg(feature = "server")]
pub use server::{Accepted, ServerTls};
#[cfg(any(feature = "server", feature = "public"))]
pub use tls::ServerStream;
pub use tls::{Exporter, SERVER_NAME};

/// What could not be done, in words for a person. No secret is in it.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct CryptoError(String);

impl CryptoError {
    fn new(what: &str, e: impl std::fmt::Display) -> CryptoError {
        CryptoError(format!("{what}: {e}"))
    }
}

impl std::fmt::Display for CryptoError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(&self.0)
    }
}

impl std::error::Error for CryptoError {}
