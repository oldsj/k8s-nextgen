//! One store member: the only crate that names `openraft`. It adapts `ng-seglog` and
//! `ng-sqlstate` to `openraft`, holds the network, membership and timeouts, and implements
//! `Store`. Owned by track S.
//!
//! Slice S1 builds one voter: the log store with one write and one sync a group, the state
//! machine over the applier thread, a timeout on every write, and the reads. No `openraft` type
//! leaves this crate: `Member`, `MemberConfig`, `StartRefusal` and `MemberStatus` are its own,
//! and what is stored is in PLAN.md's encodings. More than one member, snapshots and the start
//! rules past the torn tail are S2 to S4.
#![forbid(unsafe_code)]

mod logstore;
mod net;
pub mod offline;
mod sm;
mod types;

use logstore::LogStore;
use ng_model::{Budget, Committed, Index, Proposal};
use ng_seglog::EntryKind;
use ng_sqlstate::{Db, DbError, OpenReadError, Readers, SqlReader};
use ng_storeapi::{Reader, Store, StoreError};
use openraft::async_runtime::WatchReceiver;
use openraft::error::{LinearizableReadError, RaftError};
use openraft::raft::ReadPolicy;
use openraft::{BasicNode, Config, ServerState, SnapshotPolicy};
use serde::Serialize;
use sm::{Sm, SmShared};
use std::collections::BTreeMap;
use std::fmt;
use std::fs::File;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};
use types::{Payload, TC};

/// The largest normal entry's payload: 8 MiB.
pub const MAX_PAYLOAD: usize = 8 << 20;

/// The Cargo features this member was built with, printed at start.
pub fn features() -> Vec<&'static str> {
    let mut v = Vec::new();
    if cfg!(feature = "break-ack-early") {
        v.push("break-ack-early");
    }
    v
}

/// How a member is run.
#[derive(Clone, Debug)]
pub struct MemberConfig {
    pub id: u64,
    /// The address other members reach it at; kept in the membership.
    pub addr: String,
    /// How long a commit waits for its apply before it answers `Unknown`.
    pub commit_timeout: Duration,
}

impl MemberConfig {
    pub fn new(id: u64, addr: impl Into<String>) -> MemberConfig {
        MemberConfig { id, addr: addr.into(), commit_timeout: Duration::from_secs(5) }
    }
}

/// Why a member did not start. A refused start has written nothing but the cut of a torn tail.
#[derive(Debug)]
pub enum StartRefusal {
    /// The log is damaged somewhere other than a torn tail.
    Damage { segment: String, offset: u64, why: String },
    /// The state database belongs to another store than the log.
    OtherStore { log: String, database: String },
    /// The log ends below the database's applied index.
    LogBehindDatabase { applied: u64, log_last: Option<u64> },
    /// The log's chain at the applied index is not the one the database recorded.
    ChainDiffers { index: u64 },
    Io(String),
    Database(String),
    Raft(String),
}

impl fmt::Display for StartRefusal {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            StartRefusal::Damage { segment, offset, why } => write!(f, "the log is damaged: {segment} at offset {offset}: {why}"),
            StartRefusal::OtherStore { log, database } => write!(f, "the log is store {log} and the state database is store {database}"),
            StartRefusal::LogBehindDatabase { applied, log_last } => match log_last {
                Some(l) => write!(f, "the log ends at {l}, below the state database's applied index {applied}"),
                None => write!(f, "the log is empty and the state database has applied through {applied}"),
            },
            StartRefusal::ChainDiffers { index } => write!(f, "the log's chain at {index} is not the one the state database recorded"),
            StartRefusal::Io(e) => write!(f, "{e}"),
            StartRefusal::Database(e) => write!(f, "the state database: {e}"),
            StartRefusal::Raft(e) => write!(f, "raft: {e}"),
        }
    }
}

