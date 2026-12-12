//! A store member on openraft: a log store that writes the Go build's segment format, a state
//! machine on SQLite that applies a batch of entries in one transaction with the applied index,
//! and snapshots of that database for compaction and for bringing a member current.
//!
//! openraft starts its log at index 0 and term 0 (the initial membership), where etcd raft starts
//! at index 1 and term 1 (the bootstrap voter change). Every index and term crosses the boundary
//! shifted by one: go = openraft + 1. The log on disk and every index a client sees are Go's.
//!
//! Compatibility with the Go layout is kept where it costs nothing: a membership of one voter is
//! written as Go's voter change, any other membership as JSON in an entry of type 1; a compacted
//! log and the snapshot files are this spike's own; the hash chain restarts at zero on a member
//! whose log was replaced by a snapshot.

use crate::pb;
use crate::seg::{self, Hash};
use base64::Engine;
use futures_util::TryStreamExt;
use openraft::alias::{EntryOf, LogIdOf, MembershipOf, SnapshotMetaOf, SnapshotOf, StoredMembershipOf, VoteOf};
use openraft::storage::{EntryResponder, IOFlushed, LogState, RaftLogReader, RaftLogStorage, RaftSnapshotBuilder, RaftStateMachine};
use openraft::{EntryPayload, LogId};
use rusqlite::{Connection, OptionalExtension, params};
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, BTreeSet, HashMap};
use std::fmt::Debug;
use std::fs;
use std::io;
use std::io::Write;
use std::ops::RangeBounds;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, mpsc};
use std::time::Instant;

#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq)]
pub struct Reply {
    pub index: u64,
    pub result: Option<Vec<u8>>,
    pub failed: String,
}

/// An entry's data: the Go member's envelope around the payload. Sent between members as base64.
#[derive(Debug, Clone, PartialEq)]
pub struct Data(pub Vec<u8>);

impl Serialize for Data {
    fn serialize<S: serde::Serializer>(&self, s: S) -> Result<S::Ok, S::Error> {
        s.serialize_str(&base64::engine::general_purpose::STANDARD.encode(&self.0))
    }
}

impl<'de> Deserialize<'de> for Data {
    fn deserialize<D: serde::Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        let s = String::deserialize(d)?;
        base64::engine::general_purpose::STANDARD.decode(s).map(Data).map_err(serde::de::Error::custom)
    }
}

impl std::fmt::Display for Data {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "{} bytes", self.0.len())
    }
}

impl std::fmt::Display for Reply {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "index {}", self.index)
    }
}

openraft::declare_raft_types!(
    pub TC:
        D = Data,
        R = Reply,
        NodeId = u64,
        Node = openraft::EmptyNode,
        LeaderId = openraft::impls::leader_id_std::LeaderId<u64, u64>,
);

pub type LogIdT = LogIdOf<TC>;
pub type VoteT = VoteOf<TC>;
pub type Ent = EntryOf<TC>;
pub type Mem = MembershipOf<TC>;
pub type SnapT = SnapshotOf<TC, Vec<u8>>;

pub fn log_id(go_term: u64, go_index: u64) -> LogIdT {
    LogId::new(openraft::alias::CommittedLeaderIdOf::<TC>::new(go_term - 1), go_index - 1)
}

pub fn go_of(id: &LogIdT) -> (u64, u64) {
    (id.leader_id.term + 1, id.index + 1)
}

pub fn voters(ids: &[u64]) -> Mem {
    let set: BTreeSet<u64> = ids.iter().copied().collect();
    Mem::new_with_defaults(vec![set.clone()], set)
}

/// The Go entry an openraft entry is written as, with the field presence Go writes.
fn to_go(e: &Ent) -> io::Result<pb::Entry> {
    let (term, index) = go_of(&e.log_id);
    let mut g = pb::Entry { typ: None, term: Some(term), index: Some(index), data: None };
    match &e.payload {
        EntryPayload::Blank => {}
        EntryPayload::Normal(d) => g.data = Some(d.0.clone()),
        EntryPayload::Membership(m) => {
            let v: Vec<u64> = m.voter_ids().collect();
            g.typ = Some(1);
            if v.len() == 1 && m.get_joint_config().len() == 1 && m.non_write_voter_ids().count() == 0 {
                g.data = Some(pb::ConfChange { id: None, typ: Some(0), node_id: Some(v[0]), context: None }.encode());
            } else {
                g.data = Some(serde_json::to_vec(m).map_err(io::Error::other)?);
            }
        }
    }
    Ok(g)
}

