//! The state machine on SQLite: tables, the applier and its verdicts, readers, checkpoints,
//! snapshot files, the start rules for the database; the only crate that names `rusqlite`.
//! Owned by track S.
//!
//! Slice S1 built the tables, the applier with its verdicts, and the readers; S2 the checkpoints
//! off the commit and the database's side of the start rules (`start`); S3 the snapshot files
//! (`snap`). The store knows no kind and never decodes a field value: fields are kept as one
//! encoded column, each value keyed by its field identity (PLAN.md, open decision 1).
//!
//! No system call here needs `unsafe`.
#![forbid(unsafe_code)]

pub mod payload;
mod read;
pub mod snap;
mod start;

pub use read::{OpenReadError, Readers, SqlReader, file_reader};
pub use start::{Checkpointer, Marker, Probe, WalCounts, WalView, file_sum, meta_page, probe, remove_database, remove_marker, side_files, trust};

use ng_model::{
    Body, Class, Committed, FieldId, Fields, Hash, Id, Index, Obligation, Op, Proposal, Raw, RowOp,
    State, Verdict,
};
use rusqlite::{Connection, OpenFlags, OptionalExtension, TransactionBehavior, params};
use start::Wal;
use std::fmt;
use std::path::{Path, PathBuf};
use std::sync::Arc;

/// The release of this build's applier: the one the stamp names, and the newest cluster version
/// it runs a store at (ADR 0020).
pub const RELEASE: u32 = if cfg!(feature = "next-release") { 2 } else { 1 };
/// The code of a store that needs a later release than this one: its database or a snapshot is
/// at a cluster version above `RELEASE`, or its log holds an entry that brings it to one or was
/// written at one. A start is refused with it, and the applier halts with it.
pub const STORE_NEWER: &str = "P0506";
/// The code of a store too old for this release: a release carries the store of the one before it,
/// and of no earlier one (ADR 0020).
pub const STORE_OLDER: &str = "P0527";
/// The layout of the state database.
pub const FORMAT: i64 = 1;
/// `replaced_at` and `until` of a row that is still current.
pub(crate) const NEVER: i64 = i64::MAX;

const SCHEMA: &str = "
CREATE TABLE IF NOT EXISTS meta (
  one INTEGER PRIMARY KEY CHECK (one = 1),
  store BLOB NOT NULL,
  format INTEGER NOT NULL,
  applied_index INTEGER, applied_term INTEGER,
  change INTEGER NOT NULL,
  chain BLOB,
  membership_index INTEGER, membership_term INTEGER, membership BLOB,
  time INTEGER NOT NULL, running INTEGER NOT NULL,
  cluster_version INTEGER NOT NULL,
  stamp_release INTEGER NOT NULL, stamp_index INTEGER
);
CREATE TABLE IF NOT EXISTS objects (
  id BLOB PRIMARY KEY, tenant BLOB NOT NULL, kind BLOB NOT NULL, kind_rev INTEGER NOT NULL,
  class INTEGER NOT NULL, state INTEGER NOT NULL, name TEXT NOT NULL, rev INTEGER NOT NULL,
  idx INTEGER NOT NULL, writer BLOB NOT NULL, target BLOB, fields BLOB NOT NULL
) WITHOUT ROWID;
CREATE UNIQUE INDEX IF NOT EXISTS objects_live_name ON objects (tenant, kind, name) WHERE state = 0;
CREATE INDEX IF NOT EXISTS objects_by_name ON objects (tenant, kind, name, id);
CREATE TABLE IF NOT EXISTS history (
  id BLOB NOT NULL, rev INTEGER NOT NULL, op INTEGER NOT NULL, changed BLOB NOT NULL,
  tenant BLOB NOT NULL, kind BLOB NOT NULL, kind_rev INTEGER NOT NULL, class INTEGER NOT NULL,
  state INTEGER NOT NULL, name TEXT NOT NULL, writer BLOB NOT NULL, target BLOB,
  fields BLOB NOT NULL, written_at INTEGER NOT NULL, replaced_at INTEGER NOT NULL,
  PRIMARY KEY (id, rev)
) WITHOUT ROWID;
CREATE INDEX IF NOT EXISTS history_by_name ON history (tenant, kind, name, id);
CREATE INDEX IF NOT EXISTS history_by_name_live ON history (tenant, kind, name, replaced_at) WHERE state = 0;
CREATE INDEX IF NOT EXISTS history_by_target ON history (target) WHERE target IS NOT NULL;
CREATE INDEX IF NOT EXISTS history_by_written ON history (written_at);
CREATE TABLE IF NOT EXISTS refs (
  holder BLOB NOT NULL, field INTEGER NOT NULL, pos INTEGER NOT NULL, kind BLOB NOT NULL,
  tenant BLOB NOT NULL, name TEXT NOT NULL, target BLOB, obligation INTEGER NOT NULL,
  since INTEGER NOT NULL,
  PRIMARY KEY (holder, field, pos)
) WITHOUT ROWID;
CREATE INDEX IF NOT EXISTS refs_by_target ON refs (target, obligation, holder, field, pos) WHERE target IS NOT NULL;
CREATE INDEX IF NOT EXISTS refs_waiting ON refs (tenant, kind, name, obligation, holder, field, pos) WHERE target IS NULL;
CREATE TABLE IF NOT EXISTS ref_history (
  holder BLOB NOT NULL, field INTEGER NOT NULL, pos INTEGER NOT NULL, kind BLOB NOT NULL,
  tenant BLOB NOT NULL, name TEXT NOT NULL, target BLOB, obligation INTEGER NOT NULL,
  since INTEGER NOT NULL, until INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS ref_history_by_holder ON ref_history (holder, field, pos, since);
CREATE INDEX IF NOT EXISTS ref_history_by_target ON ref_history (target, since);
CREATE INDEX IF NOT EXISTS ref_history_waiting ON ref_history (tenant, kind, name) WHERE target IS NULL;
CREATE TABLE IF NOT EXISTS resolved (
  tenant BLOB NOT NULL, kind BLOB NOT NULL, name TEXT NOT NULL, idx INTEGER NOT NULL,
  after INTEGER NOT NULL, target BLOB NOT NULL UNIQUE,
  PRIMARY KEY (tenant, kind, name, idx)
) WITHOUT ROWID;
CREATE TABLE IF NOT EXISTS requests (
  actor BLOB NOT NULL, id BLOB NOT NULL, content BLOB NOT NULL, idx INTEGER NOT NULL,
  reply BLOB NOT NULL,
  PRIMARY KEY (actor, id)
) WITHOUT ROWID;
CREATE TABLE IF NOT EXISTS entries (
  idx INTEGER PRIMARY KEY, time INTEGER NOT NULL, running INTEGER NOT NULL,
  tenant BLOB NOT NULL, actor BLOB NOT NULL, body_type INTEGER NOT NULL, body BLOB NOT NULL,
  verdict INTEGER NOT NULL, bytes INTEGER NOT NULL, request BLOB
);
CREATE INDEX IF NOT EXISTS entries_by_time ON entries (time);
CREATE INDEX IF NOT EXISTS entries_by_tenant ON entries (tenant, verdict, body_type);
";

/// The applied membership: the entry that carried it, and its payload as the log holds it.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct AppliedMembership {
    pub index: u64,
    pub term: u64,
    pub payload: Vec<u8>,
}

