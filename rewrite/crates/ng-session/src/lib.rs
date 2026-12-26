//! The control plane's end of the node link (ADR 0033): shakes hands with a node, builds its
//! assignment set, and hands its reports and ends to the controllers.
//!
//! A connection comes here with its TLS done and nothing proved. [`Sessions::open`] takes it to a
//! session or refuses it, and the caller bounds how long that may take and how many may be at it.
//! [`Session::run`] is the session.
#![forbid(unsafe_code)]

mod admit;
mod bulk;
mod set;
mod talk;

pub use bulk::{Bulk, NoOutput, Output};
pub use ng_nodeproto::{BULK, LINK};
pub use set::{Area, Made, areas};

use admit::{Admitted, No};
use bulk::Beside;
use ng_control::Control;
use ng_crypto::{Exporter, JoinKey};
use ng_model::Id;
use ng_nodeproto::bounded::{AuthorityPin, Name};
use ng_nodeproto::frame::{Decoder, Frame, MAX_UNPROVEN, decode, encode};
use ng_nodeproto::v1::{EnrollToken, Exchange, Exchanged, Facts, Hello, Join, Opening, SessionNo, ToNode};
use std::collections::BTreeMap;
use std::pin::Pin;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::{Duration, Instant};
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};
use tokio::sync::{Notify, mpsc};

/// A ping this often, and a session ends when nothing was heard for this long.
const PING: Duration = Duration::from_secs(10);
const EXPIRES: Duration = Duration::from_secs(30);
/// How long a node has for its first report, and to take what is sent to it.
const ANSWERS_WITHIN: Duration = Duration::from_secs(10);
/// How long the log says no more of a node that is refused again for the same reason, and of how many
/// names and reasons it says anything within that time.
const SAID_EACH: Duration = Duration::from_secs(60);
const SAID_AT_MOST: usize = 64;
/// How long a join file works.
const JOIN_WITHIN: Duration = Duration::from_secs(3600);

/// What a connection of either protocol is, once TLS is done.
pub trait Wire: AsyncRead + AsyncWrite + Unpin + Send {}
impl<T: AsyncRead + AsyncWrite + Unpin + Send> Wire for T {}

/// Exchanges what a browser brought back from an identity provider. The crate that asks providers
/// gives it, since this one knows nothing of them. Whoever calls it has judged that the node may ask
/// for the gateway.
pub type Exchanges = Box<dyn Fn(Exchange) -> Exchanging + Send + Sync>;
pub type Exchanging = Pin<Box<dyn Future<Output = Exchanged> + Send>>;

/// The session a node has.
struct Open {
    session: SessionNo,
    /// The agent's process.
    run: Id,
    heard: Instant,
    bulk_key: [u8; 32],
    /// Another connection of the same process took over.
    over: Arc<Notify>,
    beside: Arc<Beside>,
}

struct Inner {
    control: Control,
    /// What a node's set is made of.
    areas: Arc<[Box<dyn Area>]>,
    join: JoinKey,
    exchange: Exchanges,
    /// Where nodes reach the control plane, and the authority to trust there.
    server: String,
    authority: AuthorityPin,
    /// One session is opened at a time, so that two connections of one node cannot both be its.
    /// The number is how many this process has opened.
    opening: tokio::sync::Mutex<u64>,
    open: Mutex<BTreeMap<Id, Open>>,
    /// When the log was told last that a node of this name is refused, and why.
    said: Mutex<BTreeMap<(String, &'static str), Instant>>,
    /// How many exchanges each node may still ask for, and since when it has that many. It outlives a
    /// session, or a node would have them all again with each.
    asks: Mutex<BTreeMap<Id, (f64, Instant)>>,
}

/// Every node's session. Cheap to clone.
#[derive(Clone)]
pub struct Sessions(Arc<Inner>);

/// The place of one session among all, until it is dropped: then what the node said counts no
/// longer, and its next session can open.
struct Seat {
    sessions: Sessions,
    node: Id,
    number: SessionNo,
    beside: Arc<Beside>,
}

impl Drop for Seat {
    fn drop(&mut self) {
        let mut open = self.sessions.open_ones();
        if open.get(&self.node).is_some_and(|o| o.session == self.number) {
            open.remove(&self.node);
        }
        drop(open);
        self.beside.over();
        self.sessions.0.control.gone(self.node, self.number);
    }
}

/// A node that has proved who it is.
pub struct Session<S> {
    seat: Seat,
    stream: S,
    name: Name,
    /// What its hello said of itself.
    facts: Facts,
    over: Arc<Notify>,
    /// Asks for output, to be sent to the node.
    asked: mpsc::Receiver<ToNode>,
}

/// A join file, and what is said beside it.
pub struct Joining {
    pub node: Id,
    /// Until when it works, in milliseconds since 1970.
    pub until: i64,
    /// The file's text. It holds a secret.
    pub file: String,
}

impl Sessions {
    /// `areas` are what nodes' sets are made of, [`areas()`] and those of other crates. `server` is `ADDRESS:PORT` as a node reaches it, and `authority` its pin.
    pub fn new(control: Control, areas: Vec<Box<dyn Area>>, join: JoinKey, exchange: Exchanges, server: String, authority: &str) -> Result<Sessions, String> {
        let authority = authority.parse().map_err(str::to_owned)?;
        let inner = Inner { control, areas: areas.into(), join, exchange, server, authority, opening: tokio::sync::Mutex::new(0), open: Mutex::default(), said: Mutex::default(), asks: Mutex::default() };
        Ok(Sessions(Arc::new(inner)))
    }

