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

pub use bulk::Bulk;
pub use ng_nodeproto::{BULK, LINK};
pub use set::{Area, Made, areas};

use admit::Admitted;
use ng_control::Control;
use ng_crypto::{Exporter, JoinKey};
use ng_model::Id;
use ng_nodeproto::bounded::{AuthorityPin, Name};
use ng_nodeproto::frame::{Decoder, Frame, MAX_UNPROVEN, decode, encode};
use ng_nodeproto::v1::{EnrollToken, ExecId, Facts, Fault, Join, Opening, OutputFrom, SessionNo};
use std::collections::BTreeMap;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::{Duration, Instant};
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};
use tokio::sync::Notify;

/// A ping this often, and a session ends when nothing was heard for this long.
const PING: Duration = Duration::from_secs(10);
const EXPIRES: Duration = Duration::from_secs(30);
/// How long a node has for its first report, and to take what is sent to it.
const ANSWERS_WITHIN: Duration = Duration::from_secs(10);
/// How long a join file works.
const JOIN_WITHIN: Duration = Duration::from_secs(3600);

/// What a connection of either protocol is, once TLS is done.
pub trait Wire: AsyncRead + AsyncWrite + Unpin + Send {}
impl<T: AsyncRead + AsyncWrite + Unpin + Send> Wire for T {}

/// The session a node has.
struct Open {
    session: SessionNo,
    /// The agent's process.
    run: Id,
    heard: Instant,
    bulk_key: [u8; 32],
    /// Another connection of the same process took over.
    over: Arc<Notify>,
}

struct Inner {
    control: Control,
    /// What a node's set is made of.
    areas: Arc<[Box<dyn Area>]>,
    join: JoinKey,
    /// Where nodes reach the control plane, and the authority to trust there.
    server: String,
    authority: AuthorityPin,
    /// One session is opened at a time, so that two connections of one node cannot both be its.
    /// The number is how many this process has opened.
    opening: tokio::sync::Mutex<u64>,
    open: Mutex<BTreeMap<Id, Open>>,
}

/// Every node's session. Cheap to clone.
#[derive(Clone)]
pub struct Sessions(Arc<Inner>);

/// A part of what an execution wrote.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Output {
    /// The position of the first byte here, counted from the execution's first.
    pub from: u64,
    pub bytes: Vec<u8>,
    /// The execution has ended, and nothing comes after these.
    pub ended: bool,
}

/// Why there is no output to give.
#[derive(Clone, Debug)]
pub enum NoOutput {
    /// The node has no session.
    NodeAway,
    /// The node has none of this execution any more.
    NotKept,
    Failed(Fault),
}

/// The place of one session among all, until it is dropped: then what the node said counts no
/// longer, and its next session can open.
struct Seat {
    sessions: Sessions,
    node: Id,
    number: SessionNo,
}

impl Drop for Seat {
    fn drop(&mut self) {
        let mut open = self.sessions.open_ones();
        if open.get(&self.node).is_some_and(|o| o.session == self.number) {
            open.remove(&self.node);
        }
        drop(open);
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
    pub fn new(control: Control, areas: Vec<Box<dyn Area>>, join: JoinKey, server: String, authority: &str) -> Result<Sessions, String> {
        let authority = authority.parse().map_err(str::to_owned)?;
        let inner = Inner { control, areas: areas.into(), join, server, authority, opening: tokio::sync::Mutex::new(0), open: Mutex::default() };
        Ok(Sessions(Arc::new(inner)))
    }

    fn open_ones(&self) -> MutexGuard<'_, BTreeMap<Id, Open>> {
        self.0.open.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// At most this many bytes of what an execution on this node wrote, from there on, asked of the
    /// node. Declared, not built.
    #[expect(clippy::unused_async, reason = "it asks the node once it is built")]
    pub async fn output(&self, _node: Id, _exec: ExecId, _from: OutputFrom, _most: u32) -> Result<Output, NoOutput> {
        Err(NoOutput::Failed(Fault::not_built()))
    }

    /// The file that lets one machine join as a node that is in the store. None: the node has
    /// joined already.
    pub async fn join(&self, node: &str) -> Result<Option<Joining>, String> {
        let control = &self.0.control;
        let (row, joined) = control.read(|look| Ok((look.named("node", node)?, look.named("node_session", node)?.is_some()))).await?;
        let row = row.ok_or_else(|| format!("there is no node {node}"))?;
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

    /// Takes a new connection of the link to a session. None: it was refused, or was no node.
    pub async fn open<S: Wire>(&self, mut stream: S, exporter: &Exporter) -> Option<Session<S>> {
        let hello = Self::first(&mut stream).await.ok()?;
        match self.admit(&hello, exporter).await {
            Ok(Admitted { seat, name, facts, over, welcome }) => match send(&mut stream, &Opening::Welcome(welcome)).await {
                Ok(()) => Some(Session { seat, stream, name, facts, over }),
                Err(e) => {
                    eprintln!("ngd: the welcome of node {name}: {e}");
                    None
                }
            },
            Err(refusal) => {
                let _ = send(&mut stream, &Opening::Refused(refusal)).await;
                let _ = stream.shutdown().await;
                None
            }
        }
    }
}

/// Sends one message, to a peer that takes it in time.
async fn send<S: AsyncWrite + Unpin>(stream: &mut S, message: &impl Frame) -> Result<(), String> {
    let frame = encode(message).map_err(|e| e.to_string())?;
    let write = async {
        stream.write_all(&frame).await?;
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