/// The `meta` row.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Meta {
    pub store: [u8; 16],
    /// The last entry applied, of any kind: index and term.
    pub applied: Option<(u64, u64)>,
    /// The last entry Applied: the read point's `change`.
    pub change: u64,
    /// The log's chain at the applied index.
    pub chain: Option<[u8; 32]>,
    pub membership: Option<AppliedMembership>,
    pub time: i64,
    pub running: i64,
    pub cluster_version: u32,
    /// The release of the applier that applied the last entry, and that entry's index.
    pub stamp_release: u32,
    pub stamp_index: Option<u64>,
}

/// Why the state database could not be opened.
#[derive(Debug)]
pub enum DbError {
    OtherStore { found: [u8; 16] },
    Format(i64),
    Sql(String),
}

impl fmt::Display for DbError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            DbError::OtherStore { found } => write!(f, "the state database belongs to store {}", hex(found)),
            DbError::Format(v) => write!(f, "the state database has layout {v}, this build reads {FORMAT}"),
            DbError::Sql(e) => write!(f, "{e}"),
        }
    }
}

fn sqlerr(e: rusqlite::Error) -> DbError {
    DbError::Sql(e.to_string())
}

pub fn hex(b: &[u8]) -> String {
    b.iter().map(|x| format!("{x:02x}")).collect()
}

/// One entry for the applier.
pub enum Item<'a> {
    Blank,
    /// A membership entry's payload, kept as the log holds it.
    Membership(&'a [u8]),
    /// A normal entry's payload: format byte, release, JSON.
    Normal(&'a [u8]),
}

pub struct ApplyEntry<'a> {
    pub index: u64,
    pub term: u64,
    pub item: Item<'a>,
}

/// An entry the applier could not apply for a reason outside the named verdicts. The member
/// halts, naming it.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Halt {
    pub index: u64,
    pub why: String,
}

impl fmt::Display for Halt {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "entry {}: {}", self.index, self.why)
    }
}

/// The state database and its only writer.
pub struct Db {
    conn: Connection,
    meta: Meta,
    path: PathBuf,
    wal: Arc<Wal>,
}

fn open_conn(path: &Path) -> rusqlite::Result<Connection> {
    let c = Connection::open_with_flags(
        path,
        OpenFlags::SQLITE_OPEN_READ_WRITE | OpenFlags::SQLITE_OPEN_CREATE | OpenFlags::SQLITE_OPEN_NO_MUTEX,
    )?;
    // WAL and synchronous=NORMAL, never OFF. The automatic checkpoint is turned off where the
    // applier's hook is set (start.rs).
    c.execute_batch(
        "PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL; PRAGMA cache_size=-65536;
         PRAGMA foreign_keys=OFF; PRAGMA busy_timeout=5000;",
    )?;
    c.set_prepared_statement_cache_capacity(64);
    Ok(c)
}

fn i(v: u64) -> i64 {
    v as i64
}

fn read_meta(c: &Connection) -> rusqlite::Result<Option<(Meta, i64)>> {
    c.query_row(
        "SELECT store, format, applied_index, applied_term, change, chain, membership_index,
                membership_term, membership, time, running, cluster_version, stamp_release, stamp_index
         FROM meta WHERE one = 1",
        [],
        |r| {
            let ai: Option<i64> = r.get(2)?;
            let at: Option<i64> = r.get(3)?;
            let mi: Option<i64> = r.get(6)?;
            let mt: Option<i64> = r.get(7)?;
            let mp: Option<Vec<u8>> = r.get(8)?;
            let membership = match (mi, mt, mp) {
                (Some(index), Some(term), Some(payload)) => Some(AppliedMembership { index: index as u64, term: term as u64, payload }),
                _ => None,
            };
            Ok((
                Meta {
                    store: r.get(0)?,
                    applied: ai.zip(at).map(|(a, b)| (a as u64, b as u64)),
                    change: r.get::<_, i64>(4)? as u64,
                    chain: r.get(5)?,
                    membership,
                    time: r.get(9)?,
                    running: r.get(10)?,
                    cluster_version: r.get(11)?,
                    stamp_release: r.get(12)?,
                    stamp_index: r.get::<_, Option<i64>>(13)?.map(|v| v as u64),
                },
                r.get(1)?,
            ))
        },
    )
    .optional()
}

fn write_meta(c: &Connection, m: &Meta) -> rusqlite::Result<()> {
    let (ai, at) = match m.applied {
        Some((a, b)) => (Some(i(a)), Some(i(b))),
        None => (None, None),
    };
    let (mi, mt, mp) = match &m.membership {
        Some(x) => (Some(i(x.index)), Some(i(x.term)), Some(x.payload.as_slice())),
        None => (None, None, None),
    };
    c.prepare_cached(
        "UPDATE meta SET applied_index = ?1, applied_term = ?2, change = ?3, chain = ?4,
           membership_index = ?5, membership_term = ?6, membership = ?7, time = ?8, running = ?9,
           cluster_version = ?10, stamp_release = ?11, stamp_index = ?12 WHERE one = 1",
    )?
    .execute(params![
        ai,
        at,
        i(m.change),
        m.chain.as_ref().map(|c| &c[..]),
        mi,
        mt,
        mp,
        m.time,
        m.running,
        m.cluster_version,
        m.stamp_release,
        m.stamp_index.map(i)
    ])?;
    Ok(())
}

impl Db {
    /// Opens the state database at `path`, making it for `store` when it does not exist. A
    /// database of another store refuses.
    pub fn open(path: &Path, store: [u8; 16]) -> Result<Db, DbError> {
        let mut conn = open_conn(path).map_err(sqlerr)?;
        let page: i64 = conn.query_row("PRAGMA page_size", [], |r| r.get(0)).map_err(sqlerr)?;
        let wal = Wal::new(u64::try_from(page).unwrap_or(4096));
        start::hook(&mut conn, wal.clone()).map_err(sqlerr)?;
        conn.execute_batch(SCHEMA).map_err(sqlerr)?;
        let meta = match read_meta(&conn).map_err(sqlerr)? {
            Some((m, format)) => {
                if format != FORMAT {
                    return Err(DbError::Format(format));
                }
                if m.store != store {
                    return Err(DbError::OtherStore { found: m.store });
                }
                m
            }
            None => {
                conn.execute(
                    "INSERT INTO meta (one, store, format, change, time, running, cluster_version, stamp_release)
                     VALUES (1, ?1, ?2, 0, 0, 0, 0, 0)",
                    params![&store[..], FORMAT],
                )
                .map_err(sqlerr)?;
                read_meta(&conn).map_err(sqlerr)?.map(|(m, _)| m).ok_or_else(|| DbError::Sql("meta row missing".into()))?
            }
        };
        Ok(Db { conn, meta, path: path.to_path_buf(), wal })
    }

    pub fn meta(&self) -> &Meta {
        &self.meta
    }

    /// Starts the checkpointer on its own connection.
    pub fn start_checkpointer(&self) -> Result<Checkpointer, String> {
        Checkpointer::start(&self.path, self.wal.clone())
    }

    /// The applier's own checkpoints, run after its commit and its answers: past 16 MiB of
    /// write-ahead log with at most 1 MiB not copied, one passive checkpoint that copies the rest
    /// so that the next write restarts the log; past 48 MiB, one after the checkpointer's step.
    pub fn after_commit(&self) -> Result<(), String> {
        start::after_commit(&self.wal, &self.conn)
    }

