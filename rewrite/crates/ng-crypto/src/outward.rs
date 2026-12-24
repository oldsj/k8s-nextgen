//! TLS to the servers outside that this project does not run: ADR 0018's exception for them. A
//! certificate authority, a DNS provider and an identity provider speak what the public speaks, so
//! this end offers what the gateway offers the public's clients.

use crate::tls::common_provider;
use crate::{CryptoError, from_pem};
use rustls::pki_types::ServerName;
use rustls::{ClientConfig, RootCertStore};
use std::io;
use std::sync::Arc;
use tokio::io::{AsyncRead, AsyncWrite};
use tokio_rustls::TlsConnector;

/// The bytes of a connection to a server outside, decrypted.
pub type OutwardStream<IO> = tokio_rustls::client::TlsStream<IO>;

/// Whom a connection to a server outside trusts.
#[derive(Clone)]
pub struct OutwardTls(TlsConnector);

impl OutwardTls {
    /// `roots`: certificates as text, which are trusted and no others. None: this machine's own,
    /// read from its disk now.
    pub fn new(roots: Option<&str>) -> Result<OutwardTls, CryptoError> {
        let mut store = RootCertStore::empty();
        if let Some(text) = roots {
            for der in from_pem(text)? {
                store.add(der.into()).map_err(|e| CryptoError::new("a declared root certificate", e))?;
            }
        } else {
            // One that cannot be read is left out, as by every program here that reads them.
            store.add_parsable_certificates(rustls_native_certs::load_native_certs().certs);
        }
        if store.is_empty() {
            let whose = if roots.is_some() { "the text that is declared" } else { "this machine's own store" };
            return Err(CryptoError(format!("{whose} has no root certificate to trust")));
        }
        let config = ClientConfig::builder_with_provider(Arc::new(common_provider()))
            .with_protocol_versions(&[&rustls::version::TLS13, &rustls::version::TLS12])
            .map_err(|e| CryptoError::new("TLS to a server outside", e))?
            .with_root_certificates(store)
            .with_no_client_auth();
        Ok(OutwardTls(TlsConnector::from(Arc::new(config))))
    }

    /// Shakes hands with a server whose certificate has to be for `name`, a host or an address. The
    /// caller bounds the time.
    pub async fn connect<IO: AsyncRead + AsyncWrite + Unpin>(&self, name: &str, io: IO) -> io::Result<OutwardStream<IO>> {
        let name = ServerName::try_from(name.to_owned()).map_err(|e| io::Error::new(io::ErrorKind::InvalidInput, e))?;
        self.0.connect(name, io).await
    }
}