fn from_go(g: &pb::Entry) -> Result<Ent, String> {
    let id = log_id(g.term.unwrap_or(0), g.index.unwrap_or(0));
    let payload = match (g.typ.unwrap_or(0), g.data()) {
        (0, []) => EntryPayload::Blank,
        (0, d) => EntryPayload::Normal(Data(d.to_vec())),
        (1, d) if d.first() == Some(&b'{') => EntryPayload::Membership(serde_json::from_slice(d).map_err(|e| e.to_string())?),
        (1, d) => {
            let c = pb::ConfChange::decode(d)?;
            if c.typ.unwrap_or(0) != 0 {
                return Err(format!("index {}: a voter change other than adding a voter is not built", id.index + 1));
            }
            EntryPayload::Membership(voters(&[c.node_id.unwrap_or(0)]))
        }
        (t, _) => return Err(format!("index {}: entry type {t} is not built", id.index + 1)),
    };
    Ok(openraft::Entry { log_id: id, payload })
}

#[derive(Clone, Copy, PartialEq, Debug)]
pub enum SyncMode {
    Each,  // one sync per entry
    Group, // one sync for every write waiting when the last one finished
    None,  // no sync at all: the first spike's break
}

enum Op {
    Write { records: Vec<Vec<u8>>, entries: usize, last: u64, done: Done },
    Truncate { from: u64 },
    Purge { upto: u64, term: u64 },
}

enum Done {
    Flushed(IOFlushed<TC>),
    Wait(mpsc::Sender<io::Result<()>>),
    Nothing,
}

impl Done {
    fn finish(self, r: &io::Result<()>) {
        let r2 = match r {
            Ok(()) => Ok(()),
            Err(e) => Err(io::Error::other(e.to_string())),
        };
        match self {
            Done::Flushed(cb) => cb.io_completed(r2),
            Done::Wait(tx) => {
                let _ = tx.send(r2);
            }
            Done::Nothing => {}
        }
    }
}

pub struct Counters {
    pub syncs: AtomicU64,
    pub durable: AtomicU64, // the last Go index known synced
}

struct Pending {
    buf: Vec<u8>,
    dones: Vec<Done>,
    must_sync: bool,
    last: u64,
}

fn flush(w: &mut seg::Writer, p: &mut Pending, mode: SyncMode, c: &Counters, r: &mut io::Result<()>) {
    if p.buf.is_empty() && p.dones.is_empty() {
        return;
    }
    if r.is_ok() {
        *r = w.file.write_all(&p.buf);
    }
    if r.is_ok() && mode == SyncMode::Group && p.must_sync {
        *r = seg::full_sync(&w.file);
        c.syncs.fetch_add(1, Ordering::Relaxed);
    }
    if r.is_ok() && p.last > 0 {
        c.durable.store(p.last, Ordering::Relaxed);
    }
    for d in p.dones.drain(..) {
        d.finish(r);
    }
    p.buf.clear();
    p.must_sync = false;
    p.last = 0;
}

/// The writer thread: writes what it is given in order, syncs as the mode says, then reports.
fn writer(mut w: seg::Writer, mode: SyncMode, rx: mpsc::Receiver<Op>, c: Arc<Counters>) {
    while let Ok(first) = rx.recv() {
        let mut batch = vec![first];
        while let Ok(op) = rx.try_recv() {
            batch.push(op);
        }
        let mut r: io::Result<()> = Ok(());
        let mut p = Pending { buf: Vec::new(), dones: Vec::new(), must_sync: false, last: 0 };
        let mut next = 0;
        for op in batch {
            match op {
                Op::Write { records, entries, last, done } => {
                    for rec in &records {
                        if rec.len() > 8 && rec[8] == seg::REC_HARD_STATE {
                            w.last_hs = rec.clone();
                        }
                    }
                    if entries > 0 {
                        next = last + 1;
                    }
                    if mode == SyncMode::Each {
                        for rec in &records {
                            if r.is_ok() {
                                r = w.file.write_all(rec);
                            }
                            if r.is_ok() && entries > 0 {
                                r = seg::full_sync(&w.file);
                                c.syncs.fetch_add(1, Ordering::Relaxed);
                            }
                        }
                        // A vote is synced before it is answered; a commit index rides the next sync.
                        if r.is_ok() && entries == 0 && matches!(done, Done::Wait(_)) {
                            r = seg::full_sync(&w.file);
                            c.syncs.fetch_add(1, Ordering::Relaxed);
                        }
                        if r.is_ok() && entries > 0 {
                            c.durable.store(last, Ordering::Relaxed);
                        }
                        done.finish(&r);
                    } else {
                        // A commit index alone is not synced: it rides the next sync, as etcd
                        // raft's MustSync is false for a Ready that only moves the commit index.
                        p.must_sync |= entries > 0 || matches!(done, Done::Wait(_));
                        for rec in records {
                            p.buf.extend_from_slice(&rec);
                        }
                        if entries > 0 {
                            p.last = last;
                        }
                        p.dones.push(done);
                    }
                }
                Op::Truncate { from } => {
                    flush(&mut w, &mut p, mode, &c, &mut r);
                    if r.is_ok() {
                        r = w.truncate_from(from);
                    }
                    c.durable.fetch_min(from.saturating_sub(1), Ordering::Relaxed);
                    next = from;
                }
                Op::Purge { upto, term } => {
                    flush(&mut w, &mut p, mode, &c, &mut r);
                    if r.is_ok() {
                        r = w.purge(upto, term);
                    }
                }
            }
        }
        flush(&mut w, &mut p, mode, &c, &mut r);
        if r.is_ok() && next > 0 {
            r = w.maybe_roll(next);
        }
        if let Err(e) = r {
            eprintln!("raft log: write or sync failed: {e}");
            std::process::exit(1);
        }
    }
}