    /// A replay's checkpoint after each group it applies: past 16 MiB of write-ahead log, one
    /// passive checkpoint after the checkpointer's step, so that the next group restarts the log.
    pub fn after_group(&self) -> Result<(), String> {
        start::after_group(&self.wal, &self.conn)
    }

    /// Bytes of write-ahead log not yet copied to the database file, at most.
    pub fn wal_pending(&self) -> u64 {
        self.wal.pending_bytes()
    }

    /// A handle on the write-ahead log's counts, for the member's status.
    pub fn wal_view(&self) -> WalView {
        WalView(self.wal.clone())
    }

    /// The install's last step (PLAN.md, "Snapshots"): every table of the database replaced by
    /// the snapshot's at `snap`, in one transaction on this connection, so readers go on and see
    /// the old state or the new, never a mix, and no file is replaced under an open connection.
    /// Then `meta` is read again and the write-ahead log copied past 16 MiB. A kill before the
    /// commit leaves the old state, which the next start finds below the newest snapshot and
    /// rebuilds from it. The caller has tested the snapshot (`snap::check`).
    pub fn install(&mut self, snap: &Path) -> Result<(), String> {
        fn tables(c: &Connection, schema: &str) -> Result<Vec<String>, String> {
            let sql = format!("SELECT name FROM {schema}.sqlite_schema WHERE type = 'table' AND name NOT LIKE 'sqlite_%' ORDER BY name");
            let mut st = c.prepare(&sql).map_err(|e| format!("list the tables of {schema}: {e}"))?;
            let rows = st.query_map([], |r| r.get::<_, String>(0)).map_err(|e| format!("list the tables of {schema}: {e}"))?;
            rows.collect::<Result<Vec<String>, _>>().map_err(|e| format!("list the tables of {schema}: {e}"))
        }
        let path = snap.to_string_lossy().into_owned();
        self.conn.execute("ATTACH DATABASE ?1 AS snap", [path.as_str()]).map_err(|e| format!("attach the snapshot: {e}"))?;
        let copied = (|| -> Result<(), String> {
            let theirs = tables(&self.conn, "snap")?;
            let ours = tables(&self.conn, "main")?;
            if theirs != ours {
                return Err(format!("the snapshot's tables {theirs:?} are not this database's {ours:?}"));
            }
            self.conn.execute_batch("BEGIN IMMEDIATE").map_err(|e| format!("begin: {e}"))?;
            for t in &ours {
                let q = format!("DELETE FROM main.\"{t}\"; INSERT INTO main.\"{t}\" SELECT * FROM snap.\"{t}\";");
                if let Err(e) = self.conn.execute_batch(&q) {
                    let _ = self.conn.execute_batch("ROLLBACK");
                    return Err(format!("copy table {t}: {e}"));
                }
            }
            if let Err(e) = self.conn.execute_batch("COMMIT") {
                let _ = self.conn.execute_batch("ROLLBACK");
                return Err(format!("commit: {e}"));
            }
            Ok(())
        })();
        let detached = self.conn.execute_batch("DETACH DATABASE snap").map_err(|e| format!("detach the snapshot: {e}"));
        copied?;
        detached?;
        let (m, format) = read_meta(&self.conn).map_err(|e| format!("read the installed meta: {e}"))?.ok_or("the installed database has no meta row")?;
        if format != FORMAT || m.store != self.meta.store {
            return Err(format!("the installed database is layout {format} of store {}", hex(&m.store)));
        }
        self.meta = m;
        start::after_group(&self.wal, &self.conn)
    }

    /// The clean stop: the whole write-ahead log checkpointed and truncated, the connection
    /// closed, the database synced and hashed, and the marker written at `marker`. Stop the
    /// checkpointer first. Any error leaves no marker, and the next start rebuilds.
    pub fn close_clean(self, marker: &Path) -> Result<Marker, String> {
        let Db { conn, meta, path, wal: _ } = self;
        start::close_clean(conn, &path, marker, &meta)
    }

    /// Applies one group of committed entries in one transaction: `BEGIN IMMEDIATE`, a savepoint
    /// per normal entry, `meta` written once, `COMMIT`. Returns each entry's answer, `None` for a
    /// blank or membership entry. `chain` is the log's chain at the group's last entry.
    pub fn apply_group(&mut self, entries: &[ApplyEntry<'_>], chain: [u8; 32]) -> Result<Vec<Option<Committed>>, Halt> {
        let Some(last) = entries.last() else {
            return Ok(Vec::new());
        };
        let first_index = entries[0].index;
        let tx = self
            .conn
            .transaction_with_behavior(TransactionBehavior::Immediate)
            .map_err(|e| Halt { index: first_index, why: format!("begin: {e}") })?;
        let mut meta = self.meta.clone();
        let mut out = Vec::with_capacity(entries.len());
        for e in entries {
            if let Some((ai, _)) = meta.applied
                && e.index <= ai
            {
                return Err(Halt { index: e.index, why: format!("already applied through {ai}") });
            }
            match e.item {
                Item::Blank => out.push(None),
                Item::Membership(p) => {
                    meta.membership = Some(AppliedMembership { index: e.index, term: e.term, payload: p.to_vec() });
                    out.push(None);
                }
                Item::Normal(p) => {
                    let c = apply_normal(&tx, e.index, p, &mut meta).map_err(|why| Halt { index: e.index, why })?;
                    out.push(Some(c));
                }
            }
            meta.applied = Some((e.index, e.term));
        }
        meta.chain = Some(chain);
        meta.stamp_release = RELEASE;
        meta.stamp_index = Some(last.index);
        write_meta(&tx, &meta).map_err(|e| Halt { index: last.index, why: format!("meta: {e}") })?;
        tx.commit().map_err(|e| Halt { index: last.index, why: format!("commit: {e}") })?;
        self.meta = meta;
        Ok(out)
    }
}

pub(crate) fn class_code(c: Class) -> i64 {
    match c {
        Class::Declared => 0,
        Class::Decision => 1,
    }
}
pub(crate) fn class_of(v: i64) -> rusqlite::Result<Class> {
    match v {
        0 => Ok(Class::Declared),
        1 => Ok(Class::Decision),
        _ => Err(bad_code("class", v)),
    }
}
pub(crate) fn state_code(s: State) -> i64 {
    match s {
        State::Live => 0,
        State::Retiring => 1,
        State::Retired => 2,
    }
}
pub(crate) fn state_of(v: i64) -> rusqlite::Result<State> {
    match v {
        0 => Ok(State::Live),
        1 => Ok(State::Retiring),
        2 => Ok(State::Retired),
        _ => Err(bad_code("state", v)),
    }
}
pub(crate) fn op_code(o: Op) -> i64 {
    match o {
        Op::Insert => 0,
        Op::Update => 1,
        Op::Retire => 2,
        Op::Tombstone => 3,
    }
}
pub(crate) fn op_of(v: i64) -> rusqlite::Result<Op> {
    match v {
        0 => Ok(Op::Insert),
        1 => Ok(Op::Update),
        2 => Ok(Op::Retire),
        3 => Ok(Op::Tombstone),
        _ => Err(bad_code("op", v)),
    }
}
pub(crate) fn obligation_code(o: Obligation) -> i64 {
    match o {
        Obligation::Dependency => 0,
        Obligation::BelongsTo => 1,
        Obligation::Evidence => 2,
    }
}
pub(crate) fn obligation_of(v: i64) -> rusqlite::Result<Obligation> {
    match v {
        0 => Ok(Obligation::Dependency),
        1 => Ok(Obligation::BelongsTo),
        2 => Ok(Obligation::Evidence),
        _ => Err(bad_code("obligation", v)),
    }
}
pub(crate) fn verdict_code(v: Verdict) -> i64 {
    match v {
        Verdict::Applied => 0,
        Verdict::Replayed => 1,
        Verdict::FailedStale => 2,
        Verdict::FailedRequest => 3,
        Verdict::FailedPrev => 4,
        Verdict::FailedIdentity => 5,
        Verdict::FailedName => 6,
        Verdict::FailedHeld => 7,
    }
}
pub(crate) fn verdict_of(v: i64) -> rusqlite::Result<Verdict> {
    match v {
        0 => Ok(Verdict::Applied),
        1 => Ok(Verdict::Replayed),
        2 => Ok(Verdict::FailedStale),
        3 => Ok(Verdict::FailedRequest),
        4 => Ok(Verdict::FailedPrev),
        5 => Ok(Verdict::FailedIdentity),
        6 => Ok(Verdict::FailedName),
        7 => Ok(Verdict::FailedHeld),
        _ => Err(bad_code("verdict", v)),
    }
}
pub(crate) fn body_code(b: &Body) -> i64 {
    match b {
        Body::Bootstrap { .. } => 0,
        Body::Changeset { .. } => 1,
        Body::Decision { .. } => 2,
        Body::Finalize { .. } => 3,
    }
}
fn bad_code(what: &str, v: i64) -> rusqlite::Error {
    rusqlite::Error::ToSqlConversionFailure(format!("{what} code {v}").into())
}

/// Fields as one column: for each, the field identity `u32`, the length `u32`, the value. The
/// store does not decode a value.
pub(crate) fn encode_fields(f: &Fields) -> Vec<u8> {
    let mut out = Vec::with_capacity(f.values().map(|v| v.0.len() + 8).sum());
    for (k, v) in f {
        out.extend_from_slice(&k.0.to_le_bytes());
        out.extend_from_slice(&(v.0.len() as u32).to_le_bytes());
        out.extend_from_slice(&v.0);
    }
    out
}

pub(crate) fn decode_fields(b: &[u8]) -> Result<Fields, String> {
    let mut f = Fields::new();
    let mut at = 0usize;
    while at < b.len() {
        if b.len() - at < 8 {
            return Err("a field header runs past the column".into());
        }
        let k = u32::from_le_bytes([b[at], b[at + 1], b[at + 2], b[at + 3]]);
        let n = u32::from_le_bytes([b[at + 4], b[at + 5], b[at + 6], b[at + 7]]) as usize;
        at += 8;
        if b.len() - at < n {
            return Err("a field value runs past the column".into());
        }
        f.insert(FieldId(k), Raw(b[at..at + n].to_vec()));
        at += n;
    }
    Ok(f)
}

fn encode_changed<'a>(ids: impl Iterator<Item = &'a FieldId>) -> Vec<u8> {
    let mut out = Vec::new();
    for k in ids {
        out.extend_from_slice(&k.0.to_le_bytes());
    }
    out
}

