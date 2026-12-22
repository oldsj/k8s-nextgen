//! `openraft`'s state machine over `ng-sqlstate`. The applier runs on its own thread and owns
//! the database's only writing connection and its checkpointer. `apply` hands it the entries
//! `openraft` gives in one call, at most 4,096 to a transaction, and only after `COMMIT` are the
//! answers sent; then the applier runs its own checkpoints if the write-ahead log has grown past
//! 16 MiB. An entry that fails outside the named verdicts halts the member, naming it. At a clean
//! stop the applier stops the checkpointer, closes the database clean and writes the marker.
//!
//! Snapshots (slice S3) are files made by `ng-sqlstate::snap` on a blocking thread of their
//! own, off the applier, so applies go on while one is made. `openraft` builds one every 10,000
//! entries or when asked, then purges the log behind it.
//!
//! An install from another member (slice S4) runs in PLAN.md's order: the transport writes the
//! received file into `snap/` whole, with its sum, and tests it (`net`); then the floor at its
//! entry is synced on the log (`LogStore::install_floor`); then the applier replaces the
//! database's tables with the snapshot's in one transaction (`Db::install`). A kill at any
//! point is finished by the next start, which rebuilds a database below the newest snapshot.

use crate::logstore::LogStore;
use crate::types::{Ent, LogIdT, StoredMem, TC, decode_membership, encode_membership, log_id};
use futures_core::Stream;
use ng_model::Committed;
use ng_sqlstate::snap::{Made, Rollback, SnapName};
use ng_sqlstate::{ApplyEntry, Checkpointer, Db, Halt, Item, Marker, Meta};
use openraft::alias::{SnapshotMetaOf, SnapshotOf};
use openraft::storage::{ApplyResponder, EntryResponder, RaftSnapshotBuilder, RaftStateMachine};
use openraft::{EntryPayload, OptionalSend};
use std::io;
use std::path::PathBuf;
use std::pin::Pin;
use std::sync::atomic::{AtomicU32, AtomicU64, Ordering};
use std::sync::{Arc, Mutex, mpsc};
use tokio::sync::oneshot;

/// What the rest of the member reads of the state machine.
pub(crate) struct SmShared {
    pub(crate) applied: Mutex<(Option<LogIdT>, StoredMem)>,
    /// The applied index plus one; 0 before anything is applied.
    pub(crate) applied_next: AtomicU64,
    pub(crate) change: AtomicU64,
    /// The store's cluster version.
    pub(crate) version: AtomicU32,
    pub(crate) halted: Mutex<Option<String>>,
    /// The write-ahead log's counts, for the status.
    pub(crate) wal: ng_sqlstate::WalView,
    /// Snapshots installed from another member since start.
    pub(crate) installed: AtomicU64,
}

impl SmShared {
    pub(crate) fn applied_index(&self) -> Option<u64> {
        self.applied_next.load(Ordering::Acquire).checked_sub(1)
    }
    pub(crate) fn halted(&self) -> Option<String> {
        self.halted.lock().ok().and_then(|g| g.clone())
    }
}

enum Owned {
    Blank,
    Membership(Vec<u8>),
    Normal(Vec<u8>),
}

/// A snapshot as `openraft` holds it: the file.
#[derive(Debug)]
pub(crate) struct SnapFile {
    pub(crate) path: PathBuf,
}

pub(crate) type SnapMetaT = SnapshotMetaOf<TC>;

/// The member's snapshots: where they are made, the newest, and the lock a build and the clean
/// stop share.
pub(crate) struct Snaps {
    pub(crate) db: PathBuf,
    pub(crate) dir: PathBuf,
    pub(crate) current: Mutex<Option<(SnapMetaT, PathBuf)>>,
    pub(crate) lock: tokio::sync::Mutex<()>,
    /// Snapshots made since start.
    pub(crate) made: AtomicU64,
    /// The write-ahead log a copy holds while it reads.
    pub(crate) wal: ng_sqlstate::WalView,
    /// What is kept for a rollback, and the bytes of its snapshot when it is not one of the two
    /// newest.
    pub(crate) rollback: Mutex<(Rollback, u64)>,
}

