//! The end that connects to a control plane. Blocking, over a socket the caller opened and may
//! watch with `poll`, so that the agent needs no async runtime.

use crate::CryptoError;
use crate::pin::{Pin, Pins};
use crate::tls::{Exporter, SERVER_NAME, SIGNED_WITH, exporter, provider};
use rustls::client::Resumption;
use rustls::client::danger::{HandshakeSignatureValid, ServerCertVerified, ServerCertVerifier};
use rustls::crypto::verify_tls13_signature;
use rustls::pki_types::{CertificateDer, ServerName, UnixTime};
use rustls::{CertificateError, ClientConfig, ClientConnection, DigitallySignedStruct, OtherError, SignatureScheme};
use std::fmt;
use std::io::{self, ErrorKind, Read, Write};
use std::net::TcpStream;
use std::sync::Arc;
use webpki::{EndEntityCert, KeyUsage, anchor_from_trusted_cert, spki_for_anchor};

/// Trusts a certificate that a pinned authority signed for a control plane, and no other.
#[derive(Debug)]
struct Pinned(Pins);

/// The server's authority is another one.
#[derive(Debug)]
struct NotPinned(Pin);

impl fmt::Display for NotPinned {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "the server's authority is {}", self.0)
    }
}

impl std::error::Error for NotPinned {}

fn refused(e: webpki::Error) -> rustls::Error {
    CertificateError::Other(OtherError(Arc::new(e))).into()
}

impl ServerCertVerifier for Pinned {
    fn verify_server_cert(
        &self,
        end_entity: &CertificateDer<'_>,
        others: &[CertificateDer<'_>],
        name: &ServerName<'_>,
        _ocsp: &[u8],
        now: UnixTime,
    ) -> Result<ServerCertVerified, rustls::Error> {
        // The control plane sends its certificate and its authority's, and nothing between.
        let [authority] = others else {
            return Err(CertificateError::BadEncoding.into());
        };
        let anchor = anchor_from_trusted_cert(authority).map_err(refused)?;
        let pin = Pin::of(&spki_for_anchor(&anchor));
        if !self.0.hold(pin) {
            return Err(CertificateError::Other(OtherError(Arc::new(NotPinned(pin)))).into());
        }
        let leaf = EndEntityCert::try_from(end_entity).map_err(refused)?;
        leaf.verify_for_usage(SIGNED_WITH.all, &[anchor], &[], now, KeyUsage::server_auth(), None, None).map_err(refused)?;
        leaf.verify_is_valid_for_subject_name(name).map_err(refused)?;
        Ok(ServerCertVerified::assertion())
    }

    fn verify_tls12_signature(
        &self,
        _: &[u8],
        _: &CertificateDer<'_>,
        _: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, rustls::Error> {
        // Never asked: only TLS 1.3 is offered.
        Err(rustls::Error::General("TLS 1.2".to_owned()))
    }

    fn verify_tls13_signature(
        &self,
        message: &[u8],
        certificate: &CertificateDer<'_>,
        signed: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, rustls::Error> {
        verify_tls13_signature(message, certificate, signed, &SIGNED_WITH)
    }

    fn supported_verify_schemes(&self) -> Vec<SignatureScheme> {
        SIGNED_WITH.supported_schemes()
    }
}

/// How a client reaches the control planes of one cluster.
#[derive(Clone)]
pub struct ClientTls(Arc<ClientConfig>);

impl ClientTls {
    /// Trusts `pins`, and asks for the one protocol (ALPN) named.
    pub fn new(pins: Pins, protocol: &[u8]) -> Result<ClientTls, CryptoError> {
        let mut config = ClientConfig::builder_with_provider(provider())
            .with_protocol_versions(&[&rustls::version::TLS13])
            .map_err(|e| CryptoError::new("the client's TLS", e))?
            .dangerous()
            .with_custom_certificate_verifier(Arc::new(Pinned(pins)))
            .with_no_client_auth();
        config.alpn_protocols = vec![protocol.to_vec()];
        // Every connection proves its key exchange and its server anew.
        config.resumption = Resumption::disabled();
        Ok(ClientTls(Arc::new(config)))
    }
}

/// Why there is no connection.
#[derive(Debug)]
pub enum ConnectError {
    /// The socket failed, or did not answer in the time its owner set on it.
    Io(io::Error),
    /// The server is of another cluster, or not one of ours: its authority has this pin.
    NotPinned(Pin),
    /// The two ends found nothing both speak, or what the server showed does not hold.
    Tls(String),
}

impl fmt::Display for ConnectError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            ConnectError::Io(e) => write!(f, "{e}"),
            ConnectError::NotPinned(pin) => write!(f, "the server's authority is not the one expected; it is {pin}"),
            ConnectError::Tls(e) => write!(f, "TLS: {e}"),
        }
    }
}

impl std::error::Error for ConnectError {}

impl From<io::Error> for ConnectError {
    fn from(e: io::Error) -> ConnectError {
        let Some(tls) = e.get_ref().and_then(|e| e.downcast_ref::<rustls::Error>()) else {
            return ConnectError::Io(e);
        };
        if let rustls::Error::InvalidCertificate(CertificateError::Other(OtherError(other))) = tls
            && let Some(NotPinned(pin)) = other.downcast_ref()
        {
            return ConnectError::NotPinned(*pin);
        }
        ConnectError::Tls(tls.to_string())
    }
}

/// A connection to a control plane whose certificate held.
///
/// On a socket set to not block, a call that cannot go on answers `WouldBlock`, and:
///
/// - bytes may be here already though `poll` says nothing is on the socket: read until
///   `WouldBlock` before waiting;
/// - bytes that `write` took may still wait for the socket: while [`ClientStream::wants_write`],
///   wait for room too and call `flush`.
pub struct ClientStream {
    tls: ClientConnection,
    socket: TcpStream,
}