pub(crate) fn decode_changed(b: &[u8]) -> Vec<FieldId> {
    b.as_chunks::<4>().0.iter().map(|c| FieldId(u32::from_le_bytes(*c))).collect()
}

fn s<T>(r: rusqlite::Result<T>) -> Result<T, String> {
    r.map_err(|e| e.to_string())
}

fn opt_id(t: &Option<Id>) -> Option<&[u8]> {
    t.as_ref().map(|x| &x.0[..])
}

/// One normal entry, under its own savepoint. Its verdict is decided in PLAN.md's order: the
/// request, then `base`, then the rows (previous revision, identity, live name), then the hold.
fn apply_normal(tx: &Connection, index: u64, p: &[u8], meta: &mut Meta) -> Result<Committed, String> {
    let release = payload::release_of(p)?;
    if release > RELEASE {
        return Err(format!("{STORE_NEWER}: written at cluster version {release}, above this release, {RELEASE}: start release {release} or later"));
    }
    let st = payload::decode(p)?;
    // ADR 0020: a cluster version above this release is a later release's, and this one cannot
    // know what it means. Tested before the entry's other checks, which are that release's to
    // judge.
    let version = match &st.proposal.body {
        Body::Bootstrap { cluster_version } => Some(*cluster_version),
        Body::Finalize { to, .. } => Some(*to),
        Body::Changeset { .. } | Body::Decision { .. } => None,
    };
    if let Some(to) = version
        && to > RELEASE
    {
        return Err(format!("{STORE_NEWER}: it brings the store to cluster version {to}, above this release, {RELEASE}: start release {to} or later"));
    }
    if st.time < meta.time || st.running < meta.running {
        return Err(format!(
            "the stamp goes back: time {} running {} after time {} running {}",
            st.time, st.running, meta.time, meta.running
        ));
    }
    meta.time = st.time;
    meta.running = st.running;
    let prop = &st.proposal;
    let bytes = payload::counted(p.len(), prop);
    let answer = |verdict: Verdict, reply: Option<Vec<u8>>| Committed {
        index: Index(index),
        time: st.time,
        running: st.running,
        verdict,
        reply,
    };

    // 1. The request.
    if let Some(r) = &prop.request {
        let found: Option<(Vec<u8>, Vec<u8>)> = s(tx
            .prepare_cached("SELECT content, reply FROM requests WHERE actor = ?1 AND id = ?2")
            .and_then(|mut q| q.query_row(params![&r.actor.0[..], &r.id.0[..]], |row| Ok((row.get(0)?, row.get(1)?))).optional()))?;
        if let Some((content, reply)) = found {
            if content == r.content.0 {
                record_entry(tx, index, &st, prop, Verdict::Replayed, bytes)?;
                return Ok(answer(Verdict::Replayed, Some(reply)));
            }
            record_entry(tx, index, &st, prop, Verdict::FailedRequest, bytes)?;
            return Ok(answer(Verdict::FailedRequest, None));
        }
    }

    // 2. The read point it was evaluated at.
    if let Some(base) = prop.base
        && base.0 != meta.change
    {
        record_entry(tx, index, &st, prop, Verdict::FailedStale, bytes)?;
        return Ok(answer(Verdict::FailedStale, None));
    }

    // A finalize goes up, from the version the store is at: one that does not was evaluated at
    // another state of the store.
    if let Body::Finalize { from, to } = &prop.body
        && (*from != meta.cluster_version || to <= from)
    {
        record_entry(tx, index, &st, prop, Verdict::FailedStale, bytes)?;
        return Ok(answer(Verdict::FailedStale, None));
    }

    // 3. The rows, the references, what they resolve and the hold, under a savepoint.
    s(tx.execute_batch("SAVEPOINT entry"))?;
    match apply_changes(tx, index, prop)? {
        Some(failed) => {
            s(tx.execute_batch("ROLLBACK TO entry; RELEASE entry"))?;
            record_entry(tx, index, &st, prop, failed, bytes)?;
            Ok(answer(failed, None))
        }
        None => {
            s(tx.execute_batch("RELEASE entry"))?;
            let mut reply = None;
            if let Some(r) = &prop.request {
                s(tx.prepare_cached("INSERT INTO requests (actor, id, content, idx, reply) VALUES (?1, ?2, ?3, ?4, ?5)")
                    .and_then(|mut q| q.execute(params![&r.actor.0[..], &r.id.0[..], &r.content.0[..], i(index), &r.reply[..]])))?;
                reply = Some(r.reply.clone());
            }
            if let Some(to) = version {
                meta.cluster_version = to;
            }
            meta.change = index;
            record_entry(tx, index, &st, prop, Verdict::Applied, bytes)?;
            Ok(answer(Verdict::Applied, reply))
        }
    }
}

