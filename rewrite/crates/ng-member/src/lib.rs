//! One store member: the only crate that names `openraft`. It adapts `ng-seglog` and
//! `ng-sqlstate` to `openraft`, holds the network, membership and timeouts, and implements
//! `Store`. Owned by track S.
//!
//! Slice S1 built one voter: the log store with one write and one sync a group, the state
//! machine over the applier thread, a timeout on every write, and the reads. Slice S2 builds the
//! start rules of ADR 0009 as PLAN.md restates them: the start decides from a read-only pass of
//! the log and the database and writes nothing before it has accepted the store; the database
//! is trusted only after a clean stop it can verify, and otherwise removed and applied again
//! from the log. Slice S3 builds snapshots and the cut: a snapshot file every 10,000 entries or
//! when asked, two kept, the floor record synced before any segment moves to history, and a
//! start after an unclean stop that rebuilds the database from the newest whole snapshot plus
//! the log, falling back to the older one when the newest fails its test. No `openraft` type
//! leaves this crate: `Member`, `MemberConfig`, `StartRefusal` and `MemberStatus` are its own,
//! and what is stored is in PLAN.md's encodings. More than one member is S4.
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
use ng_sqlstate::snap::{self, SnapName};
use sm::{Sm, SmShared, Snaps};
use std::collections::BTreeMap;
use std::fmt;
use std::fs::File;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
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
    if cfg!(feature = "break-trust-db") {
        v.push("break-trust-db");
    }
    if cfg!(feature = "break-no-sync") {
        v.push("break-no-sync");
    }
    if cfg!(feature = "break-snapshot-sum") {
        v.push("break-snapshot-sum");
    }
    v
}

