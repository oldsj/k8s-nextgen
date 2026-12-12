//! `openraft`'s log storage over `ng-seglog`. The log writer runs on its own thread: it takes
//! every operation waiting when the last sync returned, writes them as one group with one write
//! and one data sync, and only then fires the callbacks. A vote is synced before it is
//! answered; a commit record is never synced for itself and leaves with the next group; a
//! cut-back is synced before the truncation returns.
//!
//! Entries are kept in memory only until they are written; after that the log store holds each
//! entry's segment and place and reads it back at an offset.
//!
//! The segment rolls at 8 MiB, between groups: before a group would be written to a segment
//! that holds 8 MiB or more, the writer makes the next segment with its header and a base
//! record (the last entry written and its chain, the newest vote and commit), synced and
//! renamed into place, and writes the group there.

use crate::types::{Ent, LogIdT, TC, VoteT, entry_bytes, entry_of, log_id, seg_id, seg_vote, vote_of};
use ng_seglog::{EntryKind, Hash, Loaded, StoreId};
use openraft::OptionalSend;
use openraft::storage::{IOFlushed, LogState, RaftLogReader, RaftLogStorage};
use std::collections::BTreeMap;
use std::fmt::Debug;
use std::fs::File;
use std::io;
use std::ops::{Bound, RangeBounds};
use std::path::PathBuf;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::mpsc;
use std::sync::{Arc, Mutex};
use tokio::sync::oneshot;

enum Loc {
    /// Not yet written: the entry itself.
    Pending(Box<Ent>),
    /// Written: the segment, and the payload's offset and length in it.
    At { seg: u64, off: u64, len: u32 },
}

struct MemSlot {
    /// Which append made this slot, so a write reported late cannot land on a slot a cut-back
    /// replaced.
    seq: u64,
    term: u64,
    kind: EntryKind,
    chain: Hash,
    loc: Loc,
}

pub(crate) struct Shared {
    first: u64,
    /// The log id before `first` and the chain there.
    before: Option<ng_seglog::LogId>,
    before_chain: Hash,
    slots: Vec<MemSlot>,
    vote: Option<VoteT>,
    committed: Option<LogIdT>,
    next_seq: u64,
    failed: Option<String>,
    /// A read handle on each segment, by SEQ.
    files: BTreeMap<u64, Arc<File>>,
}

impl Shared {
    fn end(&self) -> u64 {
        self.first + self.slots.len() as u64
    }
    fn last(&self) -> Option<LogIdT> {
        self.slots.last().map(|s| log_id(self.end() - 1, s.term))
    }
}

/// Counters the status reads.
#[derive(Default)]
pub(crate) struct LogStats {
    pub(crate) groups: AtomicU64,
    pub(crate) entries: AtomicU64,
    pub(crate) rolls: AtomicU64,
}

/// Where the log ends, as a base record names it.
#[derive(Clone)]
struct Tail {
    last: Option<ng_seglog::LogId>,
    chain: Hash,
    vote: Option<ng_seglog::Vote>,
    commit: Option<ng_seglog::LogId>,
}

type Done = oneshot::Sender<io::Result<()>>;

enum WOp {
    Append { recs: Vec<u8>, placed: Vec<(u64, u64, usize, u32)>, last: (ng_seglog::LogId, Hash), cb: IOFlushed<TC> },
    Vote { rec: Vec<u8>, vote: ng_seglog::Vote, done: Done },
    Commit { rec: Vec<u8>, commit: Option<ng_seglog::LogId> },
    CutBack { rec: Vec<u8>, last: Option<ng_seglog::LogId>, chain: Hash, done: Done },
    /// Answered once every operation sent before it is synced.
    Flush { done: Done },
}

#[derive(Clone)]
pub(crate) struct LogStore {
    shared: Arc<Mutex<Shared>>,
    tx: mpsc::Sender<WOp>,
    pub(crate) stats: Arc<LogStats>,
}