fn record_entry(tx: &Connection, index: u64, st: &payload::Stamped, p: &Proposal, v: Verdict, bytes: usize) -> Result<(), String> {
    let body = serde_json::to_vec(&p.body).map_err(|e| e.to_string())?;
    s(tx.prepare_cached(
        "INSERT INTO entries (idx, time, running, tenant, actor, body_type, body, verdict, bytes, request)
         VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10)",
    )
    .and_then(|mut q| {
        q.execute(params![
            i(index),
            st.time,
            st.running,
            &p.tenant.0[..],
            &p.actor.0[..],
            body_code(&p.body),
            body,
            verdict_code(v),
            bytes as i64,
            p.request.as_ref().map(|r| &r.id.0[..])
        ])
    }))?;
    Ok(())
}

/// The current row of an object, as the applier needs it.
struct Current {
    rev: u64,
    state: State,
    name: String,
    fields: Fields,
}

fn current(tx: &Connection, id: &Id) -> Result<Option<Current>, String> {
    let row: Option<(i64, i64, String, Vec<u8>)> = s(tx
        .prepare_cached("SELECT rev, state, name, fields FROM objects WHERE id = ?1")
        .and_then(|mut q| q.query_row([&id.0[..]], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?))).optional()))?;
    match row {
        None => Ok(None),
        Some((rev, state, name, fields)) => Ok(Some(Current {
            rev: rev as u64,
            state: s(state_of(state))?,
            name,
            fields: decode_fields(&fields)?,
        })),
    }
}

fn name_taken(tx: &Connection, op: &RowOp, except: Option<&Id>) -> Result<bool, String> {
    let holder: Option<Vec<u8>> = s(tx
        .prepare_cached("SELECT id FROM objects WHERE tenant = ?1 AND kind = ?2 AND name = ?3 AND state = 0")
        .and_then(|mut q| q.query_row(params![&op.tenant.0[..], &op.kind.0[..], &op.name], |r| r.get(0)).optional()))?;
    Ok(match (holder, except) {
        (None, _) => false,
        (Some(h), Some(me)) => h != me.0,
        (Some(_), None) => true,
    })
}

fn put_object(tx: &Connection, index: u64, op: &RowOp, state: State, fields: &Fields, insert: bool) -> Result<(), String> {
    // A plain insert or update: a conflict on the live-name index is an error that halts, never
    // a row replaced in silence.
    let sql = if insert {
        "INSERT INTO objects (id, tenant, kind, kind_rev, class, state, name, rev, idx, writer, target, fields)
         VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12)"
    } else {
        "UPDATE objects SET tenant = ?2, kind = ?3, kind_rev = ?4, class = ?5, state = ?6, name = ?7, rev = ?8,
           idx = ?9, writer = ?10, target = ?11, fields = ?12 WHERE id = ?1"
    };
    s(tx.prepare_cached(sql).and_then(|mut q| {
        q.execute(params![
            &op.id.0[..],
            &op.tenant.0[..],
            &op.kind.0[..],
            i(op.kind_rev),
            class_code(op.class),
            state_code(state),
            &op.name,
            i(op.rev),
            i(index),
            &op.writer.0[..],
            opt_id(&op.target),
            encode_fields(fields)
        ])
    }))?;
    Ok(())
}

fn put_history(tx: &Connection, index: u64, op: &RowOp, state: State, fields: &Fields) -> Result<(), String> {
    s(tx.prepare_cached("UPDATE history SET replaced_at = ?2 WHERE id = ?1 AND replaced_at = ?3")
        .and_then(|mut q| q.execute(params![&op.id.0[..], i(index), NEVER])))?;
    s(tx.prepare_cached(
        "INSERT INTO history (id, rev, op, changed, tenant, kind, kind_rev, class, state, name, writer, target, fields, written_at, replaced_at)
         VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15)",
    )
    .and_then(|mut q| {
        q.execute(params![
            &op.id.0[..],
            i(op.rev),
            op_code(op.op),
            encode_changed(op.set.keys()),
            &op.tenant.0[..],
            &op.kind.0[..],
            i(op.kind_rev),
            class_code(op.class),
            state_code(state),
            &op.name,
            &op.writer.0[..],
            opt_id(&op.target),
            encode_fields(fields),
            i(index),
            NEVER
        ])
    }))?;
    Ok(())
}

fn close_refs(tx: &Connection, index: u64, holder: &Id, field: Option<FieldId>) -> Result<(), String> {
    match field {
        Some(f) => {
            s(tx.prepare_cached("UPDATE ref_history SET until = ?3 WHERE holder = ?1 AND field = ?2 AND until = ?4")
                .and_then(|mut q| q.execute(params![&holder.0[..], f.0, i(index), NEVER])))?;
            s(tx.prepare_cached("DELETE FROM refs WHERE holder = ?1 AND field = ?2")
                .and_then(|mut q| q.execute(params![&holder.0[..], f.0])))?;
        }
        None => {
            s(tx.prepare_cached("UPDATE ref_history SET until = ?2 WHERE holder = ?1 AND until = ?3")
                .and_then(|mut q| q.execute(params![&holder.0[..], i(index), NEVER])))?;
            s(tx.prepare_cached("DELETE FROM refs WHERE holder = ?1").and_then(|mut q| q.execute([&holder.0[..]])))?;
        }
    }
    Ok(())
}

#[allow(clippy::too_many_arguments)]
fn put_ref(
    tx: &Connection,
    index: u64,
    holder: &Id,
    field: FieldId,
    pos: u32,
    kind: &Id,
    tenant: &Id,
    name: &str,
    target: &Option<Id>,
    obligation: Obligation,
) -> Result<(), String> {
    s(tx.prepare_cached(
        "INSERT INTO refs (holder, field, pos, kind, tenant, name, target, obligation, since)
         VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)",
    )
    .and_then(|mut q| {
        q.execute(params![&holder.0[..], field.0, pos, &kind.0[..], &tenant.0[..], name, opt_id(target), obligation_code(obligation), i(index)])
    }))?;
    s(tx.prepare_cached(
        "INSERT INTO ref_history (holder, field, pos, kind, tenant, name, target, obligation, since, until)
         VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10)",
    )
    .and_then(|mut q| {
        q.execute(params![
            &holder.0[..],
            field.0,
            pos,
            &kind.0[..],
            &tenant.0[..],
            name,
            opt_id(target),
            obligation_code(obligation),
            i(index),
            NEVER
        ])
    }))?;
    Ok(())
}

/// The references that waited for a name when an object took it (the table `resolved`): those
/// written after the entry `after` and up to `idx` read as references to `target` from `idx` on.
/// Their own rows stay as they were written, so an insert writes one row however many wait.
pub(crate) struct Resolved {
    pub tenant: Vec<u8>,
    pub kind: Vec<u8>,
    pub name: String,
    pub after: i64,
    pub idx: i64,
}