/// What a member says about itself.
#[derive(Clone, Debug, Serialize)]
pub struct MemberStatus {
    pub id: u64,
    pub state: &'static str,
    pub leader: Option<u64>,
    pub term: u64,
    pub last_log: Option<u64>,
    pub committed: Option<u64>,
    pub applied: Option<u64>,
    /// The last entry Applied.
    pub change: u64,
    /// Leader, not halted, and every entry in its log applied.
    pub ready: bool,
    pub halted: Option<String>,
    /// Groups and entries written since start.
    pub groups: u64,
    pub entries: u64,
    pub features: Vec<&'static str>,
    /// The torn tail cut at start, if any.
    pub torn: Option<String>,
}

/// The settings PLAN.md says are set and not inherited ("openraft"). The test below fails if
/// one reads back otherwise.
pub(crate) fn raft_config() -> Result<Config, String> {
    let c = Config {
        cluster_name: "nextgen".to_string(),
        heartbeat_interval: 100,
        election_timeout_min: 300,
        election_timeout_max: 600,
        install_snapshot_timeout: 2000,
        snapshot_policy: SnapshotPolicy::LogsSinceLast(10_000),
        max_in_snapshot_log_to_keep: 1_000,
        enable_pre_vote: Some(true),
        ..Config::default()
    };
    c.validate().map_err(|e| e.to_string())
}

fn wall_ms() -> i64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_millis() as i64).unwrap_or(0)
}

/// The store's clock: commit time is the wall clock and running time a monotonic count, both
/// in milliseconds, and neither ever goes back, across restarts too.
struct Clock {
    last_time: i64,
    last_running: i64,
    base_running: i64,
    started: Instant,
}

impl Clock {
    fn peek(&self) -> (i64, i64) {
        let running = self.base_running + self.started.elapsed().as_millis() as i64;
        (wall_ms().max(self.last_time), running.max(self.last_running))
    }
    fn next(&mut self) -> (i64, i64) {
        let (t, r) = self.peek();
        self.last_time = t;
        self.last_running = r;
        (t, r)
    }
}

struct Inner {
    id: u64,
    addr: String,
    raft: openraft::Raft<TC, Sm>,
    sm: Arc<SmShared>,
    log: LogStore,
    readers: Arc<Readers>,
    clock: std::sync::Mutex<Clock>,
    /// Held from the stamp to the hand-off to `openraft`, so log order is stamp order.
    order: tokio::sync::Mutex<()>,
    commit_timeout: Duration,
    torn: Option<String>,
}

/// One store member.
#[derive(Clone)]
pub struct Member {
    inner: Arc<Inner>,
}

fn random_store_id() -> Result<[u8; 16], StartRefusal> {
    use std::io::Read;
    let mut b = [0u8; 16];
    File::open("/dev/urandom")
        .and_then(|mut f| f.read_exact(&mut b))
        .map_err(|e| StartRefusal::Io(format!("/dev/urandom: {e}")))?;
    Ok(b)
}

pub(crate) fn log_dir(dir: &Path) -> PathBuf {
    dir.join("log")
}

pub(crate) fn db_path(dir: &Path) -> PathBuf {
    dir.join("state.db")
}

/// The newest stamp in the log: the time and running time of its last normal entry.
fn last_stamp(l: &ng_seglog::Loaded) -> Result<(i64, i64), StartRefusal> {
    let Some(s) = l.slots.iter().rev().find(|s| s.kind == EntryKind::Normal) else {
        return Ok((0, 0));
    };
    let f = File::open(&l.path).map_err(|e| StartRefusal::Io(e.to_string()))?;
    let p = ng_seglog::read_payload(&f, s.off, s.len).map_err(|e| StartRefusal::Io(e.to_string()))?;
    ng_sqlstate::payload::stamp_of(&p).map_err(|why| StartRefusal::Damage {
        segment: l.path.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default(),
        offset: s.off,
        why,
    })
}

