//! The one offer of every internal endpoint (ADR 0018), for both ends.

use crate::CryptoError;
use rustls::SignatureScheme;
use rustls::crypto::aws_lc_rs::{cipher_suite, default_provider, kx_group};
use rustls::crypto::{CryptoProvider, WebPkiSupportedAlgorithms};
use std::sync::Arc;

/// What a connection's two ends have and no other connection does: RFC 9266's `tls-exporter`.
pub type Exporter = [u8; 32];

/// The name every control plane's certificate has, whatever address it is reached at. `invalid`
/// is reserved (RFC 6761), so no one else can have the name.
pub const SERVER_NAME: &str = "control-plane.nextgen.invalid";

/// A connection's bytes, decrypted.
#[cfg(any(feature = "server", feature = "public"))]
pub type ServerStream<IO> = tokio_rustls::server::TlsStream<IO>;

/// The only way a certificate, or a server in its handshake, may be signed.
pub(crate) static SIGNED_WITH: WebPkiSupportedAlgorithms = WebPkiSupportedAlgorithms {
    all: &[webpki::aws_lc_rs::ECDSA_P384_SHA384],
    mapping: &[(SignatureScheme::ECDSA_NISTP384_SHA384, &[webpki::aws_lc_rs::ECDSA_P384_SHA384])],
};

/// One key exchange, one suite, one signature. The lists are written here whole and not taken
/// from the library's defaults, which do not hold this group.
pub(crate) fn provider() -> Arc<CryptoProvider> {
    Arc::new(CryptoProvider {
        kx_groups: vec![kx_group::SECP384R1MLKEM1024],
        cipher_suites: vec![cipher_suite::TLS13_AES_256_GCM_SHA384],
        signature_verification_algorithms: SIGNED_WITH,
        ..default_provider()
    })
}

/// For the other ends that this project does not write (ADR 0018's exceptions): the library's own
/// suites, and the hybrid that browsers have first, then the common curves.
#[cfg(any(feature = "public", feature = "outward"))]
pub(crate) fn common_provider() -> CryptoProvider {
    let kx_groups = vec![kx_group::X25519MLKEM768, kx_group::X25519, kx_group::SECP256R1, kx_group::SECP384R1];
    CryptoProvider { kx_groups, ..default_provider() }
}

/// RFC 9266: this label, no context, 32 bytes.
pub(crate) fn exporter<D>(connection: &rustls::ConnectionCommon<D>) -> Result<Exporter, CryptoError> {
    connection
        .export_keying_material([0; 32], b"EXPORTER-Channel-Binding", None)
        .map_err(|e| CryptoError::new("the connection's exporter", e))
}
