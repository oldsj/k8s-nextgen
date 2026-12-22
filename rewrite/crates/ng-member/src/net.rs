//! Raft messages between members (slice S4): length-prefixed frames over TCP, one request at a
//! time on a connection, a connection per peer kept open and dropped on any error. Ported from
//! the second spike's transport, which ran three members on `openraft` 0.10.2.
//!
//! ```text
//! request:  length u32 LE of the rest, kind u8, store 16 bytes, JSON length u32 LE, JSON, raw
//! response: length u32 LE of the rest, JSON of Result<T, String>
//! ```
//!
//! Kinds: 1 append entries, 2 vote, 3 pre-vote, 4 full snapshot (the JSON is the vote and the
//! snapshot's meta; the raw bytes are the snapshot file). Every request names the store, and a
//! member answers a request of another store with an error and nothing else. Messages are
//! `openraft`'s serde forms as JSON (PLAN.md, "Wrapped").
//!
//! The append timeout is floored at 200 ms: 0.10.2 ties it to the heartbeat (PLAN.md,
//! "openraft"). A frame's length is a u32, so a snapshot over 4 GiB is not sent: a limit.

use crate::sm::{SnapFile, Snaps};
use crate::logstore::LogStore;
use crate::types::{TC, VoteT, seg_vote};
use openraft::alias::{SnapshotMetaOf, SnapshotOf};
use openraft::errors::{NetworkError, RPCError, ReplicationClosed, StreamingError, Unreachable};
use openraft::network::{RPCOption, RaftNetworkFactory, RaftNetworkV2};
use openraft::raft::{AppendEntriesRequest, AppendError, AppendResult, SnapshotResponse, StreamAppendError, StreamAppendResult, VoteRequest, VoteResponse};
use openraft::BasicNode;
use serde::Serialize;
use serde::de::DeserializeOwned;
use std::io;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream};

/// The bytes before a request's JSON: kind, store, JSON length.
const HEAD: usize = 1 + 16 + 4;
/// The largest frame a member reads: a snapshot of up to 4 GiB less a little.
const FRAME_MAX: usize = u32::MAX as usize;
/// How long a whole snapshot may take to send and install.
const SNAPSHOT_TTL: Duration = Duration::from_secs(120);

/// The network: a client for each peer, at the address its membership entry names.
pub(crate) struct Net {
    pub(crate) store: [u8; 16],
}

impl RaftNetworkFactory<TC> for Net {
    type Network = Peer;

    async fn new_client(&mut self, _target: u64, node: &BasicNode) -> Peer {
        Peer { addr: node.addr.clone(), store: self.store, conn: None }
    }
}

pub(crate) struct Peer {
    addr: String,
    store: [u8; 16],
    conn: Option<TcpStream>,
}

enum CallError {
    Connect(io::Error),
    Io(io::Error),
    Remote(String),
}

impl Peer {
    async fn exchange(&mut self, frame: &[u8]) -> Result<Vec<u8>, CallError> {
        if self.conn.is_none() {
            let s = TcpStream::connect(&self.addr).await.map_err(CallError::Connect)?;
            s.set_nodelay(true).map_err(CallError::Connect)?;
            self.conn = Some(s);
        }
        let Some(s) = self.conn.as_mut() else {
            return Err(CallError::Io(io::Error::other("no connection")));
        };
        s.write_all(frame).await.map_err(CallError::Io)?;
        let mut len = [0u8; 4];
        s.read_exact(&mut len).await.map_err(CallError::Io)?;
        let n = u32::from_le_bytes(len) as usize;
        let mut buf = vec![0u8; n];
        s.read_exact(&mut buf).await.map_err(CallError::Io)?;
        Ok(buf)
    }