impl Member {
    /// Opens the member in `dir`, making its store when the folder holds no log. The log is
    /// read without writing first; a torn tail is cut; any other damage refuses the start.
    pub async fn open(dir: &Path, config: MemberConfig) -> Result<Member, StartRefusal> {
        let ld = log_dir(dir);
        let loaded = match ng_seglog::read(&ld) {
            Ok(Some(l)) => l,
            Ok(None) => ng_seglog::create(&ld, &random_store_id()?).map_err(|e| StartRefusal::Io(e.to_string()))?,
            Err(ng_seglog::OpenError::Damage(d)) => {
                return Err(StartRefusal::Damage { segment: d.segment, offset: d.offset, why: d.why });
            }
            Err(ng_seglog::OpenError::Io(e)) => return Err(StartRefusal::Io(e.to_string())),
        };
        let torn = match &loaded.torn {
            Some(t) => {
                ng_seglog::cut_torn(t).map_err(|e| StartRefusal::Io(e.to_string()))?;
                Some(format!("{} bytes at offset {}", t.bytes, t.offset))
            }
            None => None,
        };

        let db = match Db::open(&db_path(dir), loaded.store) {
            Ok(db) => db,
            Err(DbError::OtherStore { found }) => {
                return Err(StartRefusal::OtherStore { log: ng_sqlstate::hex(&loaded.store), database: ng_sqlstate::hex(&found) });
            }
            Err(e @ (DbError::Format(_) | DbError::Sql(_))) => return Err(StartRefusal::Database(e.to_string())),
        };
        let meta = db.meta().clone();
        if let Some((ai, at)) = meta.applied {
            let slot = ai.checked_sub(loaded.first).and_then(|i| loaded.slots.get(i as usize));
            match slot {
                Some(s) if s.term == at && meta.chain == Some(s.chain) => {}
                Some(_) => return Err(StartRefusal::ChainDiffers { index: ai }),
                None => return Err(StartRefusal::LogBehindDatabase { applied: ai, log_last: loaded.last().map(|l| l.index) }),
            }
        }
        let (lt, lr) = last_stamp(&loaded)?;
        let clock = Clock {
            last_time: lt.max(meta.time),
            last_running: lr.max(meta.running),
            base_running: lr.max(meta.running),
            started: Instant::now(),
        };

        let readers = Arc::new(Readers::open(&db_path(dir), 4).map_err(StartRefusal::Database)?);
        let log = LogStore::start(&loaded).map_err(|e| StartRefusal::Io(e.to_string()))?;
        let sm = Sm::start(db, log.clone()).map_err(StartRefusal::Database)?;
        let shared = sm.shared.clone();
        let cfg = Arc::new(raft_config().map_err(StartRefusal::Raft)?);
        let raft = openraft::Raft::new(config.id, cfg, net::NoPeers, log.clone(), sm)
            .await
            .map_err(|e| StartRefusal::Raft(e.to_string()))?;
        Ok(Member {
            inner: Arc::new(Inner {
                id: config.id,
                addr: config.addr,
                raft,
                sm: shared,
                log,
                readers,
                clock: std::sync::Mutex::new(clock),
                order: tokio::sync::Mutex::new(()),
                commit_timeout: config.commit_timeout,
                torn,
            }),
        })
    }

    /// Makes this member the store's only voter. `false` when the store was already made.
    pub async fn init(&self) -> Result<bool, String> {
        let r = &self.inner.raft;
        if r.is_initialized().await.map_err(|e| e.to_string())? {
            return Ok(false);
        }
        let mut nodes = BTreeMap::new();
        nodes.insert(self.inner.id, BasicNode::new(&self.inner.addr));
        r.initialize(nodes).await.map_err(|e| e.to_string())?;
        Ok(true)
    }

    /// Why the member halted, if it did. A halted member answers every commit `Stopped`.
    pub fn halted(&self) -> Option<String> {
        self.inner.sm.halted()
    }