struct LogInner {
    ents: BTreeMap<u64, Ent>, // by openraft index
    vote: Option<VoteT>,
    committed: Option<LogIdT>,
    chains: BTreeMap<u64, Hash>, // by Go index
    last_purged: Option<LogIdT>,
}

#[derive(Clone)]
pub struct LogStore {
    inner: Arc<Mutex<LogInner>>,
    tx: mpsc::Sender<Op>,
    pub counters: Arc<Counters>,
}

pub struct Opened {
    pub log: LogStore,
    pub fresh: bool,
    pub last_go_index: u64,
    pub purged_go_index: u64,
    pub entries: usize,
}

impl LogStore {
    /// Reads the log under dir from the compaction mark, cuts a torn tail, starts the writer.
    pub fn open(dir: &Path, mode: SyncMode, seg_bytes: u64) -> Result<Opened, String> {
        let rd = seg::read_dir(dir)?;
        if let Some((path, off)) = &rd.torn {
            eprintln!("raft log: {}: cutting a torn record at offset {off}", path.display());
            seg::truncate_synced(path, *off).map_err(|e| e.to_string())?;
        }
        let purged = seg::read_purged(dir);
        let pidx = purged.map(|p| p.1).unwrap_or(0);
        let mut inner = LogInner { ents: BTreeMap::new(), vote: None, committed: None, chains: BTreeMap::new(), last_purged: purged.map(|(t, i)| log_id(t, i)) };
        if pidx == 0 {
            inner.chains.insert(0, [0u8; 32]);
        }
        let mut hs_commit = 0u64;
        let mut last_hs = Vec::new();
        for r in &rd.records {
            match r.typ {
                seg::REC_ENTRY => {
                    let ph: Hash = r.body[0..32].try_into().unwrap();
                    let chain: Hash = r.body[32..64].try_into().unwrap();
                    let g = pb::Entry::decode(&r.body[64..])?;
                    let i = g.index.unwrap_or(0);
                    if i <= pidx {
                        continue;
                    }
                    if seg::sha256(g.data()) != ph {
                        return Err(format!("index {i}: payload hash does not match"));
                    }
                    // The first entry kept after compaction, or after a snapshot was installed,
                    // starts the chain from its own stored value.
                    if let Some(prev) = inner.chains.get(&(i - 1)) {
                        let want = seg::chain_next(prev, i, g.term.unwrap_or(0), g.typ.unwrap_or(0) as u8, &ph);
                        let restart = seg::chain_next(&[0u8; 32], i, g.term.unwrap_or(0), g.typ.unwrap_or(0) as u8, &ph);
                        if want != chain && restart != chain {
                            return Err(format!("index {i}: the chain does not follow: damage"));
                        }
                    }
                    // A later record at an index replaces every earlier one at or above it.
                    inner.chains.split_off(&i);
                    inner.chains.insert(i, chain);
                    inner.ents.split_off(&(i - 1));
                    inner.ents.insert(i - 1, from_go(&g)?);
                }
                seg::REC_HARD_STATE => {
                    let h = pb::HardState::decode(&r.body)?;
                    let (t, v, c) = (h.term.unwrap_or(0), h.vote.unwrap_or(0), h.commit.unwrap_or(0));
                    if t > 0 {
                        inner.vote = Some(VoteT::new(t - 1, v));
                    }
                    hs_commit = hs_commit.max(c);
                    last_hs.clear();
                    seg::append_record(&mut last_hs, seg::REC_HARD_STATE, &r.body);
                }
                t => return Err(format!("unknown record type {t}")),
            }
        }
        inner.committed = if hs_commit > 0 { inner.ents.get(&(hs_commit - 1)).map(|e| e.log_id) } else { None };
        let fresh = rd.segments.is_empty();
        let entries = inner.ents.len();
        let last_go_index = inner.ents.keys().next_back().map(|k| k + 1).unwrap_or(pidx);
        let w = seg::Writer::open(dir, rd.segments, pidx + 1, last_hs, seg_bytes).map_err(|e| e.to_string())?;
        let (tx, rx) = mpsc::channel();
        let counters = Arc::new(Counters { syncs: AtomicU64::new(0), durable: AtomicU64::new(last_go_index) });
        let c2 = counters.clone();
        std::thread::Builder::new().name("raft-log-writer".into()).spawn(move || writer(w, mode, rx, c2)).unwrap();
        Ok(Opened { log: LogStore { inner: Arc::new(Mutex::new(inner)), tx, counters }, fresh, last_go_index, purged_go_index: pidx, entries })
    }