fn poisoned<T>(_: T) -> io::Error {
    io::Error::other("the log's lock is poisoned")
}

impl LogStore {
    /// Starts the log store on a log the read pass accepted (its torn tail already cut).
    pub(crate) fn start(l: &Loaded) -> io::Result<LogStore> {
        let tail_seg = l.tail().ok_or_else(|| io::Error::other("a log with no segment"))?;
        let writer = ng_seglog::Writer::open(tail_seg)?;
        let mut files = BTreeMap::new();
        for s in &l.segments {
            files.insert(s.seq, Arc::new(File::open(&s.path)?));
        }
        let shared = Arc::new(Mutex::new(Shared {
            first: l.first,
            before: l.before,
            before_chain: l.before_chain,
            slots: l
                .slots
                .iter()
                .map(|s| MemSlot { seq: 0, term: s.term, kind: s.kind, chain: s.chain, loc: Loc::At { seg: s.seg, off: s.off, len: s.len } })
                .collect(),
            vote: l.vote.as_ref().map(vote_of),
            committed: l.commit.map(|c| log_id(c.index, c.term)),
            next_seq: 1,
            failed: None,
            files,
        }));
        let tail = Tail { last: l.last(), chain: l.last_chain(), vote: l.vote, commit: l.commit };
        let ws = WState { dir: l.dir.clone(), store: l.store, w: writer, written: tail.clone(), cur: tail, broken: None };
        let stats = Arc::new(LogStats::default());
        let (tx, rx) = mpsc::channel();
        let (sh, st) = (shared.clone(), stats.clone());
        std::thread::Builder::new().name("ng-log-writer".into()).spawn(move || writer_loop(ws, rx, sh, st))?;
        Ok(LogStore { shared, tx, stats })
    }

    /// Waits until every operation sent before it is synced.
    pub(crate) async fn flush(&self) -> io::Result<()> {
        let (done, rx) = oneshot::channel();
        self.send(WOp::Flush { done })?;
        rx.await.map_err(|_| io::Error::other("the log writer has stopped"))?
    }

    /// The chain at an index the log holds.
    pub(crate) fn chain_of(&self, index: u64) -> io::Result<Hash> {
        let g = self.shared.lock().map_err(poisoned)?;
        index
            .checked_sub(g.first)
            .and_then(|i| g.slots.get(i as usize))
            .map(|s| s.chain)
            .ok_or_else(|| io::Error::other(format!("the log does not hold entry {index}")))
    }

    pub(crate) fn last(&self) -> Option<LogIdT> {
        self.shared.lock().ok().and_then(|g| g.last())
    }

    /// How many segments the log has.
    pub(crate) fn segments(&self) -> u64 {
        self.shared.lock().map(|g| g.files.len() as u64).unwrap_or(0)
    }

    fn send(&self, op: WOp) -> io::Result<()> {
        self.tx.send(op).map_err(|_| io::Error::other("the log writer has stopped"))
    }
}

impl RaftLogReader<TC> for LogStore {
    async fn try_get_log_entries<RB: RangeBounds<u64> + Clone + Debug + OptionalSend>(&mut self, range: RB) -> Result<Vec<Ent>, io::Error> {
        enum Got {
            Have(Ent),
            Read { index: u64, term: u64, kind: EntryKind, file: Arc<File>, off: u64, len: u32 },
        }
        let got: Vec<Got> = {
            let g = self.shared.lock().map_err(poisoned)?;
            let start = match range.start_bound() {
                Bound::Included(&s) => s,
                Bound::Excluded(&s) => s.saturating_add(1),
                Bound::Unbounded => g.first,
            }
            .max(g.first);
            let end = match range.end_bound() {
                Bound::Included(&e) => e.saturating_add(1),
                Bound::Excluded(&e) => e,
                Bound::Unbounded => g.end(),
            }
            .min(g.end());
            (start..end)
                .map(|index| {
                    let s = &g.slots[(index - g.first) as usize];
                    match &s.loc {
                        Loc::Pending(e) => Ok(Got::Have((**e).clone())),
                        Loc::At { seg, off, len } => {
                            let file = g.files.get(seg).cloned().ok_or_else(|| io::Error::other(format!("segment {seg} is not open")))?;
                            Ok(Got::Read { index, term: s.term, kind: s.kind, file, off: *off, len: *len })
                        }
                    }
                })
                .collect::<io::Result<_>>()?
        };
        let mut out = Vec::with_capacity(got.len());
        for x in got {
            match x {
                Got::Have(e) => out.push(e),
                Got::Read { index, term, kind, file, off, len } => {
                    let p = ng_seglog::read_payload(&file, off, len)?;
                    out.push(entry_of(index, term, kind, p).map_err(io::Error::other)?);
                }
            }
        }
        Ok(out)
    }