    pub fn status(&self) -> MemberStatus {
        let i = &self.inner;
        let (state, leader, term, committed) = {
            let m = i.raft.metrics();
            let m = m.borrow_watched();
            let state = match m.state {
                ServerState::Learner => "learner",
                ServerState::Follower => "follower",
                ServerState::Candidate => "candidate",
                ServerState::Leader => "leader",
                ServerState::Shutdown => "shutdown",
            };
            (state, m.current_leader, m.current_term, m.cluster_committed.map(|c| c.index))
        };
        let halted = i.sm.halted();
        let last_log = i.log.last().map(|l| l.index);
        let applied = i.sm.applied_index();
        MemberStatus {
            id: i.id,
            state,
            leader,
            term,
            last_log,
            committed,
            applied,
            change: i.sm.change.load(std::sync::atomic::Ordering::Acquire),
            ready: state == "leader" && leader == Some(i.id) && halted.is_none() && last_log.is_some() && applied == last_log,
            halted,
            groups: i.log.stats.groups.load(std::sync::atomic::Ordering::Relaxed),
            entries: i.log.stats.entries.load(std::sync::atomic::Ordering::Relaxed),
            features: features(),
            torn: i.torn.clone(),
        }
    }

    /// The digest of the state at the newest applied index: (index, SHA-256).
    pub async fn digest(&self) -> Result<(u64, [u8; 32]), String> {
        let readers = self.inner.readers.clone();
        tokio::task::spawn_blocking(move || {
            let b = Budget { caller: ng_model::Caller::System, millis: 60_000 };
            let r = readers.reader(None, &b).map_err(|e| format!("{e:?}"))?;
            let d = r.digest().map_err(|e| format!("{e:?}"))?;
            Ok((r.point().index.0, d.0))
        })
        .await
        .map_err(|e| e.to_string())?
    }

    pub async fn shutdown(&self) {
        let _ = self.inner.raft.shutdown().await;
    }

    async fn reader(&self, at: Option<u64>, b: Budget) -> Result<SqlReader, StoreError> {
        let readers = self.inner.readers.clone();
        let r = tokio::task::spawn_blocking(move || readers.reader(at, &b)).await.map_err(|_| StoreError::Stopped)?;
        r.map_err(|e| match e {
            OpenReadError::Busy => StoreError::Busy,
            OpenReadError::NotYet { .. } => StoreError::NotYet,
            OpenReadError::Engine(why) => {
                eprintln!("ng-member: a reader did not open: {why}");
                StoreError::Busy
            }
        })
    }
}

impl Store for Member {
    type Reader = SqlReader;

    async fn commit(&self, p: Proposal) -> Result<Committed, StoreError> {
        let i = &self.inner;
        if i.sm.halted().is_some() {
            return Err(StoreError::Stopped);
        }
        let order = i.order.lock().await;
        let (time, running) = i.clock.lock().map_err(|_| StoreError::Stopped)?.next();
        let bytes = ng_sqlstate::payload::encode(ng_sqlstate::RELEASE, time, running, &p).map_err(|e| {
            eprintln!("ng-member: a proposal did not encode: {e}");
            StoreError::Stopped
        })?;
        if bytes.len() > MAX_PAYLOAD {
            return Err(StoreError::TooLarge);
        }
        if cfg!(feature = "break-ack-early") {
            // The break of PLAN.md's slice S1: the answer before the apply.
            i.raft.client_write_ff(Payload(bytes), None).await.map_err(|_| StoreError::Stopped)?;
            drop(order);
            return Ok(Committed {
                index: Index(0),
                time,
                running,
                verdict: ng_model::Verdict::Applied,
                reply: p.request.map(|r| r.reply),
            });
        }
        let (responder, rx) = openraft::impls::ProgressResponder::complete_only();
        i.raft.client_write_ff(Payload(bytes), Some(responder)).await.map_err(|_| StoreError::Stopped)?;
        drop(order);
        match tokio::time::timeout(i.commit_timeout, rx).await {
            Err(_) => Err(StoreError::Unknown),
            Ok(Err(_)) => Err(if i.sm.halted().is_some() { StoreError::Stopped } else { StoreError::Unknown }),
            Ok(Ok(Ok(resp))) => Ok(resp.data),
            Ok(Ok(Err(e))) => Err(match e {
                openraft::error::ClientWriteError::ForwardToLeader(f) => StoreError::NotLeader { leader: f.leader_id },
                openraft::error::ClientWriteError::LogEntryDiscarded(_) => StoreError::Unknown,
                openraft::error::ClientWriteError::ChangeMembershipError(_) => StoreError::Unknown,
                // No write here names a precondition; were one refused, nothing was appended.
                openraft::error::ClientWriteError::PreconditionFailed(_) => StoreError::NotLeader { leader: None },
            }),
        }
    }