    async fn call<Q: Serialize, R: DeserializeOwned>(&mut self, kind: u8, req: &Q, raw: &[u8], ttl: Duration) -> Result<R, CallError> {
        let json = serde_json::to_vec(req).map_err(|e| CallError::Io(io::Error::other(e)))?;
        let rest = HEAD + json.len() + raw.len();
        let Ok(rest32) = u32::try_from(rest) else {
            return Err(CallError::Io(io::Error::other(format!("a frame of {rest} bytes is over the transport's 4 GiB"))));
        };
        let mut frame = Vec::with_capacity(4 + rest);
        frame.extend_from_slice(&rest32.to_le_bytes());
        frame.push(kind);
        frame.extend_from_slice(&self.store);
        frame.extend_from_slice(&(json.len() as u32).to_le_bytes());
        frame.extend_from_slice(&json);
        frame.extend_from_slice(raw);
        let r = match tokio::time::timeout(ttl, self.exchange(&frame)).await {
            Ok(r) => r,
            Err(_) => Err(CallError::Io(io::Error::new(io::ErrorKind::TimedOut, format!("no answer from {} in {ttl:?}", self.addr)))),
        };
        let body = match r {
            Ok(b) => b,
            Err(e) => {
                self.conn = None;
                return Err(e);
            }
        };
        let res: Result<R, String> = serde_json::from_slice(&body).map_err(|e| CallError::Io(io::Error::other(e)))?;
        res.map_err(CallError::Remote)
    }
}

fn rpc_err(e: CallError) -> RPCError<TC> {
    match e {
        CallError::Connect(e) => RPCError::Unreachable(Unreachable::new(&e)),
        CallError::Io(e) => RPCError::Network(NetworkError::new(&e)),
        CallError::Remote(m) => RPCError::Network(NetworkError::new(&io::Error::other(m))),
    }
}

fn stream_call_err(e: CallError) -> StreamingError<TC> {
    match e {
        CallError::Connect(e) => StreamingError::Unreachable(Unreachable::new(&e)),
        CallError::Io(e) => StreamingError::Network(NetworkError::new(&e)),
        CallError::Remote(m) => StreamingError::Network(NetworkError::new(&io::Error::other(m))),
    }
}

/// PLAN.md, "openraft": the append timeout floored at 200 ms.
fn ttl(o: &RPCOption) -> Duration {
    o.hard_ttl().max(Duration::from_millis(200))
}

impl RaftNetworkV2<TC> for Peer {
    type SnapshotData = SnapFile;

    async fn append_entries(&mut self, rpc: AppendEntriesRequest<TC>, o: RPCOption) -> Result<AppendResult<TC>, RPCError<TC>> {
        let r: StreamAppendResult<TC> = self.call(1, &rpc, &[], ttl(&o)).await.map_err(rpc_err)?;
        Ok(r.map_err(AppendError::from))
    }

    async fn vote(&mut self, rpc: VoteRequest<TC>, o: RPCOption) -> Result<VoteResponse<TC>, RPCError<TC>> {
        self.call(2, &rpc, &[], ttl(&o)).await.map_err(rpc_err)
    }

    async fn pre_vote(&mut self, rpc: VoteRequest<TC>, o: RPCOption) -> Result<VoteResponse<TC>, RPCError<TC>> {
        self.call(3, &rpc, &[], ttl(&o)).await.map_err(rpc_err)
    }

    async fn full_snapshot(
        &mut self,
        vote: VoteT,
        snapshot: SnapshotOf<TC, SnapFile>,
        cancel: impl std::future::Future<Output = ReplicationClosed> + Send + 'static,
        _option: RPCOption,
    ) -> Result<SnapshotResponse<TC>, StreamingError<TC>> {
        let path = snapshot.snapshot.path.clone();
        let bytes = match tokio::task::spawn_blocking(move || std::fs::read(&path)).await {
            Ok(Ok(b)) => b,
            Ok(Err(e)) => return Err(StreamingError::Network(NetworkError::new(&e))),
            Err(e) => return Err(StreamingError::Network(NetworkError::new(&io::Error::other(e)))),
        };
        let head = (vote, snapshot.meta.clone());
        let send = self.call::<_, SnapshotResponse<TC>>(4, &head, &bytes, SNAPSHOT_TTL);
        tokio::select! {
            r = send => r.map_err(stream_call_err),
            c = cancel => Err(StreamingError::Closed(c)),
        }
    }
}