/// A pause point for the fault script. When the environment's `NG_PAUSE` names `point` (a
/// comma-separated list), the thread that reaches it says so on standard error and sleeps until
/// the process is killed. The points: `snapshot-copied`, `snapshot-renamed`, `snapshot-summed`,
/// `cut-floor-synced` and `cut-moved`.
pub(crate) fn pause(point: &str) {
    static WANT: std::sync::OnceLock<Vec<String>> = std::sync::OnceLock::new();
    let want = WANT.get_or_init(|| std::env::var("NG_PAUSE").map(|v| v.split(',').map(str::to_string).collect()).unwrap_or_default());
    if want.iter().any(|w| w == point) {
        eprintln!("ng-member: paused at {point}");
        loop {
            std::thread::sleep(Duration::from_secs(3600));
        }
    }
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

/// Why a member did not start. A refused start has written nothing.
#[derive(Debug)]
pub enum StartRefusal {
    /// The log is damaged somewhere other than a torn tail.
    Damage { segment: String, offset: u64, why: String },
    /// The folder holds a state database or a clean-stop marker and no log.
    NoLog { found: String },
    /// The state database or the marker belongs to another store than the log.
    OtherStore { log: String, database: String },
    /// The log ends below an index that `by` shows it reached: the clean-stop marker's applied
    /// index, the database's applied index, or the log's own commit.
    LogEndsEarly { reach: u64, by: &'static str, log_last: Option<u64> },
    /// The log's chain at the applied index is not the one the trusted database recorded.
    ChainDiffers { index: u64 },
    /// The database's stamp names a release above this one.
    HigherRelease { stamp: u32 },
    /// The database must be rebuilt, the log starts above index 0, and no snapshot the log
    /// reaches back to passed its test.
    NoSnapshot { first: u64, why: String },
    Io(String),
    Database(String),
    Raft(String),
}

impl fmt::Display for StartRefusal {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            StartRefusal::Damage { segment, offset, why } => write!(f, "the log is damaged: {segment} at offset {offset}: {why}"),
            StartRefusal::NoLog { found } => write!(f, "the folder holds {found} and no log"),
            StartRefusal::OtherStore { log, database } => write!(f, "the log is store {log} and the state database is store {database}"),
            StartRefusal::LogEndsEarly { reach, by, log_last } => match log_last {
                Some(l) => write!(f, "the log ends at {l}, below {by} {reach}"),
                None => write!(f, "the log is empty, below {by} {reach}"),
            },
            StartRefusal::ChainDiffers { index } => write!(f, "the log's chain at {index} is not the one the state database recorded"),
            StartRefusal::NoSnapshot { first, why } => {
                write!(f, "the log starts at {first} and no snapshot it reaches back to passed its test: {why}")
            }
            StartRefusal::HigherRelease { stamp } => {
                write!(f, "the state database was last applied by release {stamp}, above this release {}", ng_sqlstate::RELEASE)
            }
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
    /// How the start went: whether the database was trusted or applied again, and why, and how
    /// long each phase took.
    pub start: String,
    pub segments: u64,
    pub rolls: u64,
    pub stopping: bool,
    /// The newest whole snapshot, INDEX-TERM.
    pub snapshot: Option<String>,
    /// Snapshots made since start.
    pub snapshots: u64,
    /// The newest floor synced.
    pub floor: Option<u64>,
    /// Segments moved to history since start.
    pub moved: u64,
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
    start: String,
    dir: PathBuf,
    stopper: sm::Stopper,
    stopping: AtomicBool,
    snaps: Arc<Snaps>,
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

pub(crate) fn marker_path(dir: &Path) -> PathBuf {
    dir.join("state.clean")
}

pub(crate) fn snap_dir(dir: &Path) -> PathBuf {
    dir.join("snap")
}

/// The newest stamp in the log: the time and running time of its last normal entry.
fn last_stamp(l: &ng_seglog::Loaded) -> Result<(i64, i64), StartRefusal> {
    let Some(s) = l.slots.iter().rev().find(|s| s.kind == EntryKind::Normal) else {
        return Ok((0, 0));
    };
    let seg = l.segments.iter().find(|g| g.seq == s.seg).ok_or_else(|| StartRefusal::Io(format!("segment {} is not in the log", s.seg)))?;
    let f = File::open(&seg.path).map_err(|e| StartRefusal::Io(e.to_string()))?;
    let p = ng_seglog::read_payload(&f, s.off, s.len).map_err(|e| StartRefusal::Io(e.to_string()))?;
    ng_sqlstate::payload::stamp_of(&p).map_err(|why| StartRefusal::Damage { segment: ng_seglog::segment_name(s.seg), offset: s.off, why })
}

/// What the read-only pass decided about the database.
enum Trust {
    /// Trusted: opened as it is.
    Kept,
    /// Removed and applied again from the log, for this reason.
    Rebuilt(String),
    /// A new store: nothing was there.
    New,
}

fn io(e: impl fmt::Display) -> StartRefusal {
    StartRefusal::Io(e.to_string())
}

/// The evidence of the read-only pass, tested before anything is written. `Ok` says whether the
/// database is trusted.
fn decide(l: &ng_seglog::Loaded, p: &ng_sqlstate::Probe, db: &Path, snaps: &[SnapName]) -> Result<Trust, StartRefusal> {
    let log_store = ng_sqlstate::hex(&l.store);
    let marker = match &p.marker {
        Some(Ok(m)) => Some(m),
        Some(Err(_)) | None => None,
    };
    let meta = match &p.meta {
        Some(Ok(m)) => Some(m),
        Some(Err(_)) | None => None,
    };
    if let Some(m) = marker
        && m.store != l.store
    {
        return Err(StartRefusal::OtherStore { log: log_store, database: ng_sqlstate::hex(&m.store) });
    }
    if let Some(m) = meta {
        if m.store != l.store {
            return Err(StartRefusal::OtherStore { log: log_store, database: ng_sqlstate::hex(&m.store) });
        }
        if m.stamp_release > ng_sqlstate::RELEASE {
            return Err(StartRefusal::HigherRelease { stamp: m.stamp_release });
        }
    }
    // How far the log is known to have reached. The database's applied index is read from its
    // main file without the write-ahead log: after an unclean stop that is the last checkpoint's.
    let last = l.last().map(|x| x.index);
    let evidence = [
        (marker.and_then(|m| m.applied).map(|(i, _)| i), "the clean-stop marker's applied index"),
        (meta.and_then(|m| m.applied).map(|(i, _)| i), "the state database's applied index"),
        (l.commit.map(|c| c.index), "the log's own commit"),
        // A snapshot is made only of entries applied, so the log reached its index.
        (snaps.first().map(|s| s.index), "the newest snapshot's index"),
    ];
    for (reach, by) in evidence {
        if let Some(reach) = reach
            && last.is_none_or(|x| x < reach)
        {
            return Err(StartRefusal::LogEndsEarly { reach, by, log_last: last });
        }
    }
    if cfg!(feature = "break-trust-db") {
        // The break of PLAN.md's slice S2: the database is trusted after any stop.
        return Ok(if p.exists { Trust::Kept } else { Trust::Rebuilt("no database".into()) });
    }
    match ng_sqlstate::trust(db, p) {
        Ok(m) => {
            if let Some((ai, at)) = m.applied {
                match l.chain_at(ai) {
                    Some((term, chain)) if term == at && m.chain == Some(chain) => {}
                    Some(_) | None => return Err(StartRefusal::ChainDiffers { index: ai }),
                }
            }
            Ok(Trust::Kept)
        }
        Err(why) => Ok(Trust::Rebuilt(why)),
    }
}

/// What an untrusted database is rebuilt from.
enum Source {
    /// The newest snapshot that passed its test, plus the log after it.
    Snapshot(SnapName),
    /// The log alone, from index 0.
    Log,
}

/// Chooses what an untrusted database is rebuilt from, reading and hashing without writing: the
/// newest snapshot that passes its test (its sum, its `meta`, its chain the log's at its index)
/// and that the log reaches back to; else the log alone when it starts at 0. Returns the
/// snapshots that failed, each with why, to be set aside once the start is accepted.
fn choose(l: &ng_seglog::Loaded, snaps: &[SnapName]) -> Result<(Source, Vec<(SnapName, String)>), StartRefusal> {
    let mut failed = Vec::new();
    let mut unreached = Vec::new();
    for s in snaps.iter().filter(|s| s.sum.is_some()) {
        if s.index.saturating_add(1) < l.first {
            unreached.push(format!("snapshot {} is below the log's first entry {}", s.name(), l.first));
            continue;
        }
        let tested = snap::check(s, l.store).and_then(|m| match l.chain_at(s.index) {
            Some((term, chain)) if term == s.term && m.chain == Some(chain) => Ok(()),
            Some(_) => Err(format!("its chain is not the log's at {}", s.index)),
            None => Err(format!("the log does not hold its index {}", s.index)),
        });
        match tested {
            Ok(()) => return Ok((Source::Snapshot(s.clone()), failed)),
            Err(why) => failed.push((s.clone(), why)),
        }
    }
    if l.first == 0 {
        return Ok((Source::Log, failed));
    }
    let mut why: Vec<String> = failed.iter().map(|(s, w)| format!("snapshot {}: {w}", s.name())).collect();
    why.extend(unreached);
    if why.is_empty() {
        why.push("there is none".into());
    }
    Err(StartRefusal::NoSnapshot { first: l.first, why: why.join("; ") })
}

/// The times of a start's phases.
struct Phases {
    started: Instant,
    last: Instant,
    marks: Vec<String>,
}

impl Phases {
    fn new() -> Phases {
        let now = Instant::now();
        Phases { started: now, last: now, marks: Vec::new() }
    }
    fn mark(&mut self, what: &str) {
        let now = Instant::now();
        self.marks.push(format!("{what} {} ms", now.duration_since(self.last).as_millis()));
        self.last = now;
    }
    fn total(&self) -> u128 {
        self.started.elapsed().as_millis()
    }
}

impl Member {
    /// Opens the member in `dir`, making its store when the folder holds nothing. The start
    /// reads the log, the database and the snapshots without writing and decides: a refusal has
    /// written nothing. Only once it has accepted the store does it write: the marker removed, a
    /// torn tail cut, snapshots that failed their test set aside, and an untrusted database
    /// removed and rebuilt from the newest snapshot that passed plus the log, or from the log.
    pub async fn open(dir: &Path, config: MemberConfig) -> Result<Member, StartRefusal> {
        let mut ph = Phases::new();
        let (ld, dbp, mk, sd) = (log_dir(dir), db_path(dir), marker_path(dir), snap_dir(dir));
        // The read-only pass.
        let read = match ng_seglog::read(&ld) {
            Ok(r) => r,
            Err(ng_seglog::OpenError::Damage(d)) => return Err(StartRefusal::Damage { segment: d.segment, offset: d.offset, why: d.why }),
            Err(ng_seglog::OpenError::Io(e)) => return Err(io(e)),
        };
        ph.mark("log read");
        let probe = ng_sqlstate::probe(&dbp, &mk);
        let snaps = snap::list(&sd).map_err(io)?;
        let trust = match &read {
            Some(l) => decide(l, &probe, &dbp, &snaps)?,
            None if probe.anything() || !snaps.is_empty() => {
                let found = [
                    (probe.exists, "a state database"),
                    (probe.wal_bytes.is_some(), "a write-ahead log"),
                    (probe.marker.is_some(), "a clean-stop marker"),
                    (!snaps.is_empty(), "snapshots"),
                ]
                    .iter()
                    .filter(|(b, _)| *b)
                    .map(|(_, w)| *w)
                    .collect::<Vec<_>>()
                    .join(" and ");
                return Err(StartRefusal::NoLog { found });
            }
            None => Trust::New,
        };
        let (source, damaged) = match (&trust, &read) {
            (Trust::Rebuilt(_), Some(l)) => {
                let (s, d) = choose(l, &snaps)?;
                (Some(s), d)
            }
            (Trust::Rebuilt(_) | Trust::Kept | Trust::New, _) => (None, Vec::new()),
        };
        ph.mark("database tested");

        // Accepted: from here on the start writes.
        ng_sqlstate::remove_marker(&mk).map_err(io)?;
        let loaded = match read {
            Some(l) => l,
            None => ng_seglog::create(&ld, &random_store_id()?).map_err(io)?,
        };
        let torn = match &loaded.torn {
            Some(t) => {
                ng_seglog::cut_torn(t).map_err(io)?;
                Some(format!("{} bytes at offset {} of {}", t.bytes, t.offset, t.segment.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default()))
            }
            None => None,
        };
        ng_seglog::remove_leftovers(&ld).map_err(io)?;
        let mut aside = String::new();
        for (s, why) in &damaged {
            snap::set_aside(&sd, s).map_err(io)?;
            aside.push_str(&format!("; snapshot {} set aside: {why}", s.name()));
        }
        snap::remove(&sd, &snap::leftovers(&sd).map_err(io)?).map_err(io)?;
        let how = match (&trust, &source) {
            (Trust::Kept, _) => "the database was trusted".to_string(),
            (Trust::New, _) => "a new store".to_string(),
            (Trust::Rebuilt(why), Some(Source::Snapshot(s))) => {
                ng_sqlstate::remove_database(&dbp).map_err(io)?;
                snap::restore(s, &dbp).map_err(io)?;
                format!("the database is rebuilt from snapshot {} and the log: {why}{aside}", s.name())
            }
            (Trust::Rebuilt(why), Some(Source::Log) | None) => {
                ng_sqlstate::remove_database(&dbp).map_err(io)?;
                format!("the database is applied again from the log: {why}{aside}")
            }
        };

        let mut db = match Db::open(&dbp, loaded.store) {
            Ok(db) => db,
            Err(DbError::OtherStore { found }) => {
                return Err(StartRefusal::OtherStore { log: ng_sqlstate::hex(&loaded.store), database: ng_sqlstate::hex(&found) });
            }
            Err(e @ (DbError::Format(_) | DbError::Sql(_))) => return Err(StartRefusal::Database(e.to_string())),
        };
        // The store replays the entries at or below the floor that the database has not
        // applied: `openraft` serves none of them.
        let mut replayed = 0;
        if let Some((f, _)) = loaded.floor {
            let from = db.meta().applied.map(|(i, _)| i + 1).unwrap_or(0);
            if from <= f.index {
                replayed = offline::replay(&mut db, &loaded, from, f.index + 1).map_err(StartRefusal::Database)?;
            }
        }
        let meta = db.meta().clone();
        let (lt, lr) = last_stamp(&loaded)?;
        let clock = Clock {
            last_time: lt.max(meta.time),
            last_running: lr.max(meta.running),
            base_running: lr.max(meta.running),
            started: Instant::now(),
        };
        ph.mark(&format!("opened ({replayed} replayed to the floor)"));

        let current = sm::newest_in(&sd).map_err(StartRefusal::Database)?;
        let kept = snap::list(&sd).map_err(io)?.into_iter().filter(|s| s.sum.is_some()).collect::<Vec<_>>();
        let snaps = Arc::new(Snaps {
            db: dbp.clone(),
            dir: sd,
            current: std::sync::Mutex::new(current),
            lock: tokio::sync::Mutex::new(()),
            made: std::sync::atomic::AtomicU64::new(0),
        });
        let readers = Arc::new(Readers::open(&dbp, 4).map_err(StartRefusal::Database)?);
        let log = LogStore::start(&loaded, kept.get(1).map(|s| s.index)).map_err(io)?;
        let sm = Sm::start(db, log.clone(), snaps.clone()).map_err(StartRefusal::Database)?;
        let shared = sm.shared.clone();
        let stopper = sm.stopper();
        let cfg = Arc::new(raft_config().map_err(StartRefusal::Raft)?);
        // `openraft` applies again here every committed entry the database has not.
        let raft = openraft::Raft::new(config.id, cfg, net::NoPeers, log.clone(), sm)
            .await
            .map_err(|e| StartRefusal::Raft(e.to_string()))?;
        ph.mark("raft started");
        let start = format!(
            "{how}; {} entries in {} segments ({} bytes); {}; {} ms",
            loaded.slots.len(),
            loaded.segments.len(),
            loaded.bytes,
            ph.marks.join(", "),
            ph.total()
        );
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
                start,
                dir: dir.to_path_buf(),
                stopper,
                stopping: AtomicBool::new(false),
                snaps,
            }),
        })
    }

    /// The clean stop: no commit is taken after it starts; `openraft` is shut down, the log is
    /// flushed, and the applier checkpoints the whole write-ahead log, closes the database,
    /// syncs it and writes the clean-stop marker. An error leaves no marker, and the next start
    /// applies the log again.
    pub async fn stop(&self) -> Result<String, String> {
        let i = &self.inner;
        i.stopping.store(true, Ordering::Release);
        // No commit is between its stamp and `openraft` while the order lock is held.
        let _order = i.order.lock().await;
        i.raft.shutdown().await.map_err(|e| format!("raft: {e}"))?;
        // No snapshot is being made, and none starts, while the applier closes the database.
        let _snap = i.snaps.lock.lock().await;
        i.log.flush().await.map_err(|e| format!("the log: {e}"))?;
        let m = i.stopper.stop(marker_path(&i.dir)).await?;
        Ok(format!(
            "clean stop: applied={} size={} sha256={}",
            m.applied.map(|(x, t)| format!("{x}/{t}")).unwrap_or_else(|| "-".into()),
            m.size,
            ng_sqlstate::hex(&m.sha256)
        ))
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

    /// Asks for a snapshot now. It is made off the applier; `status` shows it once it is whole.
    pub async fn snapshot_now(&self) -> Result<(), String> {
        self.inner.raft.trigger().snapshot().await.map_err(|e| e.to_string())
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
            start: i.start.clone(),
            segments: i.log.segments(),
            rolls: i.log.stats.rolls.load(std::sync::atomic::Ordering::Relaxed),
            stopping: i.stopping.load(Ordering::Acquire),
            snapshot: i.snaps.newest(),
            snapshots: i.snaps.made.load(Ordering::Relaxed),
            floor: i.log.floor(),
            moved: i.log.stats.moved.load(Ordering::Relaxed),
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
        let r = tokio::task::spawn_blocking(move || readers.reader(at, &b)).await.map_err(|e| StoreError::Engine(format!("a reader's task: {e}")))?;
        r.map_err(|e| match e {
            OpenReadError::Busy => StoreError::Busy,
            OpenReadError::NotYet { .. } => StoreError::NotYet,
            OpenReadError::Engine(why) => {
                eprintln!("ng-member: a reader did not open: {why}");
                StoreError::Engine(format!("a reader did not open: {why}"))
            }
        })
    }
}

