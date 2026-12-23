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
//! and what is stored is in PLAN.md's encodings.
//!
//! Slice S4 builds more than one member: the framed TCP transport (`net`), `init` with the
//! first voters, a learner added and voters replaced, the install of a snapshot from another
//! member in PLAN.md's order, and every member of one store started with that store's identity.
//! `read_latest` goes through `ensure_linearizable(ReadIndex)` and a write through the commit,
//! so a member that has not passed the check or the commit answers neither; a member that does
//! not lead answers `NotLeader` with the leader's id, and `leader_addr` names its address.
#![forbid(unsafe_code)]

mod logstore;
mod net;
pub mod offline;
mod sm;
mod types;

use logstore::{Cut, LogStore};
use ng_model::{Body, Budget, Committed, Index, Proposal};
use ng_seglog::EntryKind;
use ng_sqlstate::{Db, DbError, OpenReadError, RELEASE, Readers, STORE_NEWER, STORE_OLDER, SqlReader};
use ng_storeapi::{Reader, Store, StoreError};
use openraft::async_runtime::WatchReceiver;
use openraft::error::{LinearizableReadError, RaftError};
use openraft::raft::ReadPolicy;
use openraft::{BasicNode, Config, ServerState, SnapshotPolicy};
use serde::Serialize;
use ng_sqlstate::snap::{self, Rollback, SnapName};
use sm::{Sm, SmShared, Snaps};
use std::collections::BTreeMap;
use std::fmt;
use std::fs::File;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};
use types::{Payload, TC};

/// The largest normal entry, as it is counted (`ng_sqlstate::payload::counted`): 8 MiB.
pub const MAX_PAYLOAD: usize = 8 << 20;

/// How long the clean stop lets open readers finish before it ends them.
const READERS_AT_STOP: Duration = Duration::from_secs(5);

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
    if cfg!(feature = "break-checkpointer-read") {
        v.push("break-checkpointer-read");
    }
    if cfg!(feature = "break-ack-local") {
        v.push("break-ack-local");
    }
    if cfg!(feature = "break-install-order") {
        v.push("break-install-order");
    }
    if cfg!(feature = "next-release") {
        v.push("next-release");
    }
    v
}