    async fn read_vote(&mut self) -> Result<Option<VoteT>, io::Error> {
        Ok(self.shared.lock().map_err(poisoned)?.vote)
    }
}

impl RaftLogStorage<TC> for LogStore {
    type LogReader = Self;

    async fn get_log_state(&mut self) -> Result<LogState<TC>, io::Error> {
        let g = self.shared.lock().map_err(poisoned)?;
        // Nothing is purged before snapshots exist (S3).
        Ok(LogState { last_purged_log_id: None, last_log_id: g.last() })
    }

    async fn get_log_reader(&mut self) -> Self::LogReader {
        self.clone()
    }

    async fn save_vote(&mut self, vote: &VoteT) -> Result<(), io::Error> {
        let mut rec = Vec::with_capacity(32);
        let v = seg_vote(vote);
        ng_seglog::put_vote(&mut rec, &v);
        let (done, rx) = oneshot::channel();
        self.send(WOp::Vote { rec, vote: v, done })?;
        rx.await.map_err(|_| io::Error::other("the log writer has stopped"))??;
        self.shared.lock().map_err(poisoned)?.vote = Some(*vote);
        Ok(())
    }

    async fn save_committed(&mut self, committed: Option<LogIdT>) -> Result<(), io::Error> {
        let mut rec = Vec::with_capacity(32);
        let c = committed.as_ref().map(seg_id);
        ng_seglog::put_commit(&mut rec, c);
        self.shared.lock().map_err(poisoned)?.committed = committed;
        self.send(WOp::Commit { rec, commit: c })
    }

    async fn read_committed(&mut self) -> Result<Option<LogIdT>, io::Error> {
        Ok(self.shared.lock().map_err(poisoned)?.committed)
    }

    async fn append<I>(&mut self, entries: I, callback: IOFlushed<TC>) -> Result<(), io::Error>
    where
        I: IntoIterator<Item = Ent> + OptionalSend,
        I::IntoIter: OptionalSend,
    {
        let mut recs = Vec::new();
        let mut placed = Vec::new();
        let mut last = None;
        {
            let mut g = self.shared.lock().map_err(poisoned)?;
            if let Some(why) = &g.failed {
                return Err(io::Error::other(why.clone()));
            }
            for e in entries {
                let index = e.log_id.index;
                let term = e.log_id.leader_id.term;
                if index != g.end() {
                    return Err(io::Error::other(format!("append of entry {index} where the log ends before {}", g.end())));
                }
                let prev = match g.slots.last() {
                    Some(s) => s.chain,
                    None if index == g.first => g.before_chain,
                    None => return Err(io::Error::other(format!("entry {index} first in a log that starts at {}", g.first))),
                };
                let (kind, payload) = entry_bytes(&e);
                let ph = ng_seglog::sha256(&payload);
                let chain = ng_seglog::chain_next(&prev, index, term, kind, &ph);
                let rel = ng_seglog::put_entry(&mut recs, index, term, kind, &ph, &chain, &payload);
                let len = payload.len() as u32;
                drop(payload);
                let seq = g.next_seq;
                g.next_seq += 1;
                placed.push((index, seq, rel, len));
                last = Some((ng_seglog::LogId { index, term }, chain));
                g.slots.push(MemSlot { seq, term, kind, chain, loc: Loc::Pending(Box::new(e)) });
            }
        }
        let Some(last) = last else {
            callback.io_completed(Ok(()));
            return Ok(());
        };
        self.send(WOp::Append { recs, placed, last, cb: callback })
    }