    fn hard_state_record(inner: &LogInner) -> Vec<u8> {
        let (t, v) = inner.vote.as_ref().map(|v| (v.leader_id().term + 1, v.leader_id().voted_for)).unwrap_or((0, 0));
        let c = inner.committed.as_ref().map(|c| c.index + 1).unwrap_or(0);
        let mut rec = Vec::new();
        seg::append_record(&mut rec, seg::REC_HARD_STATE, &pb::HardState { term: Some(t), vote: Some(v), commit: Some(c) }.encode());
        rec
    }
}

impl RaftLogReader<TC> for LogStore {
    async fn try_get_log_entries<RB: RangeBounds<u64> + Clone + Debug + Send>(&mut self, range: RB) -> Result<Vec<Ent>, io::Error> {
        let g = self.inner.lock().unwrap();
        Ok(g.ents.range(range).map(|(_, e)| e.clone()).collect())
    }
    async fn read_vote(&mut self) -> Result<Option<VoteT>, io::Error> {
        Ok(self.inner.lock().unwrap().vote)
    }
}

impl RaftLogStorage<TC> for LogStore {
    type LogReader = Self;

    async fn get_log_state(&mut self) -> Result<LogState<TC>, io::Error> {
        let g = self.inner.lock().unwrap();
        let last = g.ents.values().next_back().map(|e| e.log_id).or(g.last_purged);
        Ok(LogState { last_purged_log_id: g.last_purged, last_log_id: last })
    }
    async fn get_log_reader(&mut self) -> Self::LogReader {
        self.clone()
    }
    async fn save_vote(&mut self, vote: &VoteT) -> Result<(), io::Error> {
        let rec = {
            let mut g = self.inner.lock().unwrap();
            g.vote = Some(*vote);
            Self::hard_state_record(&g)
        };
        let (tx, rx) = mpsc::channel();
        self.tx.send(Op::Write { records: vec![rec], entries: 0, last: 0, done: Done::Wait(tx) }).map_err(io::Error::other)?;
        rx.recv().map_err(io::Error::other)?
    }
    async fn save_committed(&mut self, committed: Option<LogIdT>) -> Result<(), io::Error> {
        let rec = {
            let mut g = self.inner.lock().unwrap();
            g.committed = committed;
            Self::hard_state_record(&g)
        };
        // Not synced on its own: it reaches the disk with the next sync, as in the Go member.
        self.tx.send(Op::Write { records: vec![rec], entries: 0, last: 0, done: Done::Nothing }).map_err(io::Error::other)
    }
    async fn read_committed(&mut self) -> Result<Option<LogIdT>, io::Error> {
        Ok(self.inner.lock().unwrap().committed)
    }
    async fn append<I>(&mut self, entries: I, callback: IOFlushed<TC>) -> Result<(), io::Error>
    where
        I: IntoIterator<Item = Ent> + Send,
        I::IntoIter: Send,
    {
        let mut records = Vec::new();
        let mut n = 0;
        let mut last = 0;
        {
            let mut g = self.inner.lock().unwrap();
            for e in entries {
                let ge = to_go(&e)?;
                let i = ge.index.unwrap();
                let ph = seg::sha256(ge.data());
                // After a snapshot replaced this member's log, the chain restarts at zero.
                let prev = g.chains.get(&(i - 1)).copied().unwrap_or([0u8; 32]);
                let c = seg::chain_next(&prev, i, ge.term.unwrap(), ge.typ.unwrap_or(0) as u8, &ph);
                g.chains.split_off(&i);
                g.chains.insert(i, c);
                let mut rec = Vec::new();
                seg::append_record(&mut rec, seg::REC_ENTRY, &seg::entry_body(&ph, &c, &ge.encode()));
                records.push(rec);
                g.ents.split_off(&e.log_id.index);
                g.ents.insert(e.log_id.index, e);
                n += 1;
                last = i;
            }
        }
        self.tx.send(Op::Write { records, entries: n, last, done: Done::Flushed(callback) }).map_err(io::Error::other)
    }
    async fn truncate_after(&mut self, last: Option<LogIdT>) -> Result<(), io::Error> {
        let from_go = last.map(|l| l.index + 2).unwrap_or(1);
        {
            let mut g = self.inner.lock().unwrap();
            g.ents.split_off(&(from_go - 1));
            g.chains.split_off(&from_go);
        }
        eprintln!("raft log: truncating from index {from_go}");
        self.tx.send(Op::Truncate { from: from_go }).map_err(io::Error::other)
    }
    async fn purge(&mut self, log_id: LogIdT) -> Result<(), io::Error> {
        let (t, i) = go_of(&log_id);
        {
            let mut g = self.inner.lock().unwrap();
            g.ents = g.ents.split_off(&(log_id.index + 1));
            g.chains = g.chains.split_off(&i);
            g.last_purged = Some(log_id);
        }
        self.tx.send(Op::Purge { upto: i, term: t }).map_err(io::Error::other)
    }
}