/// A pause point for the fault script. When the environment's `NG_PAUSE` names `point` (a
/// comma-separated list), the thread that reaches it says so on standard error and sleeps until
/// the process is killed, or until a file exists at the path `NG_PAUSE_GO` names. The points:
/// `snapshot-copied`, `snapshot-renamed`, `snapshot-summed`, `cut-floor-synced`,
/// `cut-head-synced` and `cut-moved`; and the install's three (slice S4, for S5): `install-file`
/// (the received file whole in `snap/`), `install-floor` (the floor synced), `install-replaced`
/// (the database replaced).
pub(crate) fn pause(point: &str) {
    static WANT: std::sync::OnceLock<Vec<String>> = std::sync::OnceLock::new();
    let want = WANT.get_or_init(|| std::env::var("NG_PAUSE").map(|v| v.split(',').map(str::to_string).collect()).unwrap_or_default());
    if want.iter().any(|w| w == point) {
        eprintln!("ng-member: paused at {point}");
        let go = std::env::var_os("NG_PAUSE_GO").map(PathBuf::from);
        while !go.as_ref().is_some_and(|p| p.exists()) {
            std::thread::sleep(Duration::from_millis(50));
        }
        eprintln!("ng-member: went on from {point}");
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
    /// The store's identity. Every member of one store must have the same: a member that makes
    /// its store takes this one, and one whose log is of another store is refused. `None` makes
    /// a new identity, for a store of one member.
    pub store: Option<[u8; 16]>,
}

impl MemberConfig {
    pub fn new(id: u64, addr: impl Into<String>) -> MemberConfig {
        MemberConfig { id, addr: addr.into(), commit_timeout: Duration::from_secs(5), store: None }
    }
}

/// Why a member did not start. A refused start has written nothing; the two variants that are
/// not refusals (`is_refusal`), `Halted` and `FailedAfterAccept`, came after the start had
/// accepted the store and begun to write, and say what it changed.
#[derive(Debug)]
pub enum StartRefusal {
    /// Another process, or another member of this one, has the folder open.
    InUse { dir: String },
    /// The log is damaged somewhere other than a torn tail.
    Damage { segment: String, offset: u64, why: String },
    /// The folder holds a state database or a clean-stop marker and no log.
    NoLog { found: String },
    /// The state database or the marker belongs to another store than the log.
    OtherStore { log: String, database: String },
    /// The log belongs to another store than the one this member was started for.
    NotThisStore { log: String, given: String },
    /// The log ends below an index that `by` shows it reached: the clean-stop marker's applied
    /// index, the database's applied index, or the log's own commit.
    LogEndsEarly { reach: u64, by: &'static str, log_last: Option<u64> },
    /// The log's chain at the applied index is not the one the trusted database recorded.
    ChainDiffers { index: u64 },
    /// `what` is at a cluster version above this release (ADR 0020): the state database, a
    /// snapshot, or the log's last normal entry.
    StoreNewer { what: String, version: u32 },
    /// The store is more than one cluster version below this release, which carries only the
    /// store of the release before it (ADR 0020).
    StoreOlder { version: u32 },
    /// The database must be rebuilt, the log starts above index 0, and no snapshot the log
    /// reaches back to passed its test.
    NoSnapshot { first: u64, why: String },
    Io(String),
    Database(String),
    Raft(String),
    /// Not a refusal: the applier halted on a committed entry while the start applied the log,
    /// before the member took part in raft. `changed` is what the start had written.
    Halted { why: String, changed: Vec<String> },
    /// Not a refusal: a step after the start had accepted the store failed. `changed` is what
    /// it had written.
    FailedAfterAccept { why: String, changed: Vec<String> },
}

impl StartRefusal {
    /// Whether the start wrote nothing: false for `Halted` and `FailedAfterAccept`.
    pub fn is_refusal(&self) -> bool {
        match self {
            StartRefusal::Halted { .. } | StartRefusal::FailedAfterAccept { .. } => false,
            StartRefusal::InUse { .. }
            | StartRefusal::Damage { .. }
            | StartRefusal::NoLog { .. }
            | StartRefusal::OtherStore { .. }
            | StartRefusal::NotThisStore { .. }
            | StartRefusal::LogEndsEarly { .. }
            | StartRefusal::ChainDiffers { .. }
            | StartRefusal::StoreNewer { .. }
            | StartRefusal::StoreOlder { .. }
            | StartRefusal::NoSnapshot { .. }
            | StartRefusal::Io(_)
            | StartRefusal::Database(_)
            | StartRefusal::Raft(_) => true,
        }
    }
}

fn said(changed: &[String]) -> String {
    if changed.is_empty() { "nothing yet".to_string() } else { changed.join("; ") }
}

impl fmt::Display for StartRefusal {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            StartRefusal::InUse { dir } => write!(f, "another process has {dir} open: two members on one folder would destroy the store"),
            StartRefusal::Damage { segment, offset, why } => write!(f, "the log is damaged: {segment} at offset {offset}: {why}"),
            StartRefusal::NoLog { found } => write!(f, "the folder holds {found} and no log"),
            StartRefusal::OtherStore { log, database } => write!(f, "the log is store {log} and the state database is store {database}"),
            StartRefusal::NotThisStore { log, given } => write!(f, "the log is store {log} and this member was started for store {given}"),
            StartRefusal::LogEndsEarly { reach, by, log_last } => match log_last {
                Some(l) => write!(f, "the log ends at {l}, below {by} {reach}"),
                None => write!(f, "the log is empty, below {by} {reach}"),
            },
            StartRefusal::ChainDiffers { index } => write!(f, "the log's chain at {index} is not the one the state database recorded"),
            StartRefusal::NoSnapshot { first, why } => {
                write!(f, "the log starts at {first} and no snapshot it reaches back to passed its test: {why}")
            }
            StartRefusal::StoreNewer { what, version } => {
                write!(f, "{STORE_NEWER}: {what} is at cluster version {version}, above this release, {RELEASE}: start release {version} or later")
            }
            StartRefusal::StoreOlder { version } => {
                write!(f, "{STORE_OLDER}: the store is at cluster version {version}, more than one below this release, {RELEASE}: start release {} first", version + 1)
            }
            StartRefusal::Io(e) => write!(f, "{e}"),
            StartRefusal::Database(e) => write!(f, "the state database: {e}"),
            StartRefusal::Raft(e) => write!(f, "raft: {e}"),
            StartRefusal::Halted { why, changed } => write!(f, "the applier halted while the start applied the log: {why}; the start had changed: {}", said(changed)),
            StartRefusal::FailedAfterAccept { why, changed } => {
                write!(f, "the start failed after it had begun to write: {why}; it had changed: {}", said(changed))
            }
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
    /// The cluster version the store is at. Below this build's release, an upgrade is not
    /// finalized and can be rolled back.
    pub cluster_version: u32,
    pub release: u32,
    /// What the release before would start from, `snapshot INDEX-TERM` or `log`, and the bytes on
    /// disk that stay only for it: a snapshot beside the two newest, and the log's segments that
    /// the cut would have moved. They grow with every write until the finalize.
    pub rollback_from: Option<String>,
    pub rollback_bytes: u64,
    /// The voters and the learners of the membership this member holds.
    pub voters: Vec<u64>,
    pub learners: Vec<u64>,
    /// Snapshots installed from another member since start.
    pub installed: u64,
    /// Why the leader sends this member nothing, when it does not: see `net::Refused`.
    pub refused: Option<String>,
    /// The write-ahead log's length since its last restart and the bytes not yet copied, in
    /// bytes; how often it restarted since start; whether the applier's 16 MiB rule stands down
    /// until the next restart.
    pub wal_log: u64,
    pub wal_pending: u64,
    pub wal_restarts: u64,
    pub wal_stood_down: bool,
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
    /// Raises the clock to a stamp another leader wrote: the next stamp is at or after it, and
    /// the running time goes on from it.
    fn raise(&mut self, time: i64, running: i64) {
        self.last_time = self.last_time.max(time);
        let now = self.base_running + self.started.elapsed().as_millis() as i64;
        if running > now {
            self.base_running += running - now;
        }
        self.last_running = self.last_running.max(running);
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
    store: [u8; 16],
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
    refused: Arc<net::Refused>,
    /// The lock on the member's folder, held until the clean stop has closed the store.
    folder: std::sync::Mutex<Option<File>>,
}

/// Takes the folder for this member alone, before anything in it is read. The lock is on the
/// folder itself, so it writes nothing, and the kernel drops it when the process ends. A folder
/// that is not there yet is made: it holds no store, so no start of it is refused.
fn take_folder(dir: &Path) -> Result<File, StartRefusal> {
    std::fs::create_dir_all(dir).map_err(io)?;
    let f = File::open(dir).map_err(io)?;
    match f.try_lock() {
        Ok(()) => Ok(f),
        Err(std::fs::TryLockError::WouldBlock) => Err(StartRefusal::InUse { dir: dir.display().to_string() }),
        Err(std::fs::TryLockError::Error(e)) => Err(io(e)),
    }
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

/// What the log's last normal entry carries.
#[derive(Clone, Copy, Default)]
struct Stamp {
    time: i64,
    running: i64,
    /// The cluster version it was written at.
    version: u32,
}

fn last_stamp(l: &ng_seglog::Loaded) -> Result<Stamp, StartRefusal> {
    let Some(n) = l.slots.iter().rposition(|s| s.kind == EntryKind::Normal) else {
        return Ok(Stamp::default());
    };
    let s = &l.slots[n];
    let seg = l.segments.iter().find(|g| g.seq == s.seg).ok_or_else(|| StartRefusal::Io(format!("segment {} is not in the log", s.seg)))?;
    let f = File::open(&seg.path).map_err(|e| StartRefusal::Io(e.to_string()))?;
    let p = ng_seglog::read_payload(&f, s.off, s.len).map_err(|e| StartRefusal::Io(e.to_string()))?;
    let damage = |why| StartRefusal::Damage { segment: ng_seglog::segment_name(s.seg), offset: s.off, why };
    // The version is tested before the rest is decoded: a later release may write another JSON.
    let version = ng_sqlstate::payload::release_of(&p).map_err(damage)?;
    if version > RELEASE {
        return Err(StartRefusal::StoreNewer { what: format!("the log's entry {}", l.first + n as u64), version });
    }
    let st = ng_sqlstate::payload::decode(&p).map_err(damage)?;
    // The entry may be the one that moves the version.
    let at = match st.proposal.body {
        Body::Bootstrap { cluster_version: to } | Body::Finalize { to, .. } => version.max(to),
        Body::Changeset { .. } | Body::Decision { .. } => version,
    };
    if too_old(at, RELEASE) {
        return Err(StartRefusal::StoreOlder { version: at });
    }
    Ok(Stamp { time: st.time, running: st.running, version })
}

/// Whether a store at a cluster version is one a release does not carry. A store at 0 holds no
/// bootstrap entry that says otherwise; admission judges it before its first entry.
fn too_old(version: u32, release: u32) -> bool {
    version > 0 && version + 1 < release
}

/// The state database or a whole snapshot of this store at a cluster version above this
/// release, which only a later release makes. A snapshot of one is not damaged, so it is not set
/// aside: the start is refused.
fn newer(l: &ng_seglog::Loaded, p: &ng_sqlstate::Probe, snaps: &[SnapName]) -> Option<StartRefusal> {
    let db = match &p.meta {
        Some(Ok(m)) => Some(("the state database".to_string(), m.clone())),
        Some(Err(_)) | None => None,
    };
    let whole = snaps.iter().filter(|s| s.sum.is_some());
    let snaps = whole.filter_map(|s| Some((format!("snapshot {}", s.name()), snap::meta_of(&s.db).ok()?)));
    db.into_iter()
        .chain(snaps)
        .find(|(_, m)| m.store == l.store && m.cluster_version > RELEASE)
        .map(|(what, m)| StartRefusal::StoreNewer { what, version: m.cluster_version })
}

/// A snapshot as the read-only pass found it.
struct Seen {
    s: SnapName,
    meta: ng_sqlstate::Meta,
}

/// The cheap test of every whole snapshot, without hashing: its `meta` (`snap::check_meta`),
/// and its chain the log's at its index when the log holds it. Returns those that pass, newest
/// first, and those that fail, each with why.
fn look(l: &ng_seglog::Loaded, snaps: &[SnapName]) -> (Vec<Seen>, Vec<(SnapName, String)>) {
    let (mut good, mut bad) = (Vec::new(), Vec::new());
    for s in snaps.iter().filter(|s| s.sum.is_some()) {
        let r = snap::check_meta(s, l.store).and_then(|m| match l.chain_at(s.index) {
            Some((term, chain)) if term != s.term || m.chain != Some(chain) => Err(format!("its chain is not the log's at {}", s.index)),
            _ => Ok(m),
        });
        match r {
            Ok(meta) => good.push(Seen { s: s.clone(), meta }),
            Err(why) => bad.push((s.clone(), why)),
        }
    }
    (good, bad)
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
fn decide(l: &ng_seglog::Loaded, p: &ng_sqlstate::Probe, db: &Path, good: &[Seen]) -> Result<Trust, StartRefusal> {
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
    if let Some(m) = meta
        && m.store != l.store
    {
        return Err(StartRefusal::OtherStore { log: log_store, database: ng_sqlstate::hex(&m.store) });
    }
    // How far the log is known to have reached. The database's applied index is read from its
    // main file without the write-ahead log: after an unclean stop that is the last checkpoint's.
    // A log with no entry after its first segment's base reached the entry that base names (a
    // reset after an install, slice S4).
    let last = l.last().map(|x| x.index).or(l.before.map(|b| b.index));
    let evidence = [
        (marker.and_then(|m| m.applied).map(|(i, _)| i), "the clean-stop marker's applied index"),
        (meta.and_then(|m| m.applied).map(|(i, _)| i), "the state database's applied index"),
        (l.commit.map(|c| c.index), "the log's own commit"),
        // A snapshot is made only of entries applied, so the log reached its index. Only one
        // whose meta passed counts: a file renamed to a higher index is not evidence.
        (good.first().map(|g| g.s.index), "the newest snapshot's index"),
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
                    Some(_) => return Err(StartRefusal::ChainDiffers { index: ai }),
                    // Above the log's end is refused by the evidence; this is below its start.
                    None => return Ok(Trust::Rebuilt(format!("the database applied through {ai}, below the log, which starts at {}", l.first))),
                }
            }
            // `openraft` installs a snapshot above the database at start, which this member
            // does not do: the database is rebuilt from the snapshot.
            let ai = m.applied.map(|(i, _)| i);
            if let Some(g) = good.first()
                && ai.is_none_or(|ai| ai < g.s.index)
            {
                let at = ai.map(|i| i.to_string()).unwrap_or_else(|| "nothing".into());
                return Ok(Trust::Rebuilt(format!("the database applied through {at}, below snapshot {}", g.s.name())));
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
fn choose(l: &ng_seglog::Loaded, good: &[Seen]) -> Result<(Source, Vec<(SnapName, String)>), StartRefusal> {
    let mut failed = Vec::new();
    let mut unreached = Vec::new();
    for s in good.iter().map(|g| &g.s) {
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

/// What the read-only pass decided.
struct Plan {
    trust: Trust,
    /// What an untrusted database is rebuilt from.
    source: Option<Source>,
    /// Snapshots to set aside, each with why.
    aside: Vec<(SnapName, String)>,
    /// Received snapshots above the log's end: installs that stopped before their floor.
    unfinished: Vec<SnapName>,
    /// The snapshots that stay, newest first: the newest is the one a rebuild uses, or the
    /// newest that passed its test.
    good: Vec<Seen>,
    stamp: Stamp,
}

/// How a start that had accepted the store ended without a member.
enum AfterAccept {
    Halted(String),
    Failed(String),
}

fn failed(what: &str, e: impl fmt::Display) -> AfterAccept {
    AfterAccept::Failed(format!("{what}: {e}"))
}

/// Removes the state database and its side files, saying so when there was one.
fn remove_db(db: &Path, changed: &mut Vec<String>) -> Result<(), AfterAccept> {
    let had = db.exists() || ng_sqlstate::side_files(db).iter().any(|p| p.exists());
    ng_sqlstate::remove_database(db).map_err(|e| failed("remove the state database", e))?;
    if had {
        changed.push("removed the state database".into());
    }
    Ok(())
}

/// The start once it has accepted the store: every write, each said in `changed` as it is done.
async fn accept(dir: &Path, config: MemberConfig, read: Option<ng_seglog::Loaded>, plan: Plan, mut ph: Phases, changed: &mut Vec<String>) -> Result<Member, AfterAccept> {
    let (ld, dbp, mk, sd) = (log_dir(dir), db_path(dir), marker_path(dir), snap_dir(dir));
    if mk.exists() {
        ng_sqlstate::remove_marker(&mk).map_err(|e| failed("remove the clean-stop marker", e))?;
        changed.push("removed the clean-stop marker".into());
    }
    let loaded = match read {
        Some(l) => l,
        None => {
            let id = match config.store {
                Some(id) => id,
                None => random_store_id().map_err(|e| failed("a store id", e))?,
            };
            let l = ng_seglog::create(&ld, &id).map_err(|e| failed("make the log", e))?;
            changed.push("made a new log".into());
            l
        }
    };
    let torn = match &loaded.torn {
        Some(t) => {
            ng_seglog::cut_torn(t).map_err(|e| failed("cut the torn tail", e))?;
            let what = format!("{} bytes at offset {} of {}", t.bytes, t.offset, t.segment.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default());
            changed.push(format!("cut a torn tail of {what}"));
            Some(what)
        }
        None => None,
    };
    if let (Some(lo), Some(hi)) = (loaded.segments.first(), loaded.segments.last()) {
        let want = ng_seglog::Head { store: loaded.store, first: lo.seq, last: hi.seq };
        if loaded.head != Some(want) {
            ng_seglog::write_head(&ld, &want).map_err(|e| failed("write the log's head", e))?;
            changed.push(format!("wrote the log's head, segments {} to {}", want.first, want.last));
        }
    }
    // Segments before a reset (slice S4), which the head no longer names, go to history.
    for p in &loaded.dropped {
        ng_seglog::move_to_history(&ld, p).map_err(|e| failed("move a segment before a reset to history", e))?;
        changed.push(format!("moved {} to history, before a reset", p.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default()));
    }
    let n = ng_seglog::remove_leftovers(&ld).map_err(|e| failed("remove the log's leftovers", e))?;
    if n > 0 {
        changed.push(format!("removed {n} leftover files of the log"));
    }
    let mut aside = String::new();
    for (s, why) in &plan.aside {
        snap::set_aside(&sd, s).map_err(|e| failed(&format!("set snapshot {} aside", s.name()), e))?;
        changed.push(format!("set snapshot {} aside", s.name()));
        aside.push_str(&format!("; snapshot {} set aside: {why}", s.name()));
    }
    for s in &plan.unfinished {
        let mut files: Vec<PathBuf> = s.sum.iter().cloned().collect();
        files.extend([s.db.clone(), snap::received_mark(s)]);
        snap::remove(&sd, &files).map_err(|e| failed(&format!("remove snapshot {}", s.name()), e))?;
        changed.push(format!("removed snapshot {}, received for an install that stopped before its floor", s.name()));
        aside.push_str(&format!("; snapshot {} removed: received for an install that stopped before its floor", s.name()));
    }
    let left = snap::leftovers(&sd).map_err(|e| failed("list the snapshots' leftovers", e))?;
    snap::remove(&sd, &left).map_err(|e| failed("remove the snapshots' leftovers", e))?;
    if !left.is_empty() {
        changed.push(format!("removed {} leftover snapshot files", left.len()));
    }
    let how = match (&plan.trust, &plan.source) {
        (Trust::Kept, _) => format!("the database was trusted{aside}"),
        (Trust::New, _) => "a new store".to_string(),
        (Trust::Rebuilt(why), Some(Source::Snapshot(s))) => {
            remove_db(&dbp, changed)?;
            snap::restore(s, &dbp).map_err(|e| failed(&format!("restore snapshot {}", s.name()), e))?;
            changed.push(format!("restored snapshot {} as the state database", s.name()));
            format!("the database is rebuilt from snapshot {} and the log: {why}{aside}", s.name())
        }
        (Trust::Rebuilt(why), Some(Source::Log) | None) => {
            remove_db(&dbp, changed)?;
            format!("the database is applied again from the log: {why}{aside}")
        }
    };

    let mut db = match Db::open(&dbp, loaded.store) {
        Ok(db) => db,
        Err(DbError::OtherStore { found }) => {
            return Err(failed("open the state database", format!("it is store {}, the log is store {}", ng_sqlstate::hex(&found), ng_sqlstate::hex(&loaded.store))));
        }
        Err(e @ (DbError::Format(_) | DbError::Sql(_))) => return Err(failed("open the state database", e)),
    };
    // The store applies the entries at or below the floor, which `openraft` does not serve, and
    // the committed entries, so that an entry the applier halts on is met before the member
    // takes part in raft and writes a blank entry of its own.
    let mut replayed = 0;
    let end = [loaded.floor.map(|(f, _)| f.index), loaded.commit.map(|c| c.index)].into_iter().flatten().max();
    if let (Some(end), Some(last)) = (end, loaded.last()) {
        let end = end.min(last.index);
        let from = db.meta().applied.map(|(i, _)| i + 1).unwrap_or(0);
        if from <= end {
            match offline::replay(&mut db, &loaded, from, end + 1) {
                Ok(n) => {
                    replayed = n;
                    changed.push(format!("applied entries {from} to {end} to the state database"));
                }
                Err(why) => {
                    let through = db.meta().applied.map(|(i, _)| i.to_string()).unwrap_or_else(|| "nothing".into());
                    changed.push(format!("applied entries from {from} to the state database, which applied through {through}"));
                    return Err(if why.starts_with("halted: ") { AfterAccept::Halted(why) } else { failed("apply the log", why) });
                }
            }
        }
    }
    let meta = db.meta().clone();
    let st = plan.stamp;
    let clock = Clock {
        last_time: st.time.max(meta.time),
        last_running: st.running.max(meta.running),
        base_running: st.running.max(meta.running),
        started: Instant::now(),
    };
    ph.mark(&format!("opened ({replayed} applied before raft)"));

    let rollback = Rollback::of(plan.good.iter().map(|g| (&g.s, g.meta.clone())), meta.cluster_version, loaded.first);
    let newest: Vec<SnapName> = plan.good.iter().take(snap::KEEP).map(|g| g.s.clone()).collect();
    let seen = newest.get(1).map(|s| Cut { older: s.index, rollback: rollback.log_from() });
    let current = match plan.good.into_iter().next() {
        Some(g) => Some((sm::snap_meta(&g.meta).map_err(|e| failed("the newest snapshot's meta", e))?, g.s.db)),
        None => None,
    };
    let snaps = Arc::new(Snaps {
        db: dbp.clone(),
        dir: sd,
        current: std::sync::Mutex::new(current),
        lock: tokio::sync::Mutex::new(()),
        made: std::sync::atomic::AtomicU64::new(0),
        wal: db.wal_view(),
        rollback: std::sync::Mutex::new((rollback.clone(), sm::rollback_bytes(&rollback, &newest))),
    });
    let readers = Arc::new(Readers::open(&dbp, 4, &db.wal_view()).map_err(|e| failed("open the readers", e))?);
    let log = LogStore::start(&loaded, seen).map_err(|e| failed("start the log", e))?;
    log.stats.raise_version(st.version.max(meta.cluster_version));
    let sm = Sm::start(db, log.clone(), snaps.clone()).map_err(|e| failed("start the applier", e))?;
    let shared = sm.shared.clone();
    let stopper = sm.stopper();
    let cfg = Arc::new(raft_config().map_err(|e| failed("raft's settings", e))?);
    // `openraft` applies again here every committed entry the database has not.
    let raft = openraft::Raft::new(config.id, cfg, net::Net { store: loaded.store }, log.clone(), sm).await.map_err(|e| failed("start raft", e))?;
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
            store: loaded.store,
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
            refused: Arc::default(),
            folder: std::sync::Mutex::new(None),
        }),
    })
}

impl Member {
    /// Opens the member in `dir`, making its store when the folder holds nothing. The start
    /// reads the log, the database and the snapshots without writing and decides: a refusal has
    /// written nothing. Everything that can refuse runs here: the log's read pass and its head,
    /// the evidence, the database's test, each snapshot's meta and chain, the sum of the one a
    /// rebuild would use, and the release and stamp of the log's last normal entry. Only once it
    /// has accepted the store does it write: the marker removed, a torn tail cut, the head
    /// written, snapshots that failed their test set aside, an untrusted database removed and
    /// rebuilt from the newest snapshot that passed plus the log, or from the log, and the
    /// committed entries the database has not applied applied before raft starts. A failure
    /// from there on is not a refusal: it says what the start had changed.
    pub async fn open(dir: &Path, config: MemberConfig) -> Result<Member, StartRefusal> {
        let mut ph = Phases::new();
        let folder = take_folder(dir)?;
        let (ld, dbp, mk, sd) = (log_dir(dir), db_path(dir), marker_path(dir), snap_dir(dir));
        // The read-only pass.
        let read = match ng_seglog::read(&ld) {
            Ok(r) => r,
            Err(ng_seglog::OpenError::Damage(d)) => return Err(StartRefusal::Damage { segment: d.segment, offset: d.offset, why: d.why }),
            Err(ng_seglog::OpenError::Io(e)) => return Err(io(e)),
        };
        if let (Some(l), Some(want)) = (&read, config.store)
            && l.store != want
        {
            return Err(StartRefusal::NotThisStore { log: ng_sqlstate::hex(&l.store), given: ng_sqlstate::hex(&want) });
        }
        ph.mark("log read");
        let probe = ng_sqlstate::probe(&dbp, &mk);
        let snaps = snap::list(&sd).map_err(io)?;
        let plan = match &read {
            Some(l) => {
                // A received snapshot above the log's end is an install that stopped before
                // its floor (slice S4c). It is removed, not taken as evidence that the log
                // lost its tail: the log and the database are as they were before it came.
                let reach = l.last().map(|x| x.index).or(l.before.map(|b| b.index));
                let (unfinished, snaps): (Vec<SnapName>, Vec<SnapName>) =
                    snaps.iter().cloned().partition(|s| s.sum.is_some() && reach.is_none_or(|r| s.index > r) && snap::is_received(s));
                if let Some(r) = newer(l, &probe, &snaps) {
                    return Err(r);
                }
                let (good, mut aside) = look(l, &snaps);
                let trust = decide(l, &probe, &dbp, &good)?;
                let stamp = last_stamp(l)?;
                let source = match &trust {
                    Trust::Rebuilt(_) => {
                        let (s, failed) = match choose(l, &good) {
                            Ok(v) => v,
                            // The snapshots that failed the cheap test are named too.
                            Err(StartRefusal::NoSnapshot { first, why }) if !aside.is_empty() => {
                                let more = aside.iter().map(|(s, w)| format!("snapshot {}: {w}", s.name())).collect::<Vec<_>>().join("; ");
                                return Err(StartRefusal::NoSnapshot { first, why: format!("{why}; {more}") });
                            }
                            Err(r) => return Err(r),
                        };
                        aside.extend(failed);
                        Some(s)
                    }
                    Trust::Kept | Trust::New => None,
                };
                let good = good.into_iter().filter(|g| !aside.iter().any(|(s, _)| s.db == g.s.db)).collect();
                Plan { trust, source, aside, unfinished, good, stamp }
            }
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
            None => Plan { trust: Trust::New, source: None, aside: Vec::new(), unfinished: Vec::new(), good: Vec::new(), stamp: Stamp::default() },
        };
        ph.mark("database tested");

        // Accepted: from here on the start writes, and says what it wrote.
        let mut changed = Vec::new();
        match accept(dir, config, read, plan, ph, &mut changed).await {
            Ok(m) => {
                *m.inner.folder.lock().unwrap_or_else(std::sync::PoisonError::into_inner) = Some(folder);
                Ok(m)
            }
            Err(AfterAccept::Halted(why)) => Err(StartRefusal::Halted { why, changed }),
            Err(AfterAccept::Failed(why)) => Err(StartRefusal::FailedAfterAccept { why, changed }),
        }
    }

    /// The clean stop: no commit is taken and no reader opens after it starts; `openraft` is
    /// shut down, open readers have 5 s to finish and are then ended, the log is flushed, and
    /// the applier checkpoints the whole write-ahead log, closes the database, syncs it and
    /// writes the clean-stop marker. An error leaves no marker, and the next start applies the
    /// log again.
    pub async fn stop(&self) -> Result<String, String> {
        let i = &self.inner;
        i.stopping.store(true, Ordering::Release);
        // No commit is between its stamp and `openraft` while the order lock is held.
        let _order = i.order.lock().await;
        i.raft.shutdown().await.map_err(|e| format!("raft: {e}"))?;
        let readers = i.readers.clone();
        let ended = tokio::task::spawn_blocking(move || readers.close(READERS_AT_STOP)).await.map_err(|e| format!("the readers: {e}"))?;
        if ended > 0 {
            eprintln!("ng-member: the clean stop ended {ended} readers still open after {READERS_AT_STOP:?}");
        }
        // No snapshot is being made, and none starts, while the applier closes the database.
        let _snap = i.snaps.lock.lock().await;
        i.log.flush().await.map_err(|e| format!("the log: {e}"))?;
        let m = i.stopper.stop(marker_path(&i.dir)).await?;
        *i.folder.lock().unwrap_or_else(std::sync::PoisonError::into_inner) = None;
        Ok(format!(
            "clean stop: applied={} size={} sha256={}",
            m.applied.map(|(x, t)| format!("{x}/{t}")).unwrap_or_else(|| "-".into()),
            m.size,
            ng_sqlstate::hex(&m.sha256)
        ))
    }

    /// Makes this member the store's only voter. `false` when the store was already made.
    pub async fn init(&self) -> Result<bool, String> {
        self.init_with(&[(self.inner.id, self.inner.addr.clone())]).await
    }

    /// Makes the store with these voters, each a node id and the address its raft listener is
    /// reached at; this member must be one of them. `false` when the store was already made,
    /// here or by a message from another member. Run on one member only: the others learn the
    /// membership from it.
    pub async fn init_with(&self, voters: &[(u64, String)]) -> Result<bool, String> {
        let r = &self.inner.raft;
        if r.is_initialized().await.map_err(|e| e.to_string())? {
            return Ok(false);
        }
        if !voters.iter().any(|(id, _)| *id == self.inner.id) {
            return Err(format!("member {} is not among the voters it was asked to make the store with", self.inner.id));
        }
        let nodes: BTreeMap<u64, BasicNode> = voters.iter().map(|(id, a)| (*id, BasicNode::new(a))).collect();
        r.initialize(nodes).await.map_err(|e| e.to_string())?;
        Ok(true)
    }

    /// Binds this member's raft listener at its address and serves messages from the other
    /// members until the process ends. A store of one member needs none.
    pub async fn serve_raft(&self) -> Result<(), String> {
        let i = &self.inner;
        let ln = tokio::net::TcpListener::bind(&i.addr).await.map_err(|e| format!("the raft listener on {}: {e}", i.addr))?;
        let s = net::Serve { raft: i.raft.clone(), store: i.store, snaps: i.snaps.clone(), log: i.log.clone(), refused: i.refused.clone() };
        tokio::spawn(net::serve(s, ln));
        Ok(())
    }

    /// Adds a learner, a node id and the address its raft listener is reached at, and waits
    /// until it has caught up. On the leader only. Returns the index of the membership entry.
    pub async fn add_learner(&self, id: u64, addr: &str) -> Result<u64, String> {
        self.inner.raft.add_learner(id, BasicNode::new(addr), true).await.map(|r| r.log_id.index).map_err(|e| e.to_string())
    }

    /// Replaces the voters with these node ids, each already a learner or a voter. Members that
    /// are no longer voters are removed. On the leader only. Returns the index of the last
    /// membership entry.
    pub async fn replace_voters(&self, ids: &[u64]) -> Result<u64, String> {
        let set: std::collections::BTreeSet<u64> = ids.iter().copied().collect();
        self.inner
            .raft
            .change_membership(openraft::impls::ChangeMembers::ReplaceAllVoters(set), false)
            .await
            .map(|r| r.log_id.index)
            .map_err(|e| e.to_string())
    }

    /// The raft address the membership this member holds gives for `id`.
    pub fn leader_addr(&self, id: u64) -> Option<String> {
        let m = self.inner.raft.metrics();
        let m = m.borrow_watched();
        m.membership_config.membership().get_node(&id).map(|n| n.addr.clone())
    }

    /// Asks for a snapshot now. It is made off the applier; `status` shows it once it is whole.
    pub async fn snapshot_now(&self) -> Result<(), String> {
        self.inner.raft.trigger().snapshot().await.map_err(|e| e.to_string())
    }

    /// Why the member halted, if it did: the applier halted, or a log write or sync failed. A
    /// halted member answers every commit `Stopped`.
    pub fn halted(&self) -> Option<String> {
        self.inner.sm.halted().or_else(|| self.inner.log.failed())
    }

    pub fn status(&self) -> MemberStatus {
        let i = &self.inner;
        let (state, leader, term, committed, voters, learners) = {
            let m = i.raft.metrics();
            let m = m.borrow_watched();
            let state = match m.state {
                ServerState::Learner => "learner",
                ServerState::Follower => "follower",
                ServerState::Candidate => "candidate",
                ServerState::Leader => "leader",
                ServerState::Shutdown => "shutdown",
            };
            let mem = m.membership_config.membership();
            let voters: Vec<u64> = mem.voter_ids().collect();
            let learners: Vec<u64> = mem.non_write_voter_ids().collect();
            (state, m.current_leader, m.current_term, m.cluster_committed.map(|c| c.index), voters, learners)
        };
        let halted = self.halted();
        let last_log = i.log.last().map(|l| l.index);
        let applied = i.sm.applied_index();
        let wal = i.sm.wal.read();
        let (rollback, bytes) = i.snaps.rollback.lock().map(|g| g.clone()).unwrap_or((Rollback::None, 0));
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
            cluster_version: i.sm.version.load(Ordering::Acquire),
            release: RELEASE,
            rollback_from: match rollback {
                Rollback::None => None,
                Rollback::Snapshot(s) => Some(format!("snapshot {}", s.name())),
                Rollback::Log => Some("log".into()),
            },
            rollback_bytes: bytes + i.log.stats.rollback_bytes.load(Ordering::Acquire),
            voters,
            learners,
            installed: i.sm.installed.load(Ordering::Relaxed),
            refused: i.refused.why(),
            wal_log: wal.log,
            wal_pending: wal.pending,
            wal_restarts: wal.restarts,
            wal_stood_down: wal.stood_down,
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
            OpenReadError::Closed => StoreError::Stopped,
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
        // A member that comes to lead stamps after every entry its log holds: the leader before
        // it stamped on its own clock (slice S4).
        let (time, running) = {
            let (lt, lr) = i.log.stats.newest_stamp();
            let mut c = i.clock.lock().map_err(|_| StoreError::Engine("the clock's lock is poisoned".into()))?;
            c.raise(lt, lr);
            c.next()
        };
        // The cluster version the store is at: until a finalize, the release before this one must
        // read what this one writes (ADR 0020). A store not made yet has none.
        let version = match i.log.stats.version() {
            0 => RELEASE,
            v => v,
        };
        let bytes = ng_sqlstate::payload::encode(version, time, running, &p).map_err(|e| {
            eprintln!("ng-member: a proposal did not encode: {e}");
            StoreError::Engine(format!("a proposal did not encode: {e}"))
        })?;
        if ng_sqlstate::payload::counted(bytes.len(), &p) > MAX_PAYLOAD {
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
        if cfg!(feature = "break-ack-local") {
            // The break of PLAN.md's slice S4: the leader answers once its own log has synced
            // the entry, whether or not any other member holds it. The index is a guess, so the
            // answer names none. A member that does not lead answers as without the break.
            let (leads, leader) = {
                let m = i.raft.metrics();
                let m = m.borrow_watched();
                (m.state == ServerState::Leader, m.current_leader)
            };
            if !leads {
                return Err(StoreError::NotLeader { leader });
            }
            let want = i.log.last().map(|l| l.index + 2).unwrap_or(1);
            i.raft.client_write_ff(Payload(bytes), None).await.map_err(|_| StoreError::Stopped)?;
            drop(order);
            let started = Instant::now();
            while i.log.stats.durable.load(Ordering::Acquire) < want {
                if started.elapsed() > i.commit_timeout {
                    return Err(StoreError::Unknown);
                }
                tokio::time::sleep(Duration::from_millis(1)).await;
            }
            return Ok(Committed { index: Index(0), time, running, verdict: ng_model::Verdict::Applied, reply: p.request.map(|r| r.reply) });
        }
        let (responder, rx) = openraft::impls::ProgressResponder::complete_only();
        i.raft.client_write_ff(Payload(bytes), Some(responder)).await.map_err(|_| StoreError::Stopped)?;
        drop(order);
        match tokio::time::timeout(i.commit_timeout, rx).await {
            Err(_) => Err(StoreError::Unknown),
            Ok(Err(_)) => Err(if i.sm.halted().is_some() { StoreError::Stopped } else { StoreError::Unknown }),
            Ok(Ok(Ok(resp))) => Ok(resp.data),
            // `NotLeader` says that nothing was logged: `openraft` answers `ForwardToLeader` before
            // it appends, and `LogEntryDiscarded` for an entry it had.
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
        if i.sm.halted().is_some() || i.stopping.load(Ordering::Acquire) {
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
        if self.inner.sm.halted().is_some() || self.inner.stopping.load(Ordering::Acquire) {
            return Err(StoreError::Stopped);
        }
        self.reader(Some(at.0), b).await
    }

    fn now(&self) -> (i64, i64) {
        self.inner.clock.lock().map(|c| c.peek()).unwrap_or((0, 0))
    }

    fn term(&self) -> Result<u64, StoreError> {
        let i = &self.inner;
        if i.sm.halted().is_some() || i.stopping.load(Ordering::Acquire) {
            return Err(StoreError::Stopped);
        }
        let m = i.raft.metrics();
        let m = m.borrow_watched();
        if m.state != ServerState::Leader {
            return Err(StoreError::NotLeader { leader: m.current_leader });
        }
        Ok(m.current_term)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::any::TypeId;

    #[test]
    fn a_store_two_releases_behind_is_too_old() {
        assert!(!too_old(0, 3) && too_old(1, 3) && !too_old(2, 3) && !too_old(3, 3));
    }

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

    /// A folder has one member at a time: a second start is refused while the first runs, and
    /// changes nothing; after the clean stop the folder opens again.
    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn a_folder_has_one_member() {
        let dir = scratch("one-member");
        let open = || Member::open(&dir, MemberConfig::new(1, "127.0.0.1:0"));
        let m = open().await.expect("opens");
        assert!(m.init().await.expect("init"));
        ready(&m).await;
        let e = open().await.err().expect("a second member on one folder");
        assert!(matches!(e, StartRefusal::InUse { .. }) && e.is_refusal(), "{e}");
        m.stop().await.expect("a clean stop");
        let m = open().await.expect("opens after the stop");
        assert!(m.status().start.starts_with("the database was trusted"), "{}", m.status().start);
        m.stop().await.expect("a clean stop");
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// A reader open at the clean stop. One of the member's own is ended, and the stop is clean.
    /// One outside the member keeps the write-ahead log: the stop says so and leaves no marker,
    /// and the next start does not trust the database and reaches the same state from the log.
    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn a_reader_open_at_the_stop() {
        let dir = scratch("reader-stop");
        let open = || Member::open(&dir, MemberConfig::new(1, "127.0.0.1:0"));
        let budget = Budget { caller: ng_model::Caller::System, millis: 600_000 };
        let m = open().await.expect("opens");
        assert!(m.init().await.expect("init"));
        ready(&m).await;
        let failed: Vec<_> = ng_storecheck::run_all(&m).await.into_iter().filter(|(_, r)| r.is_err()).collect();
        assert!(failed.is_empty(), "{failed:?}");

        let held = m.read_latest(budget.clone()).await.expect("a reader");
        m.stop().await.expect("a clean stop beside a reader");
        assert_eq!(held.digest(), Err(ng_storeapi::ReadError::Expired));
        assert_eq!(m.read_at(Index(1), budget).await.err(), Some(StoreError::Stopped));
        drop((held, m));

        let m = open().await.expect("opens again");
        assert!(m.status().start.starts_with("the database was trusted"), "{}", m.status().start);
        ready(&m).await;
        let outside = ng_sqlstate::file_reader(&db_path(&dir)).expect("a reader outside the member");
        // An entry after it, so that the log has a frame the reader does not see.
        ng_storecheck::run_all(&m).await;
        let digest = m.digest().await.expect("digest").1;
        let e = m.stop().await.expect_err("a stop beside a reader outside the member");
        assert!(e.contains("the last checkpoint"), "{e}");
        assert!(!marker_path(&dir).exists());
        drop((outside, m));

        let m = open().await.expect("opens after a stop that was not clean");
        assert!(m.status().start.starts_with("the database is applied again from the log"), "{}", m.status().start);
        ready(&m).await;
        assert_eq!(m.digest().await.expect("digest").1, digest);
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
