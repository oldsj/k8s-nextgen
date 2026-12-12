//! `openraft`'s state machine over `ng-sqlstate`. The applier runs on its own thread and owns
//! the database's only writing connection. `apply` hands it every entry `openraft` gives in one
//! call, the applier applies them in one transaction, and only after `COMMIT` are the answers
//! sent. An entry that fails outside the named verdicts halts the member, naming it.

use crate::logstore::LogStore;
use crate::types::{Ent, LogIdT, StoredMem, TC, decode_membership, encode_membership, log_id};
use futures_core::Stream;
use ng_model::Committed;
use ng_sqlstate::{ApplyEntry, Db, Halt, Item, Meta};
use openraft::alias::{SnapshotMetaOf, SnapshotOf};
use openraft::storage::{EntryResponder, RaftSnapshotBuilder, RaftStateMachine};
use openraft::{EntryPayload, OptionalSend};
use std::io;
use std::pin::Pin;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, mpsc};
use tokio::sync::oneshot;

/// What the rest of the member reads of the state machine.
pub(crate) struct SmShared {
    pub(crate) applied: Mutex<(Option<LogIdT>, StoredMem)>,
    /// The applied index plus one; 0 before anything is applied.
    pub(crate) applied_next: AtomicU64,
    pub(crate) change: AtomicU64,
    pub(crate) halted: Mutex<Option<String>>,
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

/// The applier's answer to one group: each entry's answer, and `meta` after the commit.
type Applied = Result<(Vec<Option<Committed>>, Meta), Halt>;

struct Job {
    entries: Vec<(u64, u64, Owned)>,
    chain: [u8; 32],
    done: oneshot::Sender<Applied>,
}

pub(crate) struct Sm {
    tx: mpsc::Sender<Job>,
    log: LogStore,
    pub(crate) shared: Arc<SmShared>,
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
    pub(crate) fn start(db: Db, log: LogStore) -> Result<Sm, String> {
        let m = db.meta().clone();
        let shared = Arc::new(SmShared {
            applied: Mutex::new(stored_of(&m)?),
            applied_next: AtomicU64::new(m.applied.map(|(i, _)| i + 1).unwrap_or(0)),
            change: AtomicU64::new(m.change),
            halted: Mutex::new(None),
        });
        let (tx, rx) = mpsc::channel::<Job>();
        std::thread::Builder::new()
            .name("ng-applier".into())
            .spawn(move || applier_loop(db, rx))
            .map_err(|e| e.to_string())?;
        Ok(Sm { tx, log, shared })
    }

    fn halt(&self, why: String) -> io::Error {
        eprintln!("ng-member: halted: {why}");
        if let Ok(mut g) = self.shared.halted.lock() {
            g.get_or_insert(why.clone());
        }
        io::Error::other(format!("halted: {why}"))
    }
}

fn applier_loop(mut db: Db, rx: mpsc::Receiver<Job>) {
    while let Ok(job) = rx.recv() {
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
    }
}

impl RaftStateMachine<TC> for Sm {
    type SnapshotData = Vec<u8>;
    type SnapshotBuilder = NoSnapshot;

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
        while let Some(x) = std::future::poll_fn(|cx| Pin::new(&mut entries).poll_next(cx)).await {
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
        let Some(&(last, _, _)) = job.last() else {
            return Ok(());
        };
        let chain = self.log.chain_of(last)?;
        let (done, rx) = oneshot::channel();
        self.tx.send(Job { entries: job, chain, done }).map_err(|_| self.halt("the applier has stopped".into()))?;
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
        self.shared.applied_next.store(last + 1, Ordering::Release);
        for (r, a) in responders.into_iter().zip(answers) {
            if let (Some(r), Some(a)) = (r, a) {
                r.send(a);
            }
        }
        Ok(())
    }

    async fn try_create_snapshot_builder(&mut self, force: bool) -> Option<Self::SnapshotBuilder> {
        // Snapshots are S3. A snapshot the policy asks for is refused; one forced fails.
        if force { Some(NoSnapshot) } else { None }
    }

    async fn get_snapshot_builder(&mut self) -> Self::SnapshotBuilder {
        NoSnapshot
    }

    async fn install_snapshot(&mut self, _meta: &SnapshotMetaOf<TC>, _snapshot: Vec<u8>) -> Result<(), io::Error> {
        Err(io::Error::other("snapshots are built in S3"))
    }

    async fn get_current_snapshot(&mut self) -> Result<Option<SnapshotOf<TC, Vec<u8>>>, io::Error> {
        Ok(None)
    }
}

/// The snapshot builder of a member that makes none yet.
pub(crate) struct NoSnapshot;

impl RaftSnapshotBuilder<TC> for NoSnapshot {
    type SnapshotData = Vec<u8>;

    async fn build_snapshot(&mut self) -> Result<SnapshotOf<TC, Vec<u8>>, io::Error> {
        Err(io::Error::other("snapshots are built in S3"))
    }
}