/// What resolved to an object, if anything waited for it. An object keeps its name, so there is
/// one row at most.
pub(crate) fn resolved_to(c: &Connection, target: &Id) -> rusqlite::Result<Option<Resolved>> {
    c.prepare_cached("SELECT tenant, kind, name, after, idx FROM resolved WHERE target = ?1")?
        .query_row([&target.0[..]], |r| Ok(Resolved { tenant: r.get(0)?, kind: r.get(1)?, name: r.get(2)?, after: r.get(3)?, idx: r.get(4)? }))
        .optional()
}

/// `resolve`'s statement, `is_held`'s two.
pub(crate) const RESOLVE: &str = "
INSERT INTO resolved (tenant, kind, name, idx, after, target)
SELECT ?1, ?2, ?3, ?4, coalesce((SELECT max(idx) FROM resolved WHERE tenant = ?1 AND kind = ?2 AND name = ?3), 0), ?5
WHERE EXISTS (SELECT 1 FROM refs WHERE target IS NULL AND tenant = ?1 AND kind = ?2 AND name = ?3)
  AND EXISTS (SELECT 1 FROM objects WHERE id = ?5 AND state = 0)";
pub(crate) const HELD: &str = "SELECT 1 FROM refs WHERE target = ?1 AND obligation = 0 LIMIT 1";
pub(crate) const HELD_BY_NAME: &str = "
SELECT 1 FROM refs WHERE target IS NULL AND tenant = ?1 AND kind = ?2 AND name = ?3 AND obligation = 0
  AND since > ?4 AND since <= ?5 LIMIT 1";

/// The references that wait for the name an insert took are now its object's. Index searches
/// and at most one row written, so what an insert costs does not grow with how many wait: they may
/// be other tenants', and any number (ADR 0022).
fn resolve(tx: &Connection, index: u64, op: &RowOp) -> Result<(), String> {
    s(tx.prepare_cached(RESOLVE)
        .and_then(|mut q| q.execute(params![&op.tenant.0[..], &op.kind.0[..], &op.name, i(index), &op.id.0[..]])))?;
    Ok(())
}

/// Whether a reference that must keep its target has this one.
fn is_held(tx: &Connection, id: &Id) -> rusqlite::Result<bool> {
    if tx.prepare_cached(HELD)?.exists([&id.0[..]])? {
        return Ok(true);
    }
    let Some(r) = resolved_to(tx, id)? else { return Ok(false) };
    tx.prepare_cached(HELD_BY_NAME)?.exists(params![r.tenant, r.kind, r.name, r.after, r.idx])
}

/// Applies the rows and reference sets, and resolves what waited for the names they take.
/// `Some(verdict)` names the first check that failed; an error is a reason to halt.
fn apply_changes(tx: &Connection, index: u64, p: &Proposal) -> Result<Option<Verdict>, String> {
    let mut tombstoned: Vec<Id> = Vec::new();
    for op in &p.rows {
        match op.op {
            Op::Insert => {
                if op.prev != 0 {
                    return Ok(Some(Verdict::FailedPrev));
                }
                let exists: Option<i64> = s(tx
                    .prepare_cached("SELECT 1 FROM history WHERE id = ?1 LIMIT 1")
                    .and_then(|mut q| q.query_row([&op.id.0[..]], |r| r.get(0)).optional()))?;
                if exists.is_some() {
                    return Ok(Some(Verdict::FailedIdentity));
                }
                if name_taken(tx, op, None)? {
                    return Ok(Some(Verdict::FailedName));
                }
                put_object(tx, index, op, State::Live, &op.set, true)?;
                put_history(tx, index, op, State::Live, &op.set)?;
            }
            Op::Update | Op::Retire => {
                let Some(cur) = current(tx, &op.id)? else {
                    return Ok(Some(Verdict::FailedPrev));
                };
                if cur.rev != op.prev {
                    return Ok(Some(Verdict::FailedPrev));
                }
                let state = match op.op {
                    Op::Retire => State::Retiring,
                    Op::Insert | Op::Update | Op::Tombstone => cur.state,
                };
                if state == State::Live && op.name != cur.name && name_taken(tx, op, Some(&op.id))? {
                    return Ok(Some(Verdict::FailedName));
                }
                let mut fields = cur.fields;
                for (k, v) in &op.set {
                    fields.insert(*k, v.clone());
                }
                put_object(tx, index, op, state, &fields, false)?;
                put_history(tx, index, op, state, &fields)?;
            }
            Op::Tombstone => {
                let Some(cur) = current(tx, &op.id)? else {
                    return Ok(Some(Verdict::FailedPrev));
                };
                if cur.rev != op.prev {
                    return Ok(Some(Verdict::FailedPrev));
                }
                let mut fields = cur.fields;
                for (k, v) in &op.set {
                    fields.insert(*k, v.clone());
                }
                s(tx.prepare_cached("DELETE FROM objects WHERE id = ?1").and_then(|mut q| q.execute([&op.id.0[..]])))?;
                put_history(tx, index, op, State::Retired, &fields)?;
                close_refs(tx, index, &op.id, None)?;
                tombstoned.push(op.id);
            }
        }
    }
    for rs in &p.refs {
        close_refs(tx, index, &rs.from, Some(rs.field))?;
        for r in &rs.refs {
            put_ref(tx, index, &rs.from, rs.field, r.pos, &r.kind, &r.tenant, &r.name, &r.target, r.obligation)?;
        }
    }
    for op in p.rows.iter().filter(|op| op.op == Op::Insert) {
        resolve(tx, index, op)?;
    }
    for id in &tombstoned {
        if s(is_held(tx, id))? {
            return Ok(Some(Verdict::FailedHeld));
        }
    }
    Ok(None)
}

/// The digest of PLAN.md's `Reader::digest`, over a state database file.
pub fn digest_file(path: &Path) -> Result<(u64, Hash), String> {
    use ng_storeapi::Reader;
    let r = file_reader(path)?;
    let d = r.digest().map_err(|e| format!("{e:?}"))?;
    Ok((r.point().index.0, d))
}

#[cfg(test)]
mod tests {
    use super::*;
    use ng_model::{Gen, Ref, RefSet, Request};

    /// What the write-ahead log stays within beside a reader or a snapshot's copy.
    const HELD_BOUND: u64 = 256 << 20;

    fn id(b: u8) -> Id {
        Id([b; 16])
    }

    fn insert(obj: u8, name: &str, req: Option<u8>) -> Proposal {
        Proposal {
            base: None,
            generation: Gen(1),
            tenant: id(1),
            actor: id(2),
            body: Body::Changeset { id: id(obj), agent: None, diff: Hash([0; 32]), changes: 1 },
            request: req.map(|r| Request { actor: id(2), id: id(r), content: Hash([r; 32]), reply: vec![obj] }),
            rows: vec![RowOp {
                op: Op::Insert,
                id: id(obj),
                tenant: id(1),
                kind: id(3),
                kind_rev: 1,
                class: Class::Declared,
                name: name.into(),
                rev: 1,
                prev: 0,
                writer: id(2),
                target: None,
                set: Fields::from([(FieldId(1), Raw(vec![obj]))]),
                old: Fields::new(),
            }],
            refs: vec![],
        }
    }