fn stream_err(e: AppendError<TC>) -> StreamAppendError<TC> {
    match e {
        AppendError::Conflict { log_id, .. } => StreamAppendError::Conflict(log_id),
        AppendError::HigherVote(v) => StreamAppendError::HigherVote(v),
    }
}

/// What the listener needs: the raft, the store's identity, and where a received snapshot is
/// written.
#[derive(Clone)]
pub(crate) struct Serve {
    pub(crate) raft: openraft::Raft<TC, crate::sm::Sm>,
    pub(crate) store: [u8; 16],
    pub(crate) snaps: Arc<Snaps>,
    pub(crate) log: LogStore,
    pub(crate) refused: Arc<Refused>,
}

/// How long the leader's appends must fail in a row, each for entries this member lacks, before
/// the member says so. A leader that is only finding where this log ends takes a few messages.
const REFUSED_AFTER: Duration = Duration::from_secs(3);

/// Whether the leader takes this member for one that holds entries it does not: a voter started
/// on an emptied or an older folder. `openraft` sends such a member no entry, only heartbeats
/// that name the lost one, and says nothing; left alone, the member reads as a follower that
/// never moves.
#[derive(Default)]
pub(crate) struct Refused(Mutex<(Option<Instant>, Option<String>)>);

impl Refused {
    pub(crate) fn why(&self) -> Option<String> {
        self.0.lock().ok().and_then(|g| g.1.clone())
    }

    /// Notes one append's answer: `lost` is the leader and the entry it named, when this member
    /// refused the append because its log ends, at `last`, before that entry.
    fn note(&self, lost: Option<(u64, u64)>, last: Option<u64>) {
        let Ok(mut g) = self.0.lock() else { return };
        let Some((leader, named)) = lost else {
            *g = (None, None);
            return;
        };
        let since = *g.0.get_or_insert_with(Instant::now);
        if g.1.is_none() && since.elapsed() >= REFUSED_AFTER {
            let end = last.map(|l| format!("ends at {l}")).unwrap_or_else(|| "is empty".into());
            let why = format!(
                "this member's log {end}, and leader {leader} has it holding entry {named}: it lost entries it had acknowledged, and is sent none. \
                 To bring it back: start it on an empty folder under a new id, add that id as a learner, then replace the voters with the old id left out"
            );
            eprintln!("ng-member: refused by the leader: {why}");
            g.1 = Some(why);
        }
    }
}

/// Serves raft messages from peers on `ln` until the process ends.
pub(crate) async fn serve(s: Serve, ln: TcpListener) {
    loop {
        let (c, _) = match ln.accept().await {
            Ok(x) => x,
            Err(e) => {
                eprintln!("ng-member: the raft listener: {e}");
                tokio::time::sleep(Duration::from_millis(50)).await;
                continue;
            }
        };
        let _ = c.set_nodelay(true);
        let s = s.clone();
        tokio::spawn(async move {
            let _ = conn(s, c).await;
        });
    }
}

async fn conn(s: Serve, mut c: TcpStream) -> io::Result<()> {
    loop {
        let mut len = [0u8; 4];
        c.read_exact(&mut len).await?;
        let n = u32::from_le_bytes(len) as usize;
        if !(HEAD..=FRAME_MAX).contains(&n) {
            return Err(io::Error::other(format!("a frame of {n} bytes")));
        }
        let mut buf = vec![0u8; n];
        c.read_exact(&mut buf).await?;
        let resp = answer(&s, &buf).await?;
        c.write_all(&(resp.len() as u32).to_le_bytes()).await?;
        c.write_all(&resp).await?;
    }
}