impl Store for Member {
    type Reader = SqlReader;

    async fn commit(&self, p: Proposal) -> Result<Committed, StoreError> {
        let i = &self.inner;
        if i.sm.halted().is_some() || i.stopping.load(Ordering::Acquire) {
            return Err(StoreError::Stopped);
        }
        let order = i.order.lock().await;
        if i.stopping.load(Ordering::Acquire) {
            return Err(StoreError::Stopped);
        }
        let (time, running) = i.clock.lock().map_err(|_| StoreError::Engine("the clock's lock is poisoned".into()))?.next();
        let bytes = ng_sqlstate::payload::encode(ng_sqlstate::RELEASE, time, running, &p).map_err(|e| {
            eprintln!("ng-member: a proposal did not encode: {e}");
            StoreError::Engine(format!("a proposal did not encode: {e}"))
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

    fn scratch(name: &str) -> PathBuf {
        let d = std::env::temp_dir().join(format!("ng-member-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&d);
        d
    }

    async fn ready(m: &Member) {
        for _ in 0..200 {
            if m.status().ready {
                return;
            }
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
        panic!("the member was not ready after 10 s: {:?}", m.status());
    }

    /// Track C's twelve checks of a store, against the real member; then a clean stop, and a
    /// start that trusts the database and serves the same digest.
    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn storecheck_passes_and_a_clean_stop_is_trusted() {
        let dir = scratch("storecheck");
        let m = Member::open(&dir, MemberConfig::new(1, "127.0.0.1:0")).await.expect("opens");
        assert!(m.init().await.expect("init"));
        ready(&m).await;
        let results = ng_storecheck::run_all(&m).await;
        let failed: Vec<String> = results.iter().filter_map(|(n, r)| r.as_ref().err().map(|e| format!("{n}: {e}"))).collect();
        assert!(failed.is_empty(), "{failed:?}");
        assert_eq!(results.len(), ng_storecheck::CHECKS.len());

        let before = m.digest().await.expect("digest");
        m.stop().await.expect("a clean stop");
        assert!(marker_path(&dir).exists());
        drop(m);
        let m = Member::open(&dir, MemberConfig::new(1, "127.0.0.1:0")).await.expect("opens again");
        assert!(!marker_path(&dir).exists(), "the marker is removed before the database is written");
        assert!(m.status().start.starts_with("the database was trusted"), "{}", m.status().start);
        assert!(!m.init().await.expect("init"));
        ready(&m).await;
        let after = m.digest().await.expect("digest");
        assert_eq!(before.1, after.1);
        m.stop().await.expect("a clean stop");
        let _ = std::fs::remove_dir_all(&dir);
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