/// The bytes a rollback's snapshot takes beside the two newest, `kept`.
pub(crate) fn rollback_bytes(r: &Rollback, kept: &[SnapName]) -> u64 {
    match r {
        Rollback::Snapshot(s) if !kept.contains(s) => std::fs::metadata(&s.db).map_or(0, |m| m.len()),
        Rollback::Snapshot(_) | Rollback::Log | Rollback::None => 0,
    }
}

impl Snaps {
    /// Notes what a snapshot made or installed left in the folder, and lets the cut go up to it.
    fn sorted(&self, made: &Made, log: &LogStore) {
        for (s, why) in &made.aside {
            eprintln!("ng-member: snapshot {} set aside: {why}", s.name());
        }
        // The cut keeps the log reaching back to the older kept snapshot, which passed its test,
        // and to what a rollback needs.
        log.set_cut_limit(made);
        if let Ok(mut g) = self.rollback.lock() {
            *g = (made.rollback.clone(), rollback_bytes(&made.rollback, &made.kept));
        }
    }

    pub(crate) fn newest(&self) -> Option<String> {
        self.current.lock().ok()?.as_ref().and_then(|(m, _)| m.last_log_id.map(|l| format!("{}-{}", l.index, l.leader_id.term)))
    }
}

/// The meta `openraft` keeps of a snapshot, from its `meta` row.
pub(crate) fn snap_meta(m: &Meta) -> Result<SnapMetaT, String> {
    let (last_log_id, last_membership) = stored_of(m)?;
    Ok(SnapMetaT { last_log_id, last_membership })
}

/// The applier's answer to one group: each entry's answer, and `meta` after the commit.
type Applied = Result<(Vec<Option<Committed>>, Meta), Halt>;

/// The most entries one transaction applies.
const APPLY_CHUNK: usize = 4096;

struct Job {
    entries: Vec<(u64, u64, Owned)>,
    chain: [u8; 32],
    done: oneshot::Sender<Applied>,
}

enum Work {
    Apply(Job),
    /// The clean stop: the marker's path, and the answer.
    Stop { marker: PathBuf, done: oneshot::Sender<Result<Marker, String>> },
    /// The install's last step: the database replaced by the snapshot at the path; the answer
    /// is `meta` after it.
    Install { path: PathBuf, done: oneshot::Sender<Result<Meta, String>> },
}

pub(crate) struct Sm {
    tx: mpsc::Sender<Work>,
    log: LogStore,
    pub(crate) shared: Arc<SmShared>,
    snaps: Arc<Snaps>,
}

fn stored_of(m: &Meta) -> Result<(Option<LogIdT>, StoredMem), String> {
    let applied = m.applied.map(|(i, t)| log_id(i, t));
    let mem = match &m.membership {
        Some(am) => StoredMem::new(Some(log_id(am.index, am.term)), decode_membership(&am.payload)?),
        None => StoredMem::default(),
    };
    Ok((applied, mem))
}

impl Sm {
    pub(crate) fn start(db: Db, log: LogStore, snaps: Arc<Snaps>) -> Result<Sm, String> {
        let m = db.meta().clone();
        let cp = db.start_checkpointer()?;
        let shared = Arc::new(SmShared {
            applied: Mutex::new(stored_of(&m)?),
            applied_next: AtomicU64::new(m.applied.map(|(i, _)| i + 1).unwrap_or(0)),
            change: AtomicU64::new(m.change),
            version: AtomicU32::new(m.cluster_version),
            halted: Mutex::new(None),
            wal: db.wal_view(),
            installed: AtomicU64::new(0),
        });
        let (tx, rx) = mpsc::channel::<Work>();
        std::thread::Builder::new()
            .name("ng-applier".into())
            .spawn(move || applier_loop(db, cp, rx))
            .map_err(|e| e.to_string())?;
        Ok(Sm { tx, log, shared, snaps })
    }