    async fn read_latest(&self, b: Budget) -> Result<SqlReader, StoreError> {
        let i = &self.inner;
        if i.sm.halted().is_some() {
            return Err(StoreError::Stopped);
        }
        match tokio::time::timeout(i.commit_timeout, i.raft.ensure_linearizable(ReadPolicy::ReadIndex)).await {
            Err(_) => return Err(StoreError::Busy),
            Ok(Ok(_)) => {}
            Ok(Err(RaftError::APIError(LinearizableReadError::ForwardToLeader(f)))) => {
                return Err(StoreError::NotLeader { leader: f.leader_id });
            }
            Ok(Err(RaftError::APIError(LinearizableReadError::QuorumNotEnough(_)))) => {
                return Err(StoreError::NotLeader { leader: None });
            }
            Ok(Err(RaftError::Fatal(_))) => return Err(StoreError::Stopped),
        }
        self.reader(None, b).await
    }

    async fn read_at(&self, at: Index, b: Budget) -> Result<SqlReader, StoreError> {
        if self.inner.sm.halted().is_some() {
            return Err(StoreError::Stopped);
        }
        self.reader(Some(at.0), b).await
    }

    fn now(&self) -> (i64, i64) {
        self.inner.clock.lock().map(|c| c.peek()).unwrap_or((0, 0))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::any::TypeId;

    /// PLAN.md, "openraft": the settings that are set and not inherited.
    #[test]
    fn settings_are_set_not_inherited() {
        let c = raft_config().expect("the settings validate");
        assert_eq!(c.enable_pre_vote, Some(true), "pre-vote");
        assert_eq!(c.heartbeat_interval, 100, "heartbeat");
        assert_eq!(c.election_timeout_min, 300, "election timeout, low end");
        assert_eq!(c.election_timeout_max, 600, "election timeout, high end");
        assert_eq!(c.snapshot_policy, SnapshotPolicy::LogsSinceLast(10_000), "snapshot policy");
        assert_eq!(c.max_in_snapshot_log_to_keep, 1_000, "entries kept behind a snapshot");
        assert_eq!(c.install_snapshot_timeout, 2000, "install snapshot timeout");
        assert_eq!(
            TypeId::of::<<TC as openraft::RaftTypeConfig>::LeaderId>(),
            TypeId::of::<openraft::impls::leader_id_std::LeaderId<u64, u64>>(),
            "the leader id is the standard Raft form: a vote is a term and a node"
        );
    }

    #[test]
    fn membership_payload_round_trips() {
        let mut nodes = BTreeMap::new();
        nodes.insert(1u64, BasicNode::new("127.0.0.1:47800"));
        let m = types::decode_membership(&types::encode_membership(
            &openraft::Membership::new(vec![[1u64].into_iter().collect()], nodes).expect("a membership"),
        ))
        .expect("decodes");
        assert_eq!(types::encode_membership(&m), {
            let mut v = vec![1u8];
            v.extend_from_slice(br#"{"configs":[[1]],"nodes":{"1":"127.0.0.1:47800"}}"#);
            v
        });
    }
}