    /// An insert that many references wait for writes as many rows as one that a few wait for, and
    /// so does the refused tombstone of its object: other tenants choose how many wait, and the
    /// applier is everyone's (ADR 0022).
    #[test]
    fn an_insert_writes_the_same_however_many_wait() {
        let dir = std::env::temp_dir().join(format!("ng-sqlstate-waiting-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let mut wrote = Vec::new();
        for waiting in [3, 3000] {
            let mut db = Db::open(&dir.join(format!("{waiting}.db")), [5; 16]).unwrap();
            let mut n = 0;
            let mut apply = |p: &Proposal, want: Verdict| {
                let was = db.conn.total_changes();
                n += 1;
                let pay = payload::encode(RELEASE, 100, 1, p).unwrap();
                let got = db.apply_group(&[ApplyEntry { index: n, term: 1, item: Item::Normal(&pay) }], [0; 32]).unwrap();
                assert_eq!(got[0].as_ref().unwrap().verdict, want);
                db.conn.total_changes() - was
            };
            let mut holder = insert(10, "holder", None);
            let one = |pos| Ref { pos, kind: id(3), tenant: id(1), name: "wanted".into(), target: None, obligation: Obligation::Dependency };
            holder.refs = vec![RefSet { from: id(10), field: FieldId(1), refs: (0..waiting).map(one).collect() }];
            apply(&holder, Verdict::Applied);
            let made = apply(&insert(11, "wanted", None), Verdict::Applied);
            let mut end = insert(11, "wanted", None);
            (end.rows[0].op, end.rows[0].rev, end.rows[0].prev) = (Op::Tombstone, 2, 1);
            wrote.push((made, apply(&end, Verdict::FailedHeld)));
        }
        assert_eq!(wrote[0], wrote[1]);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn verdicts_in_order() {
        let dir = std::env::temp_dir().join(format!("ng-sqlstate-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let mut db = Db::open(&dir.join("state.db"), [5; 16]).unwrap();
        let props = [
            insert(10, "a", Some(1)),
            insert(11, "a", Some(1)),  // the same request: Replayed
            insert(12, "b", None),
            insert(12, "c", None),     // the same identity
            insert(13, "b", None),     // the same live name
        ];
        let mut stale = insert(14, "d", None);
        stale.base = Some(Index(1));
        let pays: Vec<Vec<u8>> =
            props.iter().chain([&stale]).enumerate().map(|(n, p)| payload::encode(RELEASE, 100 + n as i64, n as i64, p).unwrap()).collect();
        let entries: Vec<ApplyEntry<'_>> =
            pays.iter().enumerate().map(|(n, p)| ApplyEntry { index: n as u64 + 1, term: 1, item: Item::Normal(p) }).collect();
        let got: Vec<Verdict> = db.apply_group(&entries, [0; 32]).unwrap().into_iter().map(|c| c.unwrap().verdict).collect();
        assert_eq!(
            got,
            vec![
                Verdict::Applied,
                Verdict::Replayed,
                Verdict::Applied,
                Verdict::FailedIdentity,
                Verdict::FailedName,
                Verdict::FailedStale
            ]
        );
        assert_eq!(db.meta().change, 3);
        assert_eq!((db.meta().stamp_release, db.meta().stamp_index), (RELEASE, Some(6)), "the stamp names this release and the last entry");

        // An entry written by a later release halts the applier before it applies, and the
        // transaction is rolled back whole.
        let later = payload::encode(RELEASE + 1, 200, 10, &insert(15, "e", None)).unwrap();
        let h = db.apply_group(&[ApplyEntry { index: 7, term: 1, item: Item::Normal(&later) }], [0; 32]).unwrap_err();
        assert_eq!(h.index, 7);
        assert!(h.why.starts_with(STORE_NEWER) && h.why.contains(&format!("release {}", RELEASE + 1)), "{}", h.why);
        assert_eq!(db.meta().applied, Some((6, 1)));

        // An entry at or below the applied index halts the applier: nothing is applied twice,
        // and the transaction is rolled back whole (finding F7 of the store's check).
        let again = payload::encode(RELEASE, 300, 11, &insert(16, "f", None)).unwrap();
        let next = payload::encode(RELEASE, 301, 12, &insert(17, "g", None)).unwrap();
        let h = db
            .apply_group(&[ApplyEntry { index: 6, term: 1, item: Item::Normal(&again) }, ApplyEntry { index: 7, term: 1, item: Item::Normal(&next) }], [0; 32])
            .unwrap_err();
        assert_eq!(h.index, 6);
        assert!(h.why.contains("already applied through 6"), "{}", h.why);
        assert_eq!((db.meta().applied, db.meta().change), (Some((6, 1)), 3));
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// ADR 0020: a finalize entry to a cluster version above this release halts the applier with
    /// a stable code, and nothing of its group is applied, neither the entry before it nor the
    /// one after; one to this release moves the store's version, once.
    #[test]
    fn a_finalize_above_the_release_halts() {
        let dir = std::env::temp_dir().join(format!("ng-sqlstate-fin-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let mut db = Db::open(&dir.join("state.db"), [7; 16]).unwrap();
        let version = |body: Body| Proposal { body, rows: vec![], ..insert(0, "", None) };
        let mut index = 0;
        let mut apply = |db: &mut Db, props: &[Proposal]| {
            let pays: Vec<Vec<u8>> = props.iter().map(|p| payload::encode(RELEASE, 1, 1, p).unwrap()).collect();
            let entries: Vec<ApplyEntry<'_>> =
                pays.iter().enumerate().map(|(n, p)| ApplyEntry { index: index + 1 + n as u64, term: 1, item: Item::Normal(p) }).collect();
            let r = db.apply_group(&entries, [0; 32]);
            if r.is_ok() {
                index += props.len() as u64;
            }
            r.map(|v| v.into_iter().map(|c| c.unwrap().verdict).collect::<Vec<_>>())
        };
        // To this release from the version the store is at, then the same again, then backward.
        let up = version(Body::Finalize { from: 0, to: RELEASE });
        let back = version(Body::Finalize { from: RELEASE, to: RELEASE });
        assert_eq!(apply(&mut db, &[up.clone(), up, back]).unwrap(), vec![Verdict::Applied, Verdict::FailedStale, Verdict::FailedStale]);
        assert_eq!(db.meta().cluster_version, RELEASE);

        let above = version(Body::Finalize { from: RELEASE, to: RELEASE + 1 });
        let before = db.meta().clone();
        for _ in 0..2 {
            let h = apply(&mut db, &[insert(10, "a", None), above.clone(), insert(11, "b", None)]).unwrap_err();
            assert_eq!(h.index, 5);
            assert!(h.why.starts_with(STORE_NEWER) && h.why.contains(&format!("start release {} or later", RELEASE + 1)), "{}", h.why);
            assert_eq!(db.meta(), &before);
        }
        let objects: i64 = db.conn.query_row("SELECT count(*) FROM history", [], |r| r.get(0)).unwrap();
        assert_eq!(objects, 0, "an entry beside the finalize was applied");
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// Finding F2 of the store's check: the checkpointer copies the write-ahead log into the
    /// database. About 3 MiB of frames are written with the applier's own checkpoints left out
    /// (16 MiB is their line); the database file must grow. It does not with the break of slice
    /// S3b, which leaves out the checkpointer's first read.
    #[test]
    fn the_checkpointer_copies_frames() {
        let dir = std::env::temp_dir().join(format!("ng-sqlstate-cp-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("state.db");
        let mut db = Db::open(&path, [6; 16]).unwrap();
        let cp = db.start_checkpointer().unwrap();
        let size0 = std::fs::metadata(&path).unwrap().len();
        for n in 0..48u8 {
            let mut p = insert(20 + n, &format!("big-{n}"), None);
            p.rows[0].set = Fields::from([(FieldId(1), Raw(vec![n; 64 << 10]))]);
            let pay = payload::encode(RELEASE, 100 + i64::from(n), i64::from(n), &p).unwrap();
            db.apply_group(&[ApplyEntry { index: u64::from(n) + 1, term: 1, item: Item::Normal(&pay) }], [0; 32]).unwrap();
        }
        let grown = (0..50).any(|_| {
            std::thread::sleep(std::time::Duration::from_millis(100));
            std::fs::metadata(&path).map(|m| m.len()).unwrap_or(0) > size0 + (1 << 20)
        });
        let size1 = std::fs::metadata(&path).unwrap().len();
        cp.stop();
        assert!(grown, "the database file is {size1} bytes, {size0} before about 3 MiB of frames: the checkpointer copied nothing");
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// The write-ahead log beside a reader that never lets go stays within its bound:
    /// the applier ends the reader, in the middle of a call too, and it answers `Expired`.
    #[test]
    fn a_reader_that_never_lets_go_is_ended() {
        use ng_storeapi::{ReadError, Reader};
        let dir = std::env::temp_dir().join(format!("ng-sqlstate-reader-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("state.db");
        let mut db = Db::open(&path, [9; 16]).unwrap();
        let cp = db.start_checkpointer().unwrap();
        let readers = Readers::open(&path, 2, &db.wal_view()).unwrap();
        let budget = ng_model::Budget { caller: ng_model::Caller::System, millis: 600_000 };
        // One object large enough that a digest of it is a long call.
        let mut p = insert(1, "big", None);
        p.rows[0].set = Fields::from([(FieldId(1), Raw(vec![1; 4 << 20]))]);
        let pay = payload::encode(RELEASE, 1, 1, &p).unwrap();
        db.apply_group(&[ApplyEntry { index: 1, term: 1, item: Item::Normal(&pay) }], [0; 32]).unwrap();
        let still = readers.reader(None, &budget).unwrap();
        // The second reads without a pause, so that it is ended inside a call.
        let busy = readers.reader(None, &budget).unwrap();
        let busy = std::thread::spawn(move || {
            loop {
                if let Err(e) = busy.digest() {
                    return e;
                }
            }
        });
        // Frames without the cost of entries: each write is a little over 4 MiB of them.
        let mut most = 0;
        for _ in 0..80 {
            db.conn.execute("UPDATE meta SET membership = randomblob(4194304)", []).unwrap();
            db.after_commit().unwrap();
            most = most.max(db.wal_view().read().log);
        }
        assert!(most < HELD_BOUND, "the write-ahead log reached {most} bytes");
        assert!(db.wal_view().read().restarts > 0, "the write-ahead log has not restarted");
        assert_eq!(still.get(id(1)), Err(ReadError::Expired));
        assert_eq!(busy.join().unwrap(), ReadError::Expired);
        // Their connections serve again.
        for _ in 0..3 {
            assert!(readers.reader(None, &budget).unwrap().get(id(1)).unwrap().is_some());
        }
        cp.stop();
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// Tenants' readers that follow one another, one opened before another ends, neither keep the
    /// write-ahead log past its bound nor cost the system one of its readers.
    #[test]
    fn readers_that_follow_one_another_let_the_log_go() {
        use ng_storeapi::Reader;
        use std::sync::atomic::{AtomicBool, Ordering};
        let dir = std::env::temp_dir().join(format!("ng-sqlstate-follow-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("state.db");
        let db = Db::open(&path, [9; 16]).unwrap();
        let cp = db.start_checkpointer().unwrap();
        let readers = Readers::open(&path, 4, &db.wal_view()).unwrap();
        let budget = |caller| ng_model::Budget { caller, millis: 600_000 };
        let stop = AtomicBool::new(false);
        let (mut most, mut ended) = (0, 0);
        std::thread::scope(|s| {
            let tenants: Vec<_> = (0..2)
                .map(|n| {
                    let (readers, stop) = (&readers, &stop);
                    s.spawn(move || {
                        let open = || readers.reader(None, &budget(ng_model::Caller::Tenant(id(9)))).unwrap();
                        let (mut ended, mut held) = (0, open());
                        while !stop.load(Ordering::Acquire) {
                            std::thread::sleep(std::time::Duration::from_millis(20 + 7 * n));
                            // The next is open before this one goes, so there is never none.
                            let next = open();
                            ended += usize::from(held.get(id(1)).is_err());
                            held = next;
                        }
                        ended
                    })
                })
                .collect();
            let system = s.spawn(|| {
                while !stop.load(Ordering::Acquire) {
                    let r = readers.reader(None, &budget(ng_model::Caller::System)).unwrap();
                    std::thread::sleep(std::time::Duration::from_millis(5));
                    r.get(id(1)).expect("the system's reader goes on");
                }
            });
            for _ in 0..150 {
                db.conn.execute("UPDATE meta SET membership = randomblob(4194304)", []).unwrap();
                db.after_commit().unwrap();
                most = most.max(db.wal_view().read().log);
            }
            stop.store(true, Ordering::Release);
            ended = tenants.into_iter().map(|t| t.join().unwrap()).sum();
            system.join().unwrap();
        });
        assert!(most < start::HOLDS_END, "the write-ahead log reached {most} bytes");
        assert!(ended > 0, "no tenant's reader held the log, so this showed nothing");
        cp.stop();
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// The write-ahead log beside a snapshot's copy stays within its bound: past the line the
    /// applier waits for the copy, and then the log restarts.
    #[test]
    fn writes_wait_for_a_long_copy() {
        let dir = std::env::temp_dir().join(format!("ng-sqlstate-copy-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("state.db");
        let db = Db::open(&path, [9; 16]).unwrap();
        let cp = db.start_checkpointer().unwrap();
        // The copy: a read point held until half a second after the log has passed the line.
        let (wal, copying) = (db.wal_view(), db.wal_view().copying());
        let c = Connection::open(&path).unwrap();
        c.execute_batch("BEGIN; SELECT * FROM meta;").unwrap();
        let copy = std::thread::spawn(move || {
            while wal.read().log < start::HOLDS_END {
                std::thread::sleep(std::time::Duration::from_millis(1));
            }
            std::thread::sleep(std::time::Duration::from_millis(500));
            drop(c);
            drop(copying);
        });
        let mut most = 0;
        for _ in 0..80 {
            db.conn.execute("UPDATE meta SET membership = randomblob(4194304)", []).unwrap();
            db.after_commit().unwrap();
            most = most.max(db.wal_view().read().log);
        }
        copy.join().unwrap();
        assert!((start::HOLDS_END..HELD_BOUND).contains(&most), "the write-ahead log reached {most} bytes");
        assert!(db.wal_view().read().restarts > 0, "the write-ahead log has not restarted");
        cp.stop();
        let _ = std::fs::remove_dir_all(&dir);
    }
}