    /// A handle that sends the clean stop to the applier.
    pub(crate) fn stopper(&self) -> Stopper {
        Stopper { tx: self.tx.clone() }
    }

    /// Applies one transaction's worth of entries and sends their answers after its commit.
    async fn apply_chunk(&self, job: Vec<(u64, u64, Owned)>, responders: Vec<Option<ApplyResponder<TC>>>) -> Result<(), io::Error> {
        let Some(&(last, _, _)) = job.last() else {
            return Ok(());
        };
        let chain = self.log.chain_of(last)?;
        let indexes: Vec<u64> = job.iter().map(|&(i, _, _)| i).collect();
        let (done, rx) = oneshot::channel();
        self.tx.send(Work::Apply(Job { entries: job, chain, done })).map_err(|_| self.halt("the applier has stopped".into()))?;
        let (answers, meta) = match rx.await {
            Ok(Ok(v)) => v,
            Ok(Err(h)) => return Err(self.halt(h.to_string())),
            Err(_) => return Err(self.halt("the applier has stopped".into())),
        };
        let stored = stored_of(&meta).map_err(|e| self.halt(e))?;
        if let Ok(mut g) = self.shared.applied.lock() {
            *g = stored;
        }
        self.shared.change.store(meta.change, Ordering::Release);
        self.shared.version.store(meta.cluster_version, Ordering::Release);
        self.shared.applied_next.store(last + 1, Ordering::Release);
        self.log.stats.raise_stamp(meta.time, meta.running);
        self.log.stats.raise_version(meta.cluster_version);
        // Every responder is answered: openraft takes one dropped without an answer for a
        // stopped core. A blank or membership entry has no answer of its own; its caller (a
        // membership change, slice S4) reads only the log id, so it gets one naming the index.
        for ((r, a), index) in responders.into_iter().zip(answers).zip(indexes) {
            if let Some(r) = r {
                r.send(a.unwrap_or(Committed {
                    index: ng_model::Index(index),
                    time: 0,
                    running: 0,
                    verdict: ng_model::Verdict::Applied,
                    reply: None,
                }));
            }
        }
        Ok(())
    }

    fn halt(&self, why: String) -> io::Error {
        eprintln!("ng-member: halted: {why}");
        if let Ok(mut g) = self.shared.halted.lock() {
            g.get_or_insert(why.clone());
        }
        io::Error::other(format!("halted: {why}"))
    }
}

/// Sends the clean stop to the applier, after every apply sent before it.
#[derive(Clone)]
pub(crate) struct Stopper {
    tx: mpsc::Sender<Work>,
}

impl Stopper {
    pub(crate) async fn stop(&self, marker: PathBuf) -> Result<Marker, String> {
        let (done, rx) = oneshot::channel();
        self.tx.send(Work::Stop { marker, done }).map_err(|_| "the applier has stopped".to_string())?;
        rx.await.map_err(|_| "the applier has stopped".to_string())?
    }
}

fn applier_loop(mut db: Db, cp: Checkpointer, rx: mpsc::Receiver<Work>) {
    let mut cp = Some(cp);
    while let Ok(work) = rx.recv() {
        let job = match work {
            Work::Apply(job) => job,
            Work::Stop { marker, done } => {
                if let Some(c) = cp.take() {
                    c.stop();
                }
                let _ = done.send(db.close_clean(&marker));
                return;
            }
            Work::Install { path, done } => {
                let r = db.install(&path).map(|()| db.meta().clone());
                let failed = r.is_err();
                let _ = done.send(r);
                if failed {
                    // The member halts: the floor is past a database that did not take it.
                    return;
                }
                continue;
            }
        };
        let items: Vec<ApplyEntry<'_>> = job
            .entries
            .iter()
            .map(|(index, term, o)| ApplyEntry {
                index: *index,
                term: *term,
                item: match o {
                    Owned::Blank => Item::Blank,
                    Owned::Membership(p) => Item::Membership(p),
                    Owned::Normal(p) => Item::Normal(p),
                },
            })
            .collect();
        let r = db.apply_group(&items, job.chain).map(|answers| (answers, db.meta().clone()));
        let stop = r.is_err();
        let _ = job.done.send(r);
        if stop {
            // The member halts: no later entry is applied over one that failed.
            return;
        }
        if let Err(e) = db.after_commit() {
            eprintln!("ng-member: the applier's checkpoint: {e}");
        }
    }
}

