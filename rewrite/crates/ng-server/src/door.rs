//! The one listener. Every connection shakes hands here, on loopback too, and goes on by the
//! protocol both ends chose: HTTP to `ng-api`, a node's to `ng-session`. Whoever has proved nothing
//! costs little and shuts no one out: it has a place in a [`Room`] and a time.

use crate::room::{Place, Room};
use axum::Router;
use hyper::service::{Service, service_fn};
use hyper_util::rt::TokioIo;
use hyper_util::service::TowerToHyperService;
use ng_crypto::{Authority, JoinKey, RootKey, ServerTls};
use ng_session::{BULK, LINK, Sessions};
use std::io;
use std::net::SocketAddr;
use std::os::unix::fs::PermissionsExt;
use std::path::Path;
use std::pin::Pin;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::task::{Context, Poll, ready};
use std::time::Duration;
use tokio::io::{AsyncRead, AsyncWrite, ReadBuf};
use tokio::net::{TcpListener, TcpStream};
use tokio::time::{Instant, Sleep, timeout};

/// The API's protocol name. A client that names none is taken to speak it.
pub const HTTP: &[u8] = b"http/1.1";

/// How long a peer has to shake hands, a node for its hello, and a client for a request's head.
const WITHIN: Duration = Duration::from_secs(10);
/// How long a connection to the API may say nothing.
const IDLE: Duration = Duration::from_secs(75);

/// How connections are taken.
pub enum Door {
    Tls(RootKey),
    /// For the contract cases, in a test build only.
    #[cfg(feature = "plain-listener")]
    Plain,
}

/// Reads the root key's file, which only its owner may read.
pub fn root_key(path: &Path) -> Result<RootKey, String> {
    let named = |e: &dyn std::fmt::Display| format!("the root key {}: {e}", path.display());
    let mode = std::fs::metadata(path).map_err(|e| named(&e))?.permissions().mode();
    if mode & 0o077 != 0 {
        return Err(named(&format!("its mode is {:o}, and only its owner may read it", mode & 0o777)));
    }
    let text = std::fs::read_to_string(path).map_err(|e| named(&e))?;
    RootKey::parse(&text).map_err(|e| named(&e))
}

/// The cluster's authority, and the key its join files are made with.
pub fn authority(key: &RootKey) -> Result<(Arc<Authority>, JoinKey), String> {
    let made = Authority::new(key).and_then(|a| Ok((Arc::new(a), JoinKey::new(key)?)));
    made.map_err(|e| format!("the root key: {e}"))
}

/// Where connections go, and the rooms they wait in.
pub struct House {
    api: Router,
    sessions: Option<Sessions>,
    shaking: Arc<Room>,
    /// Nodes that have not proved who they are.
    unproven: Arc<Room>,
    /// Connections to the API: a token comes with each request, and between two there is none.
    clients: Arc<Room>,
}

impl House {
    pub fn new(api: Router, sessions: Option<Sessions>) -> Arc<House> {
        Arc::new(House { api, sessions, shaking: Room::new(256, 32), unproven: Room::new(64, 32), clients: Room::new(256, 64) })
    }

    /// Takes connections for as long as the process lives. With no TLS, each speaks HTTP.
    pub async fn open(self: Arc<House>, listener: &TcpListener, tls: Option<ServerTls>) {
        loop {
            let (tcp, peer) = match listener.accept().await {
                Ok(a) => a,
                Err(e) => {
                    // A peer that left again, or no file descriptor left: the next may do better.
                    eprintln!("ngd: accept: {e}");
                    tokio::time::sleep(Duration::from_millis(100)).await;
                    continue;
                }
            };
            // Answers go out when they are written, not when the last was acknowledged.
            let _ = tcp.set_nodelay(true);
            let (house, tls) = (Arc::clone(&self), tls.clone());
            tokio::spawn(async move {
                match tls {
                    Some(tls) => house.shake(tcp, peer, &tls).await,
                    None => house.client(tcp, peer).await,
                }
            });
        }
    }

    async fn shake(&self, tcp: TcpStream, peer: SocketAddr, tls: &ServerTls) {
        // A peer that could not is told by TLS's own alert, and is not worth a line in the log for
        // each try.
        let Some(accepted) = waiting(&self.shaking, peer, async { tls.accept(tcp).await.ok() }).await else { return };
        let (stream, exporter) = (accepted.stream, accepted.exporter);
        match (accepted.protocol.as_deref(), &self.sessions) {
            (None | Some(HTTP), _) => self.client(stream, peer).await,
            (Some(LINK), Some(s)) => {
                if let Some(session) = waiting(&self.unproven, peer, s.open(stream, &exporter)).await {
                    session.run().await;
                }
            }
            (Some(BULK), Some(s)) => {
                if let Some(bulk) = waiting(&self.unproven, peer, s.open_bulk(stream, &exporter)).await {
                    bulk.run().await;
                }
            }
            // Not offered, so not chosen.
            (Some(_), _) => {}
        }
    }