// ---- The state machine on SQLite ----

/// The pragmas of internal/store/internal/sqlite: WAL, synchronous NORMAL, and F_FULLFSYNC for
/// SQLite's own syncs on macOS. One difference: the Go member turns automatic checkpoints off and
/// copies the WAL in a background goroutine; this spike lets SQLite checkpoint inline on commit
/// at 16 MiB (4096 pages).
pub fn open_db(path: &Path) -> rusqlite::Result<Connection> {
    let c = Connection::open(path)?;
    c.execute_batch(
        "PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL; PRAGMA wal_autocheckpoint=4096;
         PRAGMA journal_size_limit=67108864; PRAGMA busy_timeout=5000; PRAGMA cache_size=-65536;
         PRAGMA fullfsync=1; PRAGMA checkpoint_fullfsync=1;
         CREATE TABLE IF NOT EXISTS store_meta (id INTEGER PRIMARY KEY CHECK (id = 1),
           applied_index INTEGER NOT NULL, applied_term INTEGER NOT NULL, membership TEXT);
         INSERT OR IGNORE INTO store_meta (id, applied_index, applied_term) VALUES (1, 0, 0);
         CREATE TABLE IF NOT EXISTS store_failed_entries (idx INTEGER PRIMARY KEY, reason TEXT NOT NULL);",
    )?;
    Ok(c)
}

/// kvmember's test applier: put KEY VALUE..., check KEY..., anything else fails the entry.
pub fn apply_kv(tx: &Connection, index: u64, payload: &[u8]) -> Result<Vec<u8>, String> {
    let s = std::str::from_utf8(payload).map_err(|e| e.to_string())?;
    let f: Vec<&str> = s.split_whitespace().collect();
    match f.first().copied() {
        Some("put") if f.len() >= 2 => {
            tx.execute_batch("CREATE TABLE IF NOT EXISTS kv (key TEXT PRIMARY KEY, value TEXT NOT NULL, idx INTEGER NOT NULL, applies INTEGER NOT NULL)")
                .map_err(|e| e.to_string())?;
            tx.execute(
                "INSERT INTO kv (key, value, idx, applies) VALUES (?1, ?2, ?3, 1)
                 ON CONFLICT (key) DO UPDATE SET value = excluded.value, idx = excluded.idx, applies = applies + 1",
                params![f[1], f[2..].join(" "), index as i64],
            )
            .map_err(|e| e.to_string())?;
            Ok(b"ok".to_vec())
        }
        Some("check") => {
            let has: i64 = tx.query_row("SELECT count(*) FROM sqlite_schema WHERE name = 'kv'", [], |r| r.get(0)).map_err(|e| e.to_string())?;
            let mut out = String::new();
            for k in &f[1..] {
                let (idx, applies): (i64, i64) = if has > 0 {
                    tx.query_row("SELECT idx, applies FROM kv WHERE key = ?1", [k], |r| Ok((r.get(0)?, r.get(1)?))).optional().map_err(|e| e.to_string())?.unwrap_or((0, 0))
                } else {
                    (0, 0)
                };
                out.push_str(&format!("{k} {idx} {applies}\n"));
            }
            Ok(out.into_bytes())
        }
        _ => Err(format!("unknown operation {:?}", f.first().unwrap_or(&""))),
    }
}

pub const ENVELOPE: usize = 17; // version 1, then a 16-byte proposal ID, as the Go member

#[derive(Default)]
pub struct SnapStats {
    pub builds: AtomicU64,
    pub build_ms: AtomicU64,
    pub build_bytes: AtomicU64,
    pub installs: AtomicU64,
    pub install_ms: AtomicU64,
}

pub struct Sm {
    pub db: Mutex<Connection>,
    pub path: PathBuf,
    pub snap_dir: PathBuf,
    pub applied: Arc<AtomicU64>,
    pub stats: Arc<SnapStats>,
}

fn meta_of(c: &Connection) -> rusqlite::Result<(u64, u64, Option<String>)> {
    c.query_row("SELECT applied_index, applied_term, membership FROM store_meta WHERE id = 1", [], |r| Ok((r.get::<_, i64>(0)? as u64, r.get::<_, i64>(1)? as u64, r.get(2)?)))
}

fn snapshot_meta(index: u64, term: u64, membership: Option<String>) -> io::Result<SnapshotMetaOf<TC>> {
    let mem: StoredMembershipOf<TC> = match membership {
        Some(s) => serde_json::from_str(&s).map_err(io::Error::other)?,
        None => StoredMembershipOf::<TC>::default(),
    };
    Ok(SnapshotMetaOf::<TC> {
        last_log_id: if index > 0 { Some(log_id(term, index)) } else { None },
        last_membership: mem,
    })
}

fn write_synced(path: &Path, data: &[u8]) -> io::Result<()> {
    let tmp = path.with_extension("tmp");
    let mut f = fs::File::create(&tmp)?;
    f.write_all(data)?;
    seg::full_sync(&f)?;
    fs::rename(&tmp, path)?;
    seg::sync_dir(path.parent().unwrap())
}