impl RaftStateMachine<TC> for Sm {
    type SnapshotData = SnapFile;
    type SnapshotBuilder = Builder;

    async fn applied_state(&mut self) -> Result<(Option<LogIdT>, StoredMem), io::Error> {
        let g = self.shared.applied.lock().map_err(|_| io::Error::other("poisoned"))?;
        Ok(g.clone())
    }

    async fn apply<Strm>(&mut self, mut entries: Strm) -> Result<(), io::Error>
    where
        Strm: Stream<Item = Result<EntryResponder<TC>, io::Error>> + Unpin + OptionalSend,
    {
        if let Some(why) = self.shared.halted() {
            return Err(io::Error::other(format!("halted: {why}")));
        }
        let mut job = Vec::new();
        let mut responders = Vec::new();
        loop {
            let next = std::future::poll_fn(|cx| Pin::new(&mut entries).poll_next(cx)).await;
            let end = next.is_none();
            if let Some(x) = next {
                let (e, r): (Ent, _) = x?;
                let (index, term) = (e.log_id.index, e.log_id.leader_id.term);
                let o = match e.payload {
                    EntryPayload::Blank => Owned::Blank,
                    EntryPayload::Normal(p) => Owned::Normal(p.0),
                    EntryPayload::Membership(m) => Owned::Membership(encode_membership(&m)),
                };
                job.push((index, term, o));
                responders.push(r);
            }
            if job.len() >= APPLY_CHUNK || (end && !job.is_empty()) {
                self.apply_chunk(std::mem::take(&mut job), std::mem::take(&mut responders)).await?;
            }
            if end {
                return Ok(());
            }
        }
    }

    async fn try_create_snapshot_builder(&mut self, _force: bool) -> Option<Self::SnapshotBuilder> {
        Some(self.get_snapshot_builder().await)
    }

    async fn get_snapshot_builder(&mut self) -> Self::SnapshotBuilder {
        Builder { snaps: self.snaps.clone(), log: self.log.clone() }
    }

