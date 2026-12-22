//! Raft messages between members: length-prefixed frames over TCP, one request at a time on a
//! connection, a connection per peer kept open and dropped on any error.
//!
//!   request:  length u32 LE of the rest, kind u8, JSON length u32 LE, JSON, raw bytes
//!   response: length u32 LE, JSON of Result<T, String>
//!
//! Kinds: 1 append entries, 2 vote, 3 pre-vote, 4 full snapshot (JSON is the vote and the
//! snapshot's metadata; the raw bytes are the snapshot, a SQLite database file).

use crate::store::{Sm, SnapT, TC, VoteT};
use openraft::alias::SnapshotMetaOf;
use openraft::errors::{NetworkError, RPCError, ReplicationClosed, StreamingError, Unreachable};
use openraft::network::{RPCOption, RaftNetworkFactory, RaftNetworkV2};
use openraft::raft::{AppendEntriesRequest, AppendError, AppendResult, SnapshotResponse, StreamAppendError, StreamAppendResult, VoteRequest, VoteResponse};
use serde::Serialize;
use serde::de::DeserializeOwned;
use std::collections::HashMap;
use std::io;
use std::sync::Arc;
use std::time::Duration;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream};

pub const RAFT_PORT: u16 = 7001;

#[derive(Clone)]
pub struct Net {
    pub peers: Arc<HashMap<u64, String>>, // id -> IP address
}

impl RaftNetworkFactory<TC> for Net {
    type Network = Peer;
    async fn new_client(&mut self, target: u64, _node: &openraft::EmptyNode) -> Peer {
        let addr = self.peers.get(&target).map(|ip| format!("{ip}:{RAFT_PORT}")).unwrap_or_default();
        Peer { addr, conn: None }
    }
}

pub struct Peer {
    addr: String,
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
        let s = self.conn.as_mut().unwrap();
        s.write_all(frame).await.map_err(CallError::Io)?;
        let mut len = [0u8; 4];
        s.read_exact(&mut len).await.map_err(CallError::Io)?;
        let mut buf = vec![0u8; u32::from_le_bytes(len) as usize];
        s.read_exact(&mut buf).await.map_err(CallError::Io)?;
        Ok(buf)
    }

    async fn call<Q: Serialize, R: DeserializeOwned>(&mut self, kind: u8, req: &Q, raw: &[u8], ttl: Duration) -> Result<R, CallError> {
        let json = serde_json::to_vec(req).map_err(|e| CallError::Io(io::Error::other(e)))?;
        let mut frame = Vec::with_capacity(9 + json.len() + raw.len());
        frame.extend_from_slice(&((5 + json.len() + raw.len()) as u32).to_le_bytes());
        frame.push(kind);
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

fn ttl(o: &RPCOption) -> Duration {
    o.hard_ttl().max(Duration::from_millis(200))
}

impl RaftNetworkV2<TC> for Peer {
    type SnapshotData = Vec<u8>;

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
        snapshot: SnapT,
        cancel: impl std::future::Future<Output = ReplicationClosed> + Send + 'static,
        _o: RPCOption,
    ) -> Result<SnapshotResponse<TC>, StreamingError<TC>> {
        let head = (vote, snapshot.meta.clone());
        let send = self.call::<_, SnapshotResponse<TC>>(4, &head, &snapshot.snapshot, Duration::from_secs(120));
        tokio::select! {
            r = send => r.map_err(|e| match rpc_err(e) {
                RPCError::Unreachable(u) => StreamingError::Unreachable(u),
                RPCError::Network(n) => StreamingError::Network(n),
                other => StreamingError::Network(NetworkError::new(&io::Error::other(other.to_string()))),
            }),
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

/// Serves Raft messages from peers on addr.
pub async fn serve(raft: openraft::Raft<TC, Sm>, addr: String) -> io::Result<()> {
    let ln = TcpListener::bind(&addr).await?;
    loop {
        let (s, _) = ln.accept().await?;
        let _ = s.set_nodelay(true);
        let raft = raft.clone();
        tokio::spawn(async move {
            let _ = conn(raft, s).await;
        });
    }
}

async fn conn(raft: openraft::Raft<TC, Sm>, mut s: TcpStream) -> io::Result<()> {
    loop {
        let mut len = [0u8; 4];
        s.read_exact(&mut len).await?;
        let mut buf = vec![0u8; u32::from_le_bytes(len) as usize];
        s.read_exact(&mut buf).await?;
        let kind = buf[0];
        let jl = u32::from_le_bytes(buf[1..5].try_into().unwrap()) as usize;
        let json = &buf[5..5 + jl];
        let bad = |e: serde_json::Error| io::Error::other(e);
        let resp = match kind {
            1 => {
                let req: AppendEntriesRequest<TC> = serde_json::from_slice(json).map_err(bad)?;
                let r: Result<StreamAppendResult<TC>, String> = raft.append_entries(req).await.map(|a| a.map_err(stream_err)).map_err(|e| e.to_string());
                serde_json::to_vec(&r)
            }
            2 => {
                let req: VoteRequest<TC> = serde_json::from_slice(json).map_err(bad)?;
                serde_json::to_vec(&raft.vote(req).await.map_err(|e| e.to_string()))
            }
            3 => {
                let req: VoteRequest<TC> = serde_json::from_slice(json).map_err(bad)?;
                serde_json::to_vec(&raft.pre_vote(req).await.map_err(|e| e.to_string()))
            }
            4 => {
                let (vote, meta): (VoteT, SnapshotMetaOf<TC>) = serde_json::from_slice(json).map_err(bad)?;
                let snap = SnapT { meta, snapshot: buf[5 + jl..].to_vec() };
                serde_json::to_vec(&raft.install_full_snapshot(vote, snap).await.map_err(|e| e.to_string()))
            }
            k => return Err(io::Error::other(format!("unknown message kind {k}"))),
        }
        .map_err(bad)?;
        s.write_all(&(resp.len() as u32).to_le_bytes()).await?;
        s.write_all(&resp).await?;
    }
}