    async fn truncate_after(&mut self, last: Option<LogIdT>) -> Result<(), io::Error> {
        let rec = {
            let mut g = self.shared.lock().map_err(poisoned)?;
            let new_end = last.map(|l| l.index + 1).unwrap_or(g.first).max(g.first);
            if new_end >= g.end() {
                return Ok(());
            }
            let keep = (new_end - g.first) as usize;
            g.slots.truncate(keep);
            let (last, chain) = match g.slots.last() {
                Some(s) => (Some(ng_seglog::LogId { index: new_end - 1, term: s.term }), s.chain),
                None => (g.before, g.before_chain),
            };
            let mut rec = Vec::with_capacity(16);
            ng_seglog::put_cut_back(&mut rec, new_end);
            (rec, last, chain)
        };
        let (rec, last, chain) = rec;
        let (done, rx) = oneshot::channel();
        self.send(WOp::CutBack { rec, last, chain, done })?;
        rx.await.map_err(|_| io::Error::other("the log writer has stopped"))?
    }

    async fn purge(&mut self, _log_id: LogIdT) -> Result<(), io::Error> {
        // Snapshots and the floor are S3: no snapshot is ever made in S1, so nothing asks for
        // a purge, and keeping the log is always safe.
        Ok(())
    }
}

/// What one group carries back to the callers once it is synced.
struct Batch {
    buf: Vec<u8>,
    placed: Vec<(u64, u64, usize, u32)>,
    cbs: Vec<IOFlushed<TC>>,
    dones: Vec<Done>,
    entries: u64,
    /// Where the log ends once this group is written.
    tail: Tail,
}

impl Batch {
    fn new(tail: Tail) -> Batch {
        Batch { buf: ng_seglog::new_group(), placed: Vec::new(), cbs: Vec::new(), dones: Vec::new(), entries: 0, tail }
    }
    fn has_records(&self) -> bool {
        self.buf.len() > ng_seglog::GROUP_HEADER_LEN
    }
}

/// The writer thread's state.
struct WState {
    dir: PathBuf,
    store: StoreId,
    w: ng_seglog::Writer,
    /// Where the synced log ends.
    written: Tail,
    /// Where it ends with every operation taken so far, the commit waiting included.
    cur: Tail,
    broken: Option<String>,
}

fn finish(b: Batch, r: &io::Result<()>) {
    for cb in b.cbs {
        cb.io_completed(match r {
            Ok(()) => Ok(()),
            Err(e) => Err(io::Error::other(e.to_string())),
        });
    }
    for d in b.dones {
        let _ = d.send(match r {
            Ok(()) => Ok(()),
            Err(e) => Err(io::Error::other(e.to_string())),
        });
    }
}

/// Makes the next segment, whose base names where the synced log ends, and writes to it.
fn roll(ws: &mut WState, shared: &Mutex<Shared>, stats: &LogStats) -> io::Result<()> {
    let base = ng_seglog::Base {
        prev: ws.written.last,
        chain: ws.written.chain,
        vote: ws.written.vote,
        commit: ws.written.commit,
        floor: None,
    };
    let seg = ng_seglog::create_segment(&ws.dir, &ws.store, ws.w.seq + 1, &base)?;
    let file = Arc::new(File::open(&seg.path)?);
    let w = ng_seglog::Writer::open(&seg)?;
    shared.lock().map_err(poisoned)?.files.insert(seg.seq, file);
    ws.w = w;
    stats.rolls.fetch_add(1, Ordering::Relaxed);
    Ok(())
}

