//! The one listener. Every connection shakes hands here, on loopback too, and goes on by the
//! protocol both ends chose: HTTP to `ng-api`.

use axum::serve::Listener;
use ng_crypto::{Authority, RootKey, ServerStream, ServerTls};
use std::collections::HashMap;
use std::io;
use std::net::{IpAddr, Ipv6Addr, SocketAddr};
use std::os::unix::fs::PermissionsExt;
use std::path::Path;
use std::sync::{Arc, Mutex, PoisonError};
use std::time::Duration;
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::{OwnedSemaphorePermit, Semaphore, mpsc};

/// The API's protocol name. A client that names none is taken to speak it.
const HTTP: &[u8] = b"http/1.1";

/// How long a peer has to shake hands, how many may be at it, and how many of them from one
/// address: a peer needs no token for it, and one that connects and says nothing must not take
/// every place.
const HANDSHAKE_WITHIN: Duration = Duration::from_secs(10);
const HANDSHAKES: usize = 512;
const HANDSHAKES_EACH: usize = 32;

/// How connections are taken.
pub enum Door {
    Tls(Arc<Authority>),
    /// For the contract cases, in a test build only.
    #[cfg(feature = "plain-listener")]
    Plain,
}

/// Reads the root key's file, which only its owner may read, and makes the cluster's authority.
pub fn authority(root_key: &Path) -> Result<Arc<Authority>, String> {
    let named = |e: &dyn std::fmt::Display| format!("the root key {}: {e}", root_key.display());
    let mode = std::fs::metadata(root_key).map_err(|e| named(&e))?.permissions().mode();
    if mode & 0o077 != 0 {
        return Err(named(&format!("its mode is {:o}, and only its owner may read it", mode & 0o777)));
    }
    let text = std::fs::read_to_string(root_key).map_err(|e| named(&e))?;
    RootKey::parse(&text).and_then(|key| Authority::new(&key)).map(Arc::new).map_err(|e| named(&e))
}

/// The connections that speak HTTP, as `axum` takes them.
pub struct Http {
    ready: mpsc::Receiver<(ServerStream<TcpStream>, SocketAddr)>,
    address: SocketAddr,
}

/// Shakes hands with everyone who connects.
pub fn open(listener: TcpListener, authority: Arc<Authority>) -> Result<Http, String> {
    let address = listener.local_addr().map_err(|e| e.to_string())?;
    let tls = ServerTls::new(authority, &[HTTP]).map_err(|e| e.to_string())?;
    let (to_api, ready) = mpsc::channel(1);
    tokio::spawn(accept(listener, tls, to_api));
    Ok(Http { ready, address })
}

/// The handshakes going on, by the peer's address.
type Shaking = Arc<Mutex<HashMap<IpAddr, usize>>>;

/// Who a peer counts as: an IPv4 address, also one that reached an IPv6 socket, or the /64 of an
/// IPv6 address, since one machine has every address of its /64.
fn counted_as(peer: IpAddr) -> IpAddr {
    match peer.to_canonical() {
        IpAddr::V6(a) => IpAddr::V6(Ipv6Addr::from_bits(a.to_bits() & !u128::from(u64::MAX))),
        four => four,
    }
}

/// One handshake's place among all and among its address's, until it is dropped.
struct Place {
    shaking: Shaking,
    address: IpAddr,
    _of_all: OwnedSemaphorePermit,
}

impl Place {
    /// `None`: this address has all it may have.
    fn take(shaking: &Shaking, peer: SocketAddr, of_all: OwnedSemaphorePermit) -> Option<Place> {
        let address = counted_as(peer.ip());
        let mut all = shaking.lock().unwrap_or_else(PoisonError::into_inner);
        let its = all.entry(address).or_default();
        if *its >= HANDSHAKES_EACH {
            return None;
        }
        *its += 1;
        Some(Place { shaking: Arc::clone(shaking), address, _of_all: of_all })
    }
}

impl Drop for Place {
    fn drop(&mut self) {
        let mut all = self.shaking.lock().unwrap_or_else(PoisonError::into_inner);
        if let Some(its) = all.get_mut(&self.address) {
            *its -= 1;
            if *its == 0 {
                all.remove(&self.address);
            }
        }
    }
}

async fn accept(listener: TcpListener, tls: ServerTls, to_api: mpsc::Sender<(ServerStream<TcpStream>, SocketAddr)>) {
    let (places, shaking) = (Arc::new(Semaphore::new(HANDSHAKES)), Shaking::default());
    // The semaphore is never closed, so this ends with the process.
    while let Ok(of_all) = Arc::clone(&places).acquire_owned().await {
        let (tcp, peer) = match listener.accept().await {
            Ok(a) => a,
            Err(e) => {
                // A peer that left again, or no file descriptor left: the next may do better.
                eprintln!("ngd: accept: {e}");
                tokio::time::sleep(Duration::from_millis(100)).await;
                continue;
            }
        };
        // Closed at once when its address has too many: nothing is owed to it yet.
        let Some(place) = Place::take(&shaking, peer, of_all) else { continue };
        let (tls, to_api) = (tls.clone(), to_api.clone());
        tokio::spawn(async move {
            // Answers go out when they are written, not when the last was acknowledged.
            let _ = tcp.set_nodelay(true);
            let shaken = tokio::time::timeout(HANDSHAKE_WITHIN, tls.accept(tcp)).await;
            drop(place);
            // A peer that could not is told by TLS's own alert, and is not worth a line in the log
            // for each try.
            let Ok(Ok(accepted)) = shaken else { return };
            match accepted.protocol.as_deref() {
                None | Some(HTTP) => {
                    // The API is gone only when the process ends.
                    let _ = to_api.send((accepted.stream, peer)).await;
                }
                // Not offered, so not chosen.
                Some(_) => {}
            }
        });
    }
}

impl Listener for Http {
    type Io = ServerStream<TcpStream>;
    type Addr = SocketAddr;

    async fn accept(&mut self) -> (Self::Io, Self::Addr) {
        match self.ready.recv().await {
            Some(connection) => connection,
            None => std::future::pending().await,
        }
    }

    fn local_addr(&self) -> io::Result<Self::Addr> {
        Ok(self.address)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_peer_counts_as_its_network() {
        let c = |s: &str| counted_as(s.parse().expect("an address"));
        assert_eq!(c("2001:db8:1:2::1"), c("2001:db8:1:2:ffff:ffff:ffff:ffff"));
        assert_ne!(c("2001:db8:1:2::1"), c("2001:db8:1:3::1"));
        assert_eq!(c("::ffff:192.0.2.1"), c("192.0.2.1"));
        assert_ne!(c("192.0.2.1"), c("192.0.2.2"));
    }
}
