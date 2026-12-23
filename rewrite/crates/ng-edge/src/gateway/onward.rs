//! A request's way on to an instance.
//!
//! The connections are plain HTTP/1.1, over the path the node's network gives. One is used again
//! only for a request that can be asked twice (it has no body and changes nothing), because an
//! application may close it at the moment it is used. Any other gets a new one, so that it is
//! sent once and never again.

use super::head::MAX_BODY;
use super::limits::{KEPT, KEPT_EACH, locked};
use super::state::Page;
use hyper::body::{Body, Bytes, Frame, Incoming, SizeHint};
use hyper::client::conn::http1::{Builder, SendRequest};
use hyper::{Method, Request, Response, StatusCode, http::request::Parts};
use hyper_util::rt::TokioIo;
use ng_model::Id;
use rustix::net::sockopt;
use std::collections::{HashMap, HashSet};
use std::fmt;
use std::future::Future;
use std::net::SocketAddrV6;
use std::pin::{Pin, pin};
use std::sync::{Arc, Mutex, OnceLock};
use std::task::{Context, Poll};
use std::time::Duration;
use tokio::net::TcpStream;
use tokio::time::{Instant, Sleep, sleep, timeout, timeout_at};

const CONNECTS_WITHIN: Duration = Duration::from_secs(3);
/// To the head of its answer, from when the request, or the last of its body, went out.
pub const ANSWERS_WITHIN: Duration = Duration::from_secs(60);
/// The longest a client may leave its body standing while the application waits for it.
pub const SENDS_WITHIN: Duration = Duration::from_secs(30);
const KEPT_FOR: Duration = Duration::from_secs(30);
/// Instances tried when they take no connection.
const TRIES: usize = 3;
/// The most room for an answer's head, and for what is read of a body at once.
const READ: usize = 64 << 10;

pub type Sender = SendRequest<Up>;

/// One instance's port. The instance is part of it: an address may be another's tomorrow.
#[derive(Clone, Copy, PartialEq, Eq, Hash)]
pub struct To {
    instance: Id,
    at: SocketAddrV6,
}

/// Connections for the next request.
#[derive(Default)]
pub struct Kept(Mutex<HashMap<To, Vec<(Instant, Sender)>>>);

/// How a request's body gets on, seen from beside it.
pub struct Upload {
    moved: Mutex<Instant>,
    /// Why it was given up.
    given_up: OnceLock<StatusCode>,
}

/// A request's body on its way to an instance.
pub struct Up {
    from: Option<Incoming>,
    left: u64,
    clock: Option<Pin<Box<Sleep>>>,
    upload: Arc<Upload>,
}

#[derive(Debug)]
pub struct GivenUp;

impl fmt::Display for GivenUp {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("the request's body was given up")
    }
}

impl std::error::Error for GivenUp {}

impl Upload {
    fn new() -> Arc<Upload> {
        Arc::new(Upload { moved: Mutex::new(Instant::now()), given_up: OnceLock::new() })
    }
}

impl Up {
    fn give_up(&mut self, why: StatusCode) -> Poll<Option<Result<Frame<Bytes>, GivenUp>>> {
        self.upload.given_up.get_or_init(|| why);
        self.from = None;
        Poll::Ready(Some(Err(GivenUp)))
    }
}

impl Body for Up {
    type Data = Bytes;
    type Error = GivenUp;