    /// Serves one client's requests, one after another.
    async fn client(&self, stream: impl AsyncRead + AsyncWrite + Unpin, peer: SocketAddr) {
        let Some(place) = self.clients.enter(peer) else { return };
        let pace = Arc::new(Pace { place, at: Mutex::new(At::Between) });
        let io = Paced { stream, pace: Arc::clone(&pace), until: Box::pin(tokio::time::sleep(IDLE)), heads: false };
        let api = TowerToHyperService::new(self.api.clone());
        let service = service_fn(|request| {
            pace.goes_to(At::Answering);
            let (answer, pace) = (api.call(request), Arc::clone(&pace));
            async move {
                let answer = answer.await;
                pace.goes_to(At::Between);
                answer
            }
        });
        tokio::select! {
            // Its error is the peer's, or the time that ran out.
            _ = hyper::server::conn::http1::Builder::new().serve_connection(TokioIo::new(io), service) => {}
            () = pace.place.sent_away() => {}
        }
    }
}

/// Waits in a room for a peer to prove something, for as long as it may take.
async fn waiting<T>(room: &Arc<Room>, peer: SocketAddr, proof: impl Future<Output = Option<T>>) -> Option<T> {
    let place = room.enter(peer)?;
    tokio::select! {
        done = timeout(WITHIN, proof) => done.ok().flatten(),
        () = place.sent_away() => None,
    }
}

/// Where a connection to the API is.
#[derive(Clone, Copy, PartialEq, Eq)]
enum At {
    Between,
    /// Some of a request's head has come.
    Head,
    Answering,
}

struct Pace {
    place: Place,
    at: Mutex<At>,
}

impl Pace {
    fn at(&self) -> MutexGuard<'_, At> {
        self.at.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn goes_to(&self, at: At) {
        *self.at() = at;
        self.place.heard(Some(at == At::Answering));
    }
}

/// A client's connection, which fails when it is silent for too long. `hyper` has a limit for a
/// head, but counts the silence before it as part of it.
struct Paced<S> {
    stream: S,
    pace: Arc<Pace>,
    until: Pin<Box<Sleep>>,
    /// Whether `until` is the time a head has.
    heads: bool,
}

impl<S> Paced<S> {
    /// Bytes came or went.
    fn moved(&mut self, came: bool) {
        let at = *self.pace.at();
        match at {
            // The whole head has the time its first byte began.
            At::Head => {}
            At::Between if came => {
                self.pace.goes_to(At::Head);
                self.heads = true;
                self.until.as_mut().reset(Instant::now() + WITHIN);
            }
            At::Between | At::Answering => {
                self.pace.place.heard(None);
                self.heads = false;
                self.until.as_mut().reset(Instant::now() + IDLE);
            }
        }
    }

    fn waits<T>(&mut self, cx: &mut Context<'_>) -> Poll<io::Result<T>> {
        ready!(self.until.as_mut().poll(cx));
        // The head came in time, and nothing moved since: the answer may wait for its turn.
        if self.heads && *self.pace.at() == At::Answering {
            self.heads = false;
            self.until.as_mut().reset(Instant::now() + IDLE);
            ready!(self.until.as_mut().poll(cx));
        }
        Poll::Ready(Err(io::ErrorKind::TimedOut.into()))
    }
}

impl<S: AsyncRead + Unpin> AsyncRead for Paced<S> {
    fn poll_read(mut self: Pin<&mut Self>, cx: &mut Context<'_>, buf: &mut ReadBuf<'_>) -> Poll<io::Result<()>> {
        let before = buf.filled().len();
        match Pin::new(&mut self.stream).poll_read(cx, buf) {
            Poll::Ready(done) => {
                if buf.filled().len() > before {
                    self.moved(true);
                }
                Poll::Ready(done)
            }
            Poll::Pending => self.waits(cx),
        }
    }
}

impl<S: AsyncWrite + Unpin> AsyncWrite for Paced<S> {
    fn poll_write(mut self: Pin<&mut Self>, cx: &mut Context<'_>, buf: &[u8]) -> Poll<io::Result<usize>> {
        match Pin::new(&mut self.stream).poll_write(cx, buf) {
            Poll::Ready(done) => {
                self.moved(false);
                Poll::Ready(done)
            }
            Poll::Pending => self.waits(cx),
        }
    }

    fn poll_flush(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        match Pin::new(&mut self.stream).poll_flush(cx) {
            Poll::Ready(done) => Poll::Ready(done),
            Poll::Pending => self.waits(cx),
        }
    }

    fn poll_shutdown(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        match Pin::new(&mut self.stream).poll_shutdown(cx) {
            Poll::Ready(done) => Poll::Ready(done),
            Poll::Pending => self.waits(cx),
        }
    }
}