impl Sm {
    pub fn open(dir: &Path) -> rusqlite::Result<Sm> {
        let path = dir.join("state.db");
        let db = open_db(&path)?;
        let (a, _, _) = meta_of(&db)?;
        let snap_dir = dir.join("snap");
        let _ = fs::create_dir_all(&snap_dir);
        Ok(Sm { db: Mutex::new(db), path, snap_dir, applied: Arc::new(AtomicU64::new(a)), stats: Arc::new(SnapStats::default()) })
    }

    /// Applies entries in one transaction, with the applied index in the same transaction, and
    /// returns each one's reply. A failed entry rolls back to its savepoint and is recorded.
    pub fn apply_batch(&mut self, ents: &[Ent]) -> rusqlite::Result<Vec<Reply>> {
        let mut g = self.db.lock().unwrap();
        let tx = g.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let mut replies = Vec::with_capacity(ents.len());
        let mut membership: Option<String> = None;
        for e in ents {
            let (_, idx) = go_of(&e.log_id);
            let mut reply = Reply { index: idx, result: None, failed: String::new() };
            match &e.payload {
                EntryPayload::Blank => {}
                EntryPayload::Membership(m) => {
                    let sm = StoredMembershipOf::<TC>::new(Some(e.log_id), m.clone());
                    membership = Some(serde_json::to_string(&sm).unwrap());
                }
                EntryPayload::Normal(Data(d)) => {
                    if d.len() < ENVELOPE || d[0] != 1 {
                        reply.failed = "envelope not version 1".into();
                    } else {
                        tx.execute_batch("SAVEPOINT e")?;
                        match apply_kv(&tx, idx, &d[ENVELOPE..]) {
                            Ok(r) => {
                                tx.execute_batch("RELEASE e")?;
                                reply.result = Some(r);
                            }
                            Err(why) => {
                                tx.execute_batch("ROLLBACK TO e; RELEASE e")?;
                                tx.execute("INSERT INTO store_failed_entries (idx, reason) VALUES (?1, ?2)", params![idx as i64, why])?;
                                reply.failed = why;
                            }
                        }
                    }
                }
            }
            replies.push(reply);
        }
        if let Some(last) = ents.last() {
            let (t, i) = go_of(&last.log_id);
            tx.execute("UPDATE store_meta SET applied_index = ?1, applied_term = ?2 WHERE id = 1", params![i as i64, t as i64])?;
            if let Some(m) = membership {
                tx.execute("UPDATE store_meta SET membership = ?1 WHERE id = 1", [m])?;
            }
            tx.commit()?;
            self.applied.store(i, Ordering::Relaxed);
        }
        Ok(replies)
    }

    fn current_snapshot(&self) -> io::Result<Option<SnapT>> {
        let mp = self.snap_dir.join("snapshot.json");
        if !mp.exists() {
            return Ok(None);
        }
        let meta: SnapshotMetaOf<TC> = serde_json::from_slice(&fs::read(&mp)?).map_err(io::Error::other)?;
        let data = fs::read(self.snap_dir.join("snapshot.db"))?;
        Ok(Some(SnapT { meta, snapshot: data }))
    }
}

impl RaftStateMachine<TC> for Sm {
    type SnapshotData = Vec<u8>;
    type SnapshotBuilder = Builder;

    async fn applied_state(&mut self) -> Result<(Option<LogIdT>, StoredMembershipOf<TC>), io::Error> {
        let (i, t, m) = meta_of(&self.db.lock().unwrap()).map_err(io::Error::other)?;
        let meta = snapshot_meta(i, t, m)?;
        Ok((meta.last_log_id, meta.last_membership))
    }

    async fn apply<Strm>(&mut self, mut entries: Strm) -> Result<(), io::Error>
    where Strm: futures_util::Stream<Item = Result<EntryResponder<TC>, io::Error>> + Unpin + Send {
        let mut batch = Vec::new();
        let mut responders = Vec::new();
        while let Some((e, r)) = entries.try_next().await? {
            batch.push(e);
            responders.push(r);
        }
        if batch.is_empty() {
            return Ok(());
        }
        let replies = tokio::task::block_in_place(|| self.apply_batch(&batch)).map_err(io::Error::other)?;
        for (r, reply) in responders.into_iter().zip(replies) {
            if let Some(r) = r {
                r.send(reply);
            }
        }
        Ok(())
    }

    async fn get_snapshot_builder(&mut self) -> Self::SnapshotBuilder {
        Builder { db: self.path.clone(), snap_dir: self.snap_dir.clone(), stats: self.stats.clone() }
    }

