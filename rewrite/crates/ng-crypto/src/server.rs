//! The control plane's end of every connection to it.

use crate::CryptoError;
use crate::authority::Authority;
use crate::tls::{Exporter, ServerStream, exporter, provider};
use rustls::ServerConfig;
use rustls::server::NoServerSessionStorage;
use std::io;
use std::sync::Arc;
use tokio::io::{AsyncRead, AsyncWrite};
use tokio_rustls::TlsAcceptor;

/// A connection that has shaken hands.
pub struct Accepted<IO> {
    /// The protocol (ALPN) both ends chose. None: the client named none.
    pub protocol: Option<Vec<u8>>,
    /// What a proof on this connection is bound to.
    pub exporter: Exporter,
    pub stream: ServerStream<IO>,
}

/// How a control plane is served: with a certificate of its authority, to any client, which
/// proves itself inside.
#[derive(Clone)]
pub struct ServerTls(TlsAcceptor);

impl ServerTls {
    /// `protocols` are the names (ALPN) served. A client that offers only others is refused.
    pub fn new(authority: Arc<Authority>, protocols: &[&[u8]]) -> Result<ServerTls, CryptoError> {
        let mut config = ServerConfig::builder_with_provider(provider())
            .with_protocol_versions(&[&rustls::version::TLS13])
            .map_err(|e| CryptoError::new("the control plane's TLS", e))?
            .with_no_client_auth()
            .with_cert_resolver(authority);
        config.alpn_protocols = protocols.iter().map(|p| p.to_vec()).collect();
        // No resumption: every connection is a whole handshake, so its keys never rest on an
        // earlier one's, and no ticket is there to be stolen.
        config.session_storage = Arc::new(NoServerSessionStorage {});
        config.send_tls13_tickets = 0;
        Ok(ServerTls(TlsAcceptor::from(Arc::new(config))))
    }

    /// Shakes hands. The caller bounds the time: a peer may say nothing.
    pub async fn accept<IO: AsyncRead + AsyncWrite + Unpin>(&self, io: IO) -> io::Result<Accepted<IO>> {
        let stream = self.0.accept(io).await?;
        let connection = stream.get_ref().1;
        let protocol = connection.alpn_protocol().map(<[u8]>::to_vec);
        let exporter = exporter(connection).map_err(io::Error::other)?;
        Ok(Accepted { protocol, exporter, stream })
    }
}
