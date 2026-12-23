//! What the gateway offers the public's clients, which this project does not write: ADR 0018's
//! exception. TLS 1.3 and 1.2, the library's own suites, and the hybrid that browsers have
//! first, then the common curves.

use crate::CryptoError;
use crate::tls::ServerStream;
use aws_lc_rs::digest;
use rustls::ServerConfig;
use rustls::crypto::CryptoProvider;
use rustls::crypto::aws_lc_rs::{default_provider, kx_group};
use rustls::pki_types::PrivatePkcs8KeyDer;
use rustls::server::{ClientHello, ResolvesServerCert};
use rustls::sign::CertifiedKey;
use std::fmt;
use std::io;
use std::sync::Arc;
use tokio::io::{AsyncRead, AsyncWrite};
use tokio_rustls::TlsAcceptor;

fn provider() -> CryptoProvider {
    let kx_groups = vec![kx_group::X25519MLKEM768, kx_group::X25519, kx_group::SECP256R1, kx_group::SECP384R1];
    CryptoProvider { kx_groups, ..default_provider() }
}

/// A certificate with its key, shown to belong together.
#[derive(Clone)]
pub struct RouteCertificate(Arc<CertifiedKey>);

impl RouteCertificate {
    /// `chain`: the certificate, then those that signed it, each as DER. `key`: PKCS #8 DER.
    pub fn new(chain: &[&[u8]], key: &[u8]) -> Result<RouteCertificate, CryptoError> {
        let chain = chain.iter().map(|c| c.to_vec().into()).collect();
        let key = PrivatePkcs8KeyDer::from(key.to_vec()).into();
        let both = CertifiedKey::from_der(chain, key, &provider()).map_err(|e| CryptoError::new("a route's certificate", e))?;
        Ok(RouteCertificate(Arc::new(both)))
    }
}

/// Asks the gateway which certificate a name has now, at each handshake.
struct ByName<F>(F);

impl<F> fmt::Debug for ByName<F> {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("ByName")
    }
}

impl<F: Fn(&str) -> Option<RouteCertificate> + Send + Sync> ResolvesServerCert for ByName<F> {
    fn resolve(&self, hello: ClientHello<'_>) -> Option<Arc<CertifiedKey>> {
        self.0(hello.server_name()?).map(|c| c.0)
    }
}

/// How a gateway is served.
#[derive(Clone)]
pub struct PublicTls(TlsAcceptor);

impl PublicTls {
    /// `certificate` answers for a name, in lowercase, as it is now; for `None`, or a client that
    /// names no host, the handshake is refused. `protocols` are the names (ALPN) served.
    pub fn new<F>(certificate: F, protocols: &[&[u8]]) -> Result<PublicTls, CryptoError>
    where
        F: Fn(&str) -> Option<RouteCertificate> + Send + Sync + 'static,
    {
        let mut config = ServerConfig::builder_with_provider(Arc::new(provider()))
            .with_protocol_versions(&[&rustls::version::TLS13, &rustls::version::TLS12])
            .map_err(|e| CryptoError::new("the gateway's TLS", e))?
            .with_no_client_auth()
            .with_cert_resolver(Arc::new(ByName(certificate)));
        config.alpn_protocols = protocols.iter().map(|p| p.to_vec()).collect();
        Ok(PublicTls(TlsAcceptor::from(Arc::new(config))))
    }

    /// Shakes hands. The caller bounds the time. The stream's `get_ref().1` says the name asked
    /// for and the protocol chosen.
    pub async fn accept<IO: AsyncRead + AsyncWrite + Unpin>(&self, io: IO) -> io::Result<ServerStream<IO>> {
        self.0.accept(io).await
    }
}

/// The answer to a WebSocket's `Sec-WebSocket-Key` (RFC 6455, 4.2.2). It shows that a server
/// read the request as a WebSocket's, and is the one use of SHA-1 here: it keeps no secret.
pub fn websocket_accept(key: &str) -> String {
    const BASE64: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut h = digest::Context::new(&digest::SHA1_FOR_LEGACY_USE_ONLY);
    h.update(key.as_bytes());
    h.update(b"258EAFA5-E914-47DA-95CA-C5AB0DC85B11");
    // 20 bytes, and one of zeros to make a last three: 28 letters, the last of them padding.
    let mut sum = h.finish().as_ref().to_vec();
    sum.push(0);
    let (threes, _) = sum.as_chunks::<3>();
    let bits = threes.iter().map(|[a, b, c]| u32::from_be_bytes([0, *a, *b, *c]));
    let mut out: String = bits.flat_map(|n| [18, 12, 6, 0].map(|by| char::from(BASE64[(n >> by & 63) as usize]))).collect();
    out.pop();
    out.push('=');
    out
}

#[cfg(test)]
mod tests {
    #[test]
    fn the_answer_is_the_one_in_rfc_6455() {
        assert_eq!(super::websocket_accept("dGhlIHNhbXBsZSBub25jZQ=="), "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=");
    }
}