    /// Replaces the database with the snapshot's: the old WAL is copied in and removed first, so
    /// it cannot be applied to the new file, then the new file is renamed into place.
    async fn install_snapshot(&mut self, meta: &SnapshotMetaOf<TC>, snapshot: Vec<u8>) -> Result<(), io::Error> {
        let t0 = Instant::now();
        let tmp = self.snap_dir.join("install.db");
        write_synced(&tmp, &snapshot)?;
        {
            let c = Connection::open(&tmp).map_err(io::Error::other)?;
            let (i, t, _) = meta_of(&c).map_err(io::Error::other)?;
            let want = meta.last_log_id.map(|l| go_of(&l)).unwrap_or((0, 0));
            if (t, i) != want {
                return Err(io::Error::other(format!("snapshot holds applied {t}-{i}, its metadata says {}-{}", want.0, want.1)));
            }
        }
        let mut g = self.db.lock().unwrap();
        g.execute_batch("PRAGMA wal_checkpoint(TRUNCATE)").map_err(io::Error::other)?;
        *g = Connection::open_in_memory().map_err(io::Error::other)?;
        for x in ["state.db-wal", "state.db-shm"] {
            let _ = fs::remove_file(self.path.with_file_name(x));
        }
        seg::sync_dir(self.path.parent().unwrap())?;
        fs::rename(&tmp, &self.path)?;
        seg::sync_dir(self.path.parent().unwrap())?;
        *g = open_db(&self.path).map_err(io::Error::other)?;
        let (i, _, _) = meta_of(&g).map_err(io::Error::other)?;
        self.applied.store(i, Ordering::Relaxed);
        drop(g);
        write_synced(&self.snap_dir.join("snapshot.db"), &snapshot)?;
        write_synced(&self.snap_dir.join("snapshot.json"), &serde_json::to_vec(meta).map_err(io::Error::other)?)?;
        self.stats.installs.fetch_add(1, Ordering::Relaxed);
        self.stats.install_ms.store(t0.elapsed().as_millis() as u64, Ordering::Relaxed);
        eprintln!("snapshot installed: applied {i}, {} bytes, {} ms", snapshot.len(), t0.elapsed().as_millis());
        Ok(())
    }

    async fn get_current_snapshot(&mut self) -> Result<Option<SnapT>, io::Error> {
        self.current_snapshot()
    }
}

/// Builds a snapshot with VACUUM INTO on a connection of its own, so applies go on meanwhile.
/// The copy is consistent at one point, and its store_meta row says which index that is.
pub struct Builder {
    db: PathBuf,
    snap_dir: PathBuf,
    stats: Arc<SnapStats>,
}

impl RaftSnapshotBuilder<TC> for Builder {
    type SnapshotData = Vec<u8>;
    async fn build_snapshot(&mut self) -> Result<SnapT, io::Error> {
        let (db, dir, stats) = (self.db.clone(), self.snap_dir.clone(), self.stats.clone());
        tokio::task::spawn_blocking(move || -> io::Result<SnapT> {
            let t0 = Instant::now();
            let tmp = dir.join("build.db");
            let _ = fs::remove_file(&tmp);
            let c = Connection::open(&db).map_err(io::Error::other)?;
            c.execute("VACUUM INTO ?1", [tmp.to_str().unwrap()]).map_err(io::Error::other)?;
            drop(c);
            let (i, t, m) = meta_of(&Connection::open(&tmp).map_err(io::Error::other)?).map_err(io::Error::other)?;
            let meta = snapshot_meta(i, t, m)?;
            seg::full_sync(&fs::File::open(&tmp)?)?;
            fs::rename(&tmp, dir.join("snapshot.db"))?;
            write_synced(&dir.join("snapshot.json"), &serde_json::to_vec(&meta).map_err(io::Error::other)?)?;
            let data = fs::read(dir.join("snapshot.db"))?;
            stats.builds.fetch_add(1, Ordering::Relaxed);
            stats.build_ms.store(t0.elapsed().as_millis() as u64, Ordering::Relaxed);
            stats.build_bytes.store(data.len() as u64, Ordering::Relaxed);
            eprintln!("snapshot built: applied {i}, {} bytes, {} ms", data.len(), t0.elapsed().as_millis());
            Ok(SnapT { meta, snapshot: data })
        })
        .await
        .map_err(io::Error::other)?
    }
}

// ---- Offline: rebuild from the snapshot and the log, digest, check ----