    /// The install's second and third steps; the transport did the first (`net::install`).
    async fn install_snapshot(&mut self, meta: &SnapshotMetaOf<TC>, snapshot: SnapFile) -> Result<(), io::Error> {
        let Some(last) = meta.last_log_id else {
            return Err(self.halt("an install of a snapshot that names no entry".into()));
        };
        let snaps = self.snaps.clone();
        // No snapshot is made, and the clean stop does not close the database, during an install.
        let _g = snaps.lock.lock().await;
        let path = snapshot.path;
        let p = path.clone();
        let m = tokio::task::spawn_blocking(move || ng_sqlstate::snap::meta_of(&p))
            .await
            .map_err(io::Error::other)?
            .map_err(|e| self.halt(format!("the snapshot to install: {e}")))?;
        let chain = m.chain.ok_or_else(|| self.halt("the snapshot to install names no chain".into()))?;
        // The floor is written before the database is replaced. The break of slice S4c writes
        // it after, so a stop between the two leaves a database ahead of its log.
        let floor_first = !cfg!(feature = "break-install-order");
        if floor_first {
            self.log.install_floor(last, chain).await.map_err(|e| self.halt(format!("the install's floor: {e}")))?;
            crate::pause("install-floor");
        }
        let (done, rx) = oneshot::channel();
        self.tx.send(Work::Install { path: path.clone(), done }).map_err(|_| self.halt("the applier has stopped".into()))?;
        let after = match rx.await {
            Ok(Ok(m)) => m,
            Ok(Err(why)) => return Err(self.halt(format!("the install did not replace the database: {why}"))),
            Err(_) => return Err(self.halt("the applier has stopped".into())),
        };
        let stored = stored_of(&after).map_err(|e| self.halt(e))?;
        if let Ok(mut g) = self.shared.applied.lock() {
            *g = stored;
        }
        self.shared.change.store(after.change, Ordering::Release);
        self.shared.version.store(after.cluster_version, Ordering::Release);
        self.shared.applied_next.store(last.index + 1, Ordering::Release);
        self.log.stats.raise_stamp(after.time, after.running);
        self.log.stats.raise_version(after.cluster_version);
        if !floor_first {
            crate::pause("install-replaced");
            self.log.install_floor(last, chain).await.map_err(|e| self.halt(format!("the install's floor: {e}")))?;
            crate::pause("install-floor");
        }
        crate::pause("install-replaced");
        // The two newest snapshots that pass are kept, as after a snapshot made here.
        let name = SnapName { index: last.index, term: last.leader_id.term, db: path.clone(), sum: Some(path.with_extension("sum")) };
        let dir = snaps.dir.clone();
        let log_first = self.log.first();
        match tokio::task::spawn_blocking(move || ng_sqlstate::snap::keep(&dir, name, after, log_first)).await {
            Ok(Ok(made)) => snaps.sorted(&made, &self.log),
            Ok(Err(e)) => eprintln!("ng-member: after an install, the older snapshots were not sorted: {e}"),
            Err(e) => eprintln!("ng-member: after an install, the older snapshots were not sorted: {e}"),
        }
        if let Ok(mut g) = snaps.current.lock() {
            *g = Some((meta.clone(), path));
        }
        self.shared.installed.fetch_add(1, Ordering::Relaxed);
        Ok(())
    }

    async fn get_current_snapshot(&mut self) -> Result<Option<SnapshotOf<TC, SnapFile>>, io::Error> {
        let g = self.snaps.current.lock().map_err(|_| io::Error::other("poisoned"))?;
        Ok(g.as_ref().map(|(meta, path)| openraft::storage::Snapshot { meta: meta.clone(), snapshot: SnapFile { path: path.clone() } }))
    }
}

/// Makes a snapshot file of the database as it stands, off the applier.
pub(crate) struct Builder {
    snaps: Arc<Snaps>,
    log: LogStore,
}

impl RaftSnapshotBuilder<TC> for Builder {
    type SnapshotData = SnapFile;

    async fn build_snapshot(&mut self) -> Result<SnapshotOf<TC, SnapFile>, io::Error> {
        let snaps = self.snaps.clone();
        // The clean stop takes this lock after `openraft` is shut down, so no copy is being made
        // while the applier closes the database.
        let _g = snaps.lock.lock().await;
        let (db, dir, wal, log_first) = (snaps.db.clone(), snaps.dir.clone(), snaps.wal.clone(), self.log.first());
        let made = tokio::task::spawn_blocking(move || ng_sqlstate::snap::make(&db, &dir, &wal, log_first, &crate::pause))
            .await
            .map_err(io::Error::other)?
            .map_err(|e| {
                eprintln!("ng-member: a snapshot was not made: {e}");
                io::Error::other(e)
            })?;
        snaps.sorted(&made, &self.log);
        let meta = snap_meta(&made.meta).map_err(io::Error::other)?;
        if let Ok(mut g) = snaps.current.lock() {
            *g = Some((meta.clone(), made.snap.db.clone()));
        }
        snaps.made.fetch_add(1, Ordering::Relaxed);
        Ok(openraft::storage::Snapshot { meta, snapshot: SnapFile { path: made.snap.db } })
    }
}