impl ClientStream {
    /// Shakes hands on a connected socket, which must block; its time limits are the caller's.
    pub fn connect(mut socket: TcpStream, tls: &ClientTls) -> Result<ClientStream, ConnectError> {
        let bad = |e: &dyn fmt::Display| ConnectError::Tls(e.to_string());
        let name = ServerName::try_from(SERVER_NAME).map_err(|e| bad(&e))?;
        let mut connection = ClientConnection::new(Arc::clone(&tls.0), name).map_err(|e| bad(&e))?;
        while connection.is_handshaking() {
            connection.complete_io(&mut socket)?;
        }
        if connection.alpn_protocol().is_none() {
            return Err(ConnectError::Tls("the server chose no protocol".to_owned()));
        }
        Ok(ClientStream { tls: connection, socket })
    }

    /// What binds a proof to this connection.
    pub fn exporter(&self) -> Result<Exporter, CryptoError> {
        exporter(&self.tls)
    }

    /// The socket, to watch it and to set whether it blocks.
    pub fn socket(&self) -> &TcpStream {
        &self.socket
    }

    /// Whether written bytes wait for room on the socket.
    pub fn wants_write(&self) -> bool {
        self.tls.wants_write()
    }
}

impl Read for ClientStream {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        loop {
            match self.tls.reader().read(buf) {
                Err(e) if e.kind() == ErrorKind::WouldBlock => {}
                done => return done,
            }
            // Nothing decrypted is here. An end without TLS's goodbye is then an error above.
            self.tls.read_tls(&mut self.socket)?;
            self.tls.process_new_packets().map_err(|e| io::Error::new(ErrorKind::InvalidData, e))?;
        }
    }
}

impl Write for ClientStream {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        // Room first: the library holds a bounded number of bytes the socket has not taken.
        let sent = self.flush();
        match self.tls.writer().write(buf)? {
            0 if !buf.is_empty() => {
                sent?;
                Err(ErrorKind::WouldBlock.into())
            }
            n => match self.flush() {
                Err(e) if e.kind() != ErrorKind::WouldBlock => Err(e),
                Ok(()) | Err(_) => Ok(n),
            },
        }
    }

    /// Gives the socket everything written so far.
    fn flush(&mut self) -> io::Result<()> {
        while self.tls.wants_write() {
            if self.tls.write_tls(&mut self.socket)? == 0 {
                return Err(ErrorKind::WriteZero.into());
            }
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::authority::tests::{authority, chain_for};
    use rcgen::{ExtendedKeyUsagePurpose, SanType};
    use std::time::Duration;

    fn check(pins: &Pins, chain: &[CertificateDer<'_>], now: UnixTime) -> Result<(), String> {
        let name = ServerName::try_from(SERVER_NAME).expect("a name");
        let answer = Pinned(pins.clone()).verify_server_cert(&chain[0], &chain[1..], &name, &[], now);
        answer.map(|_| ()).map_err(|e| format!("{e:?}"))
    }

    /// What the pin lets in, one difference at a time.
    #[test]
    fn only_the_control_plane_of_the_pinned_authority() {
        let pins = Pins::from(authority("07").pin());
        let name = |s: &str| SanType::DnsName(s.try_into().expect("a name"));
        let server = ExtendedKeyUsagePurpose::ServerAuth;
        let ours = chain_for("07", name(SERVER_NAME), server.clone());
        let now = UnixTime::now();
        assert_eq!(check(&pins, &ours, now), Ok(()));
        let both = Pins::new(vec![authority("08").pin(), authority("07").pin()]).expect("two pins");
        assert_eq!(check(&both, &ours, now), Ok(()));

        let refused = |chain: &[CertificateDer<'_>], now, why: &str| {
            let e = check(&pins, chain, now).expect_err(why);
            assert!(e.contains(why), "{why}: {e}");
        };
        let theirs = chain_for("08", name(SERVER_NAME), server.clone());
        refused(&theirs, now, "NotPinned");
        // The pinned authority's certificate, which is no secret, beside another's signature.
        refused(&[theirs[0].clone(), ours[1].clone()], now, "InvalidSignature");
        refused(&ours[..1], now, "BadEncoding");
        refused(&[&ours[..], &theirs[1..]].concat(), now, "BadEncoding");
        refused(&chain_for("07", name("other.example"), server.clone()), now, "NameConstraintViolation");
        refused(&chain_for("07", SanType::IpAddress([127, 0, 0, 1].into()), server.clone()), now, "NameConstraintViolation");
        refused(&chain_for("07", name(&format!("x.{SERVER_NAME}")), server), now, "NotValidForName");
        refused(&chain_for("07", name(SERVER_NAME), ExtendedKeyUsagePurpose::ClientAuth), now, "RequiredEkuNotFound");
        // The authority's own certificate as the server's.
        refused(&[ours[1].clone(), ours[1].clone()], now, "CaUsedAsEndEntity");
        let leaf = authority("07");
        let served = leaf.served();
        assert_eq!(check(&pins, &served, now), Ok(()));
        let later = UnixTime::since_unix_epoch(Duration::from_secs(now.as_secs() + 8 * 24 * 3600));
        refused(&served, later, "CertExpired");
        // A clock behind by months still finds its cluster; one from before there was any does not.
        let at = |seconds| UnixTime::since_unix_epoch(Duration::from_secs(seconds));
        const START: u64 = 1_767_225_600; // 2026-01-01, 00:00 UTC
        assert_eq!(check(&pins, &served, at(START)), Ok(()));
        refused(&served, at(START - 1), "CertNotValidYet");
    }
}