/// Applies every entry of the log under dir after the snapshot's index (or from the start when
/// there is no snapshot) into a new database at out, starting from a copy of the snapshot.
pub fn rebuild(dir: &Path, out: &Path) -> Result<(u64, u64), String> {
    for x in ["", "-wal", "-shm"] {
        let _ = fs::remove_file(format!("{}{x}", out.display()));
    }
    let snap = dir.join("snap").join("snapshot.db");
    let mut from = 0;
    if snap.exists() {
        fs::copy(&snap, out).map_err(|e| e.to_string())?;
        from = meta_of(&Connection::open(out).map_err(|e| e.to_string())?).map_err(|e| e.to_string())?.0;
    }
    let rd = seg::read_dir(dir)?;
    let mut ents: BTreeMap<u64, pb::Entry> = BTreeMap::new();
    for r in rd.records.iter().filter(|r| r.typ == seg::REC_ENTRY) {
        let g = pb::Entry::decode(&r.body[64..])?;
        let i = g.index.unwrap_or(0);
        ents.split_off(&i);
        ents.insert(i, g);
    }
    let parent = out.parent().unwrap();
    let tmpdir = parent.join(format!(".rebuild-{}", std::process::id()));
    let _ = fs::create_dir_all(&tmpdir);
    fs::rename(out, tmpdir.join("state.db")).ok();
    let mut sm = Sm::open(&tmpdir).map_err(|e| e.to_string())?;
    let mut batch = Vec::new();
    let mut n = 0;
    for g in ents.values().filter(|g| g.index.unwrap_or(0) > from) {
        batch.push(from_go(g)?);
        n += 1;
        if batch.len() == 1000 {
            sm.apply_batch(&batch).map_err(|e| e.to_string())?;
            batch.clear();
        }
    }
    if !batch.is_empty() {
        sm.apply_batch(&batch).map_err(|e| e.to_string())?;
    }
    drop(sm);
    fs::rename(tmpdir.join("state.db"), out).map_err(|e| e.to_string())?;
    for x in ["state.db-wal", "state.db-shm"] {
        let p = tmpdir.join(x);
        if p.exists() {
            fs::rename(&p, format!("{}{}", out.display(), &x[8..])).ok();
        }
    }
    let _ = fs::remove_dir_all(&tmpdir);
    Ok((from, n))
}

/// SHA-256 over the kv table in key order, and the row count.
pub fn digest(db: &Path) -> Result<(String, u64), String> {
    use sha2::Digest;
    let c = Connection::open_with_flags(db, rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY).map_err(|e| e.to_string())?;
    let has: i64 = c.query_row("SELECT count(*) FROM sqlite_schema WHERE name = 'kv'", [], |r| r.get(0)).map_err(|e| e.to_string())?;
    let mut h = sha2::Sha256::new();
    let mut n = 0;
    if has > 0 {
        let mut st = c.prepare("SELECT key, value, idx, applies FROM kv ORDER BY key").map_err(|e| e.to_string())?;
        let mut rows = st.query([]).map_err(|e| e.to_string())?;
        while let Some(r) = rows.next().map_err(|e| e.to_string())? {
            let (k, v, i, a): (String, String, i64, i64) = (r.get(0).unwrap(), r.get(1).unwrap(), r.get(2).unwrap(), r.get(3).unwrap());
            h.update(format!("{k}\t{v}\t{i}\t{a}\n").as_bytes());
            n += 1;
        }
    }
    Ok((hex::encode(h.finalize()), n))
}

/// Holds the database to the client's record: every acknowledged key present once, at the index
/// it was acknowledged with; no key applied twice.
pub fn check(db: &Path, acks: &[PathBuf]) -> Result<bool, String> {
    let c = Connection::open_with_flags(db, rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY).map_err(|e| e.to_string())?;
    let mut rows: HashMap<String, (i64, i64)> = HashMap::new();
    let mut st = c.prepare("SELECT key, idx, applies FROM kv").map_err(|e| e.to_string())?;
    let mut q = st.query([]).map_err(|e| e.to_string())?;
    while let Some(r) = q.next().map_err(|e| e.to_string())? {
        rows.insert(r.get(0).unwrap(), (r.get(1).unwrap(), r.get(2).unwrap()));
    }
    let (mut acked, mut unknown, mut lost, mut wrong, mut unknown_present) = (0, 0, 0, 0, 0);
    for p in acks {
        let t = fs::read_to_string(p).map_err(|e| e.to_string())?;
        for l in t.lines() {
            let f: Vec<&str> = l.split_whitespace().collect();
            if f.len() < 3 {
                continue;
            }
            let idx: i64 = f[2].parse().unwrap_or(0);
            match f[1] {
                "ack" => {
                    acked += 1;
                    match rows.get(f[0]) {
                        None => {
                            lost += 1;
                            if lost <= 5 {
                                println!("LOST: {} acknowledged at index {idx}, not in the database", f[0]);
                            }
                        }
                        Some((i, a)) if (idx > 0 && *i != idx) || *a != 1 => {
                            wrong += 1;
                            if wrong <= 5 {
                                println!("WRONG: {} acknowledged at {idx}, database has index {i} applied {a} times", f[0]);
                            }
                        }
                        _ => {}
                    }
                }
                _ => {
                    unknown += 1;
                    if rows.contains_key(f[0]) {
                        unknown_present += 1;
                    }
                }
            }
        }
    }
    let twice = rows.values().filter(|(_, a)| *a > 1).count();
    println!(
        "acknowledged {acked}: lost {lost}, wrong index or applied more than once {wrong}; outcome unknown {unknown} (of them applied {unknown_present}); rows applied twice {twice}; rows {}",
        rows.len()
    );
    Ok(lost == 0 && wrong == 0 && twice == 0)
}