/// Writes one group, records where its entries' payloads landed, then answers its callers.
fn flush(ws: &mut WState, mut b: Batch, shared: &Mutex<Shared>, stats: &LogStats) {
    if let Some(why) = ws.broken.as_ref() {
        let r = Err(io::Error::other(why.clone()));
        finish(b, &r);
        return;
    }
    if !b.has_records() {
        finish(b, &Ok(()));
        return;
    }
    let mut r = Ok(());
    if ws.w.len() >= ng_seglog::SEGMENT_ROLL {
        r = roll(ws, shared, stats);
    }
    let r = r.and_then(|()| {
        ng_seglog::seal_group(&mut b.buf);
        let seg = ws.w.seq;
        ws.w.write_group(&b.buf).map(|at| {
            if let Ok(mut g) = shared.lock() {
                let first = g.first;
                for &(index, seq, rel, len) in &b.placed {
                    if let Some(s) = index.checked_sub(first).and_then(|i| g.slots.get_mut(i as usize))
                        && s.seq == seq
                    {
                        s.loc = Loc::At { seg, off: at + rel as u64, len };
                    }
                }
            }
            stats.groups.fetch_add(1, Ordering::Relaxed);
            stats.entries.fetch_add(b.entries, Ordering::Relaxed);
        })
    });
    match &r {
        Ok(()) => ws.written = b.tail.clone(),
        Err(e) => {
            let why = format!("the log write or sync failed: {e}");
            eprintln!("ng-member: {why}");
            ws.broken = Some(why.clone());
            if let Ok(mut g) = shared.lock() {
                g.failed = Some(why);
            }
        }
    }
    finish(b, &r);
}

fn writer_loop(mut ws: WState, rx: mpsc::Receiver<WOp>, shared: Arc<Mutex<Shared>>, stats: Arc<LogStats>) {
    let mut pending_commit: Option<Vec<u8>> = None;
    while let Ok(first) = rx.recv() {
        let mut ops = vec![first];
        while let Ok(op) = rx.try_recv() {
            ops.push(op);
        }
        let mut b = Batch::new(ws.cur.clone());
        for op in ops {
            let size = match &op {
                WOp::Append { recs, .. } => recs.len(),
                WOp::Vote { rec, .. } | WOp::Commit { rec, .. } | WOp::CutBack { rec, .. } => rec.len(),
                WOp::Flush { .. } => 0,
            };
            // A group holds at most 64 MiB of records; one entry is at most 8 MiB.
            if b.has_records() && b.buf.len() + size + 64 > ng_seglog::GROUP_MAX {
                let next = Batch::new(ws.cur.clone());
                flush(&mut ws, std::mem::replace(&mut b, next), &shared, &stats);
            }
            match op {
                WOp::Append { recs, placed, last, cb } => {
                    let base = b.buf.len();
                    b.buf.extend_from_slice(&recs);
                    b.entries += placed.len() as u64;
                    b.placed.extend(placed.into_iter().map(|(i, s, rel, len)| (i, s, base + rel, len)));
                    b.cbs.push(cb);
                    ws.cur.last = Some(last.0);
                    ws.cur.chain = last.1;
                }
                WOp::Vote { rec, vote, done } => {
                    b.buf.extend_from_slice(&rec);
                    b.dones.push(done);
                    ws.cur.vote = Some(vote);
                }
                WOp::CutBack { rec, last, chain, done } => {
                    b.buf.extend_from_slice(&rec);
                    b.dones.push(done);
                    ws.cur.last = last;
                    ws.cur.chain = chain;
                }
                WOp::Commit { rec, commit } => {
                    pending_commit = Some(rec);
                    ws.cur.commit = commit;
                }
                WOp::Flush { done } => b.dones.push(done),
            }
            b.tail = ws.cur.clone();
        }
        if b.has_records() {
            // The newest commit leaves with the group; a commit alone is never written.
            if let Some(c) = pending_commit.take() {
                b.buf.extend_from_slice(&c);
            }
        }
        flush(&mut ws, b, &shared, &stats);
    }
}