    fn poll_frame(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<Option<Result<Frame<Bytes>, GivenUp>>> {
        let me = self.get_mut();
        loop {
            let Some(from) = &mut me.from else {
                return Poll::Ready(None);
            };
            match Pin::new(from).poll_frame(cx) {
                Poll::Ready(None) => return Poll::Ready(None),
                Poll::Ready(Some(Err(_))) => return me.give_up(StatusCode::BAD_REQUEST),
                Poll::Ready(Some(Ok(frame))) => {
                    me.clock = None;
                    *locked(&me.upload.moved) = Instant::now();
                    // What follows a body in chunks is dropped: it is a second place for headers.
                    let Ok(data) = frame.into_data() else {
                        continue;
                    };
                    let Some(left) = me.left.checked_sub(data.len() as u64) else {
                        return me.give_up(StatusCode::PAYLOAD_TOO_LARGE);
                    };
                    me.left = left;
                    return Poll::Ready(Some(Ok(Frame::data(data))));
                }
                Poll::Pending => {
                    let clock = me.clock.get_or_insert_with(|| Box::pin(sleep(SENDS_WITHIN)));
                    if clock.as_mut().poll(cx).is_ready() {
                        return me.give_up(StatusCode::REQUEST_TIMEOUT);
                    }
                    return Poll::Pending;
                }
            }
        }
    }

    fn is_end_stream(&self) -> bool {
        self.from.as_ref().is_none_or(Body::is_end_stream)
    }

    fn size_hint(&self) -> SizeHint {
        self.from.as_ref().map_or_else(|| SizeHint::with_exact(0), Body::size_hint)
    }
}

/// As [`keep`], and also no wait for one that takes nothing.
pub fn tune(socket: &TcpStream) -> std::io::Result<()> {
    keep(socket)?;
    sockopt::set_tcp_user_timeout(socket, 60_000)?;
    Ok(())
}

/// Nagle's wait off, and an end found when the other side is gone without a word.
pub fn keep(socket: &TcpStream) -> std::io::Result<()> {
    socket.set_nodelay(true)?;
    sockopt::set_socket_keepalive(socket, true)?;
    sockopt::set_tcp_keepidle(socket, Duration::from_secs(60))?;
    sockopt::set_tcp_keepintvl(socket, Duration::from_secs(15))?;
    sockopt::set_tcp_keepcnt(socket, 4)?;
    Ok(())
}

async fn connect(to: To) -> Option<Sender> {
    let socket = timeout(CONNECTS_WITHIN, TcpStream::connect(to.at)).await.ok()?.ok()?;
    tune(&socket).ok()?;
    let (sender, connection) = Builder::new().max_buf_size(READ).handshake(TokioIo::new(socket)).await.ok()?;
    tokio::spawn(connection.with_upgrades());
    Some(sender)
}

/// An instance's answer, and the way to it for the next request.
pub struct Answered {
    pub answer: Response<Incoming>,
    pub to: To,
    pub sender: Sender,
}

impl Kept {
    fn take(&self, to: To) -> Option<Sender> {
        let mut kept = locked(&self.0);
        let of = kept.get_mut(&to)?;
        while let Some((_, sender)) = of.pop() {
            if sender.is_ready() {
                return Some(sender);
            }
        }
        None
    }

    /// Keeps a connection whose last answer was read whole, once it is ready again.
    pub async fn keep(&self, to: To, mut sender: Sender) {
        if !matches!(timeout(Duration::from_secs(1), sender.ready()).await, Ok(Ok(()))) {
            return;
        }
        let mut kept = locked(&self.0);
        if kept.values().map(Vec::len).sum::<usize>() < KEPT {
            let of = kept.entry(to).or_default();
            if of.len() < KEPT_EACH {
                of.push((Instant::now(), sender));
            }
        }
    }

    /// Closes those not used for long. Called now and then.
    pub fn sweep(&self) {
        locked(&self.0).retain(|_, of| {
            of.retain(|(since, sender)| since.elapsed() < KEPT_FOR && !sender.is_closed());
            !of.is_empty()
        });
    }

    /// Sends a request to one of the page's instances that answer. The error is the status for
    /// the client.
    pub async fn ask(&self, page: &Page, answering: &HashSet<Id>, head: Parts, body: Incoming) -> Result<Answered, StatusCode> {
        let no_body = body.is_end_stream();
        let again = no_body
            && matches!(head.method, Method::GET | Method::HEAD | Method::OPTIONS)
            && !head.headers.contains_key(hyper::header::UPGRADE);
        let upload = Upload::new();
        let up = |from| Up { from, left: MAX_BODY, clock: None, upload: upload.clone() };
        for backend in page.answering(answering).take(TRIES) {
            let to = To { instance: backend.instance, at: SocketAddrV6::new(backend.address, page.port, 0, 0) };
            if again && let Some(mut sender) = self.take(to) {
                let asked = sender.send_request(Request::from_parts(head.clone(), up(None)));
                match timeout(ANSWERS_WITHIN, asked).await {
                    Ok(Ok(answer)) => return Ok(Answered { answer, to, sender }),
                    // The connection was closing. It is asked on a new one.
                    Ok(Err(_)) => {}
                    Err(_) => return Err(StatusCode::GATEWAY_TIMEOUT),
                }
            }
            let Some(mut sender) = connect(to).await else {
                continue;
            };
            *locked(&upload.moved) = Instant::now();
            let from = if no_body { None } else { Some(body) };
            let mut asked = pin!(sender.send_request(Request::from_parts(head, up(from))));
            let answer = loop {
                let moved = *locked(&upload.moved);
                match timeout_at(moved + ANSWERS_WITHIN, &mut asked).await {
                    Ok(answer) => break answer,
                    Err(_) if *locked(&upload.moved) == moved => {
                        return Err(StatusCode::GATEWAY_TIMEOUT);
                    }
                    Err(_) => {}
                }
            };
            return match answer {
                Ok(answer) => Ok(Answered { answer, to, sender }),
                Err(_) => Err(upload.given_up.get().copied().unwrap_or(StatusCode::BAD_GATEWAY)),
            };
        }
        Err(StatusCode::SERVICE_UNAVAILABLE)
    }
}