/// One request's answer, as the JSON of `Result<T, String>`. An error of the frame itself ends
/// the connection.
async fn answer(s: &Serve, buf: &[u8]) -> io::Result<Vec<u8>> {
    let bad = |e: serde_json::Error| io::Error::other(e);
    let kind = buf[0];
    let store: [u8; 16] = buf[1..17].try_into().map_err(io::Error::other)?;
    let jl = u32::from_le_bytes(buf[17..21].try_into().map_err(io::Error::other)?) as usize;
    let Some(json) = buf.get(HEAD..HEAD + jl) else {
        return Err(io::Error::other("a frame shorter than its JSON"));
    };
    let raw = &buf[HEAD + jl..];
    if store != s.store {
        let r: Result<(), String> = Err(format!("this member is of store {}, the request names store {}", ng_sqlstate::hex(&s.store), ng_sqlstate::hex(&store)));
        return serde_json::to_vec(&r).map_err(bad);
    }
    match kind {
        1 => {
            let req: AppendEntriesRequest<TC> = serde_json::from_slice(json).map_err(bad)?;
            let (leader, named) = (seg_vote(&req.vote).node, req.prev_log_id.map(|l| l.index));
            let r: Result<StreamAppendResult<TC>, String> = s.raft.append_entries(req).await.map(|a| a.map_err(stream_err)).map_err(|e| e.to_string());
            match &r {
                Ok(Ok(_)) => s.refused.note(None, None),
                Ok(Err(StreamAppendError::Conflict(_))) => {
                    let last = s.log.last().map(|l| l.index).or(s.log.floor());
                    s.refused.note(named.filter(|n| last.is_none_or(|l| l < *n)).map(|n| (leader, n)), last);
                }
                Ok(Err(StreamAppendError::HigherVote(_))) | Err(_) => {}
            }
            serde_json::to_vec(&r).map_err(bad)
        }
        2 => {
            let req: VoteRequest<TC> = serde_json::from_slice(json).map_err(bad)?;
            serde_json::to_vec(&s.raft.vote(req).await.map_err(|e| e.to_string())).map_err(bad)
        }
        3 => {
            let req: VoteRequest<TC> = serde_json::from_slice(json).map_err(bad)?;
            serde_json::to_vec(&s.raft.pre_vote(req).await.map_err(|e| e.to_string())).map_err(bad)
        }
        4 => {
            let (vote, meta): (VoteT, SnapshotMetaOf<TC>) = serde_json::from_slice(json).map_err(bad)?;
            let r = install(s, vote, meta, raw.to_vec()).await;
            serde_json::to_vec(&r).map_err(bad)
        }
        k => Err(io::Error::other(format!("unknown message kind {k}"))),
    }
}

/// The install's first step (PLAN.md, "Snapshots"): the received file is written into `snap/`
/// as a snapshot this member made would be, with its sum, synced, and tested; only then is it
/// handed to `openraft`, whose call into the state machine writes the floor and then replaces
/// the database (`Sm::install_snapshot`).
async fn install(s: &Serve, vote: VoteT, meta: SnapshotMetaOf<TC>, bytes: Vec<u8>) -> Result<SnapshotResponse<TC>, String> {
    let Some(last) = meta.last_log_id else {
        return Err("a snapshot that names no entry".into());
    };
    let path = {
        // No snapshot is made while a received one is written.
        let _g = s.snaps.lock.lock().await;
        let (dir, store) = (s.snaps.dir.clone(), s.store);
        let (index, term) = (last.index, last.leader_id.term);
        tokio::task::spawn_blocking(move || ng_sqlstate::snap::receive(&dir, index, term, &bytes, store))
            .await
            .map_err(|e| e.to_string())?
            .map_err(|e| {
                eprintln!("ng-member: a received snapshot is refused: {e}");
                e
            })?
            .db
    };
    crate::pause("install-file");
    let snap = openraft::storage::Snapshot { meta, snapshot: SnapFile { path } };
    s.raft.install_full_snapshot(vote, snap).await.map_err(|e| e.to_string())
}