    fn open_ones(&self) -> MutexGuard<'_, BTreeMap<Id, Open>> {
        self.0.open.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// The file that lets one machine join as a node that is in the store. None: the node has
    /// joined already.
    pub async fn join(&self, node: &str) -> Result<Option<Joining>, String> {
        let control = &self.0.control;
        let read = control.read(|look| {
            let row = look.named("node", node)?;
            let joined = row.as_ref().map(|n| look.referring(n.id, "node_session", "node")).transpose()?;
            Ok(row.zip(joined.map(|s| !s.is_empty())))
        });
        let (row, joined) = read.await?.ok_or_else(|| format!("there is no node {node}"))?;
        if joined {
            return Ok(None);
        }
        let until = control.wall() + i64::try_from(JOIN_WITHIN.as_millis()).unwrap_or(0);
        let token = self.0.join.token(row.id.0, until);
        let file = Join {
            server: self.0.server.clone(),
            authority: vec![self.0.authority.clone()],
            node: node.parse().map_err(str::to_owned)?,
            token: EnrollToken::new(token.to_vec()).ok_or("a token has another length")?,
        };
        let file = serde_json::to_string(&file).map_err(|e| e.to_string())?;
        Ok(Some(Joining { node: row.id, until, file }))
    }

    /// The first message of a connection, of 16 KiB at most.
    async fn first<S: Wire>(stream: &mut S) -> Result<Vec<u8>, String> {
        let mut decoder = Decoder::new(MAX_UNPROVEN);
        next(stream, &mut decoder).await?.ok_or_else(|| "it closed the connection and said nothing".to_owned())
    }

    /// One line of the log for a refusal: a copy of a node, a stolen key and a late join file are seen in
    /// no other place. Whoever is refused may have proved nothing, so the name is what it calls itself,
    /// and what it can have written and kept here has an end.
    fn say_refused(&self, hello: &[u8], why: &'static str) {
        let name = message::<Hello>(hello).map_or_else(|_| "nothing that can be read".to_owned(), |h| h.body.node.as_str().to_owned());
        let mut said = self.0.said.lock().unwrap_or_else(PoisonError::into_inner);
        said.retain(|_, at| at.elapsed() < SAID_EACH);
        if said.len() < SAID_AT_MOST && !said.contains_key(&(name.clone(), why)) {
            eprintln!("ngd: a node that calls itself {name} is refused: {why}");
            said.insert((name, why), Instant::now());
        }
    }

    /// Takes a new connection of the link to a session. None: it was refused, or was no node.
    pub async fn open<S: Wire>(&self, mut stream: S, exporter: &Exporter) -> Option<Session<S>> {
        let hello = Self::first(&mut stream).await.ok()?;
        match self.admit(&hello, exporter).await {
            Ok(Admitted { seat, name, facts, over, asked, welcome }) => match send(&mut stream, &Opening::Welcome(welcome)).await {
                Ok(()) => Some(Session { seat, stream, name, facts, over, asked }),
                Err(e) => {
                    eprintln!("ngd: the welcome of node {name}: {e}");
                    None
                }
            },
            Err(No { told, why }) => {
                self.say_refused(&hello, why);
                let _ = send(&mut stream, &Opening::Refused(told)).await;
                let _ = stream.shutdown().await;
                None
            }
        }
    }
}

/// Sends one message, to a peer that takes it in time.
async fn send<S: AsyncWrite + Unpin>(stream: &mut S, message: &impl Frame) -> Result<(), String> {
    write(stream, &encode(message).map_err(|e| e.to_string())?).await
}

async fn write<S: AsyncWrite + Unpin>(stream: &mut S, bytes: &[u8]) -> Result<(), String> {
    let write = async {
        stream.write_all(bytes).await?;
        stream.flush().await
    };
    match tokio::time::timeout(ANSWERS_WITHIN, write).await {
        Ok(done) => done.map_err(|e| e.to_string()),
        Err(_) => Err("it does not take what is sent".to_owned()),
    }
}

/// The next frame. None: the peer closed between two frames. Nothing is lost when this is dropped
/// before it is done.
async fn next<S: AsyncRead + Unpin>(stream: &mut S, decoder: &mut Decoder) -> Result<Option<Vec<u8>>, String> {
    loop {
        let n = match stream.read(decoder.space()).await {
            Ok(n) => n,
            // A process that was killed says no goodbye. Its messages have ends of their own.
            Err(e) if e.kind() == std::io::ErrorKind::UnexpectedEof => 0,
            Err(e) => return Err(e.to_string()),
        };
        if n == 0 {
            return if decoder.between_frames() { Ok(None) } else { Err("it closed the connection inside a frame".to_owned()) };
        }
        if let Some(payload) = decoder.filled(n).map_err(|e| e.to_string())? {
            return Ok(Some(payload));
        }
    }
}

fn message<M: Frame>(payload: &[u8]) -> Result<M, String> {
    decode(payload).map_err(|e| e.to_string())
}
