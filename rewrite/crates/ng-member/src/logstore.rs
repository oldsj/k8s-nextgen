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
//! record (the last entry written and its chain, the newest vote, commit and floor), synced and
//! renamed into place, and writes the group there.
//!
//! A purge (slice S3) writes the floor record in a group and waits for its sync. Only then, on
//! the writer thread, does the cut move to `log/history/` each segment, from the first, whose
//! every entry is at or below both that floor and the older kept snapshot, so the log always
//! reaches back to the snapshot a start falls back to. Moved segments' entries leave memory.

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
use std::sync::atomic::{AtomicI64, AtomicU32, AtomicU64, Ordering};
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
    /// The newest floor synced: entries at or below it are no longer served.
    floor: Option<LogIdT>,
    /// How far the cut may go. None while fewer than two snapshots are kept, and then nothing
    /// moves.
    cut_limit: Option<Cut>,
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

/// How far the cut may go.
#[derive(Clone, Copy)]
pub(crate) struct Cut {
    /// The older kept snapshot's index: no segment with an entry above it moves.
    pub(crate) older: u64,
    /// The first entry kept for a rollback to the release before (`snap::Rollback`): no segment
    /// with it or an entry above it moves.
    pub(crate) rollback: Option<u64>,
}

/// How many segments the cut moves, from the first, and the bytes of those that stay only for a
/// rollback. A segment moves once another follows it. `segs` is SEQ, first index and path.
fn cut_of(segs: &[(u64, u64, PathBuf)], c: Cut) -> (usize, u64) {
    // The segments whose every entry is below `end`: the next one starts at or before it.
    let below = |end: u64| segs.iter().skip(1).take_while(|s| s.1 > 0 && s.1 <= end).count();
    let all = below(c.older.saturating_add(1));
    let n = c.rollback.map_or(all, |r| below(r).min(all));
    (n, segs[n..all].iter().map(|s| std::fs::metadata(&s.2).map_or(0, |m| m.len())).sum())
}

impl Shared {
    fn end(&self) -> u64 {
        self.first + self.slots.len() as u64
    }
    fn last(&self) -> Option<LogIdT> {
        self.slots.last().map(|s| log_id(self.end() - 1, s.term))
    }
    /// The term and chain at an index the log holds, or at the entry before the first.
    fn chain_at(&self, index: u64) -> Option<(u64, Hash)> {
        if let Some(b) = self.before
            && b.index == index
        {
            return Some((b.term, self.before_chain));
        }
        index.checked_sub(self.first).and_then(|i| self.slots.get(i as usize)).map(|s| (s.term, s.chain))
    }
}

/// Counters the status reads.
#[derive(Default)]
pub(crate) struct LogStats {
    pub(crate) groups: AtomicU64,
    pub(crate) entries: AtomicU64,
    pub(crate) rolls: AtomicU64,
    /// Segments moved to history since start.
    pub(crate) moved: AtomicU64,
    /// The newest stamp of any normal entry this member's log has taken, applied or installed
    /// (slice S4): a member that comes to lead stamps after it, since the leader before it ran
    /// on another clock.
    pub(crate) newest_time: AtomicI64,
    pub(crate) newest_running: AtomicI64,
    /// The highest cluster version of the entries in the log and of the state applied: what this
    /// member writes as leader, before its applier has reached the log's end too.
    newest_version: AtomicU32,
    /// The bytes of the segments that stay in the log only for a rollback.
    pub(crate) rollback_bytes: AtomicU64,
}

impl LogStats {
    pub(crate) fn raise_stamp(&self, time: i64, running: i64) {
        self.newest_time.fetch_max(time, Ordering::AcqRel);
        self.newest_running.fetch_max(running, Ordering::AcqRel);
    }
    pub(crate) fn raise_version(&self, version: u32) {
        self.newest_version.fetch_max(version, Ordering::AcqRel);
    }
    pub(crate) fn version(&self) -> u32 {
        self.newest_version.load(Ordering::Acquire)
    }
    pub(crate) fn newest_stamp(&self) -> (i64, i64) {
        (self.newest_time.load(Ordering::Acquire), self.newest_running.load(Ordering::Acquire))
    }
}

/// Where the log ends, as a base record names it.
#[derive(Clone)]
struct Tail {
    last: Option<ng_seglog::LogId>,
    chain: Hash,
    vote: Option<ng_seglog::Vote>,
    commit: Option<ng_seglog::LogId>,
    floor: Option<(ng_seglog::LogId, Hash)>,
}

type Done = oneshot::Sender<io::Result<()>>;

enum WOp {
    Append { recs: Vec<u8>, placed: Vec<(u64, u64, usize, u32)>, last: (ng_seglog::LogId, Hash), cb: IOFlushed<TC> },
    Vote { rec: Vec<u8>, vote: ng_seglog::Vote, done: Done },
    Commit { rec: Vec<u8>, commit: Option<ng_seglog::LogId> },
    CutBack { rec: Vec<u8>, last: Option<ng_seglog::LogId>, chain: Hash, done: Done },
    /// A floor record: answered once synced; then the cut moves segments at or below `cut`.
    Floor { rec: Vec<u8>, floor: (ng_seglog::LogId, Hash), cut: Option<Cut>, done: Done },
    /// Answered once every operation sent before it is synced.
    Flush { done: Done },
    /// The floor of a snapshot installed past the log's end (slice S4): every operation before
    /// it is synced, then the log starts again after the floor (`reset`).
    Reset { floor: (ng_seglog::LogId, Hash), done: Done },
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
    /// Why the log stopped taking writes, if a write or sync failed.
    pub(crate) fn failed(&self) -> Option<String> {
        self.shared.lock().ok().and_then(|g| g.failed.clone())
    }

    /// `seen` is how far the start's read-only pass found the cut could go, for the status alone:
    /// no segment is cut until a snapshot made in this process has tested the one the cut keeps
    /// the log reaching back to.
    pub(crate) fn start(l: &Loaded, seen: Option<Cut>) -> io::Result<LogStore> {
        let tail_seg = l.tail().ok_or_else(|| io::Error::other("a log with no segment"))?;
        let writer = ng_seglog::Writer::open(tail_seg)?;
        let mut files = BTreeMap::new();
        for s in &l.segments {
            files.insert(s.seq, Arc::new(File::open(&s.path)?));
        }
        let shared = Arc::new(Mutex::new(Shared {
            floor: l.floor.map(|(f, _)| log_id(f.index, f.term)),
            cut_limit: None,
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
        let tail = Tail { last: l.last(), chain: l.last_chain(), vote: l.vote, commit: l.commit, floor: l.floor };
        let segs: Vec<_> = l.segments.iter().map(|s| (s.seq, s.first, s.path.clone())).collect();
        let stats = Arc::new(LogStats::default());
        stats.rollback_bytes.store(seen.map_or(0, |c| cut_of(&segs, c).1), Ordering::Release);
        let ws = WState { dir: l.dir.clone(), store: l.store, w: writer, segs, written: tail.clone(), cur: tail, broken: None };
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

    /// The log's last entry, or the floor's when an install started the log again and nothing was
    /// written since: the member holds that entry, in its snapshot.
    pub(crate) fn last(&self) -> Option<LogIdT> {
        self.shared.lock().ok().and_then(|g| g.last().or(g.floor))
    }

    /// How many segments the log has.
    pub(crate) fn segments(&self) -> u64 {
        self.shared.lock().map(|g| g.files.len() as u64).unwrap_or(0)
    }

    /// The newest floor synced.
    pub(crate) fn floor(&self) -> Option<u64> {
        self.shared.lock().ok().and_then(|g| g.floor.map(|f| f.index))
    }

    /// The install's second step (PLAN.md, "Snapshots"): the floor at the installed snapshot's
    /// entry, synced before the database is replaced. When the log holds that entry with that
    /// chain it is a purge; otherwise (the log ends below it, or `openraft` has cut back a log
    /// that disagreed there) the log starts again in a new segment after the floor.
    pub(crate) async fn install_floor(&self, upto: LogIdT, chain: Hash) -> io::Result<()> {
        let f = seg_id(&upto);
        let (done_already, holds) = {
            let g = self.shared.lock().map_err(poisoned)?;
            (g.floor.is_some_and(|x| x.index >= upto.index), g.chain_at(f.index) == Some((f.term, chain)))
        };
        if done_already {
            return Ok(());
        }
        if holds {
            let mut me = self.clone();
            return RaftLogStorage::purge(&mut me, upto).await;
        }
        let (done, rx) = oneshot::channel();
        self.send(WOp::Reset { floor: (f, chain), done })?;
        rx.await.map_err(|_| io::Error::other("the log writer has stopped"))??;
        let mut g = self.shared.lock().map_err(poisoned)?;
        g.slots.clear();
        g.first = f.index + 1;
        g.before = Some(f);
        g.before_chain = chain;
        g.floor = Some(upto);
        if g.committed.is_none_or(|c| c.index < upto.index) {
            g.committed = Some(upto);
        }
        Ok(())
    }

    /// Sets how far the cut may go, after a snapshot is made or installed.
    pub(crate) fn set_cut_limit(&self, made: &ng_sqlstate::snap::Made) {
        if let Ok(mut g) = self.shared.lock() {
            g.cut_limit = made.kept.get(1).map(|s| Cut { older: s.index, rollback: made.rollback.log_from() });
        }
    }

    /// The first entry the log holds, or would.
    pub(crate) fn first(&self) -> u64 {
        self.shared.lock().map(|g| g.first).unwrap_or(0)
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
        Ok(LogState { last_purged_log_id: g.floor, last_log_id: g.last().or(g.floor) })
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
                if kind == EntryKind::Normal
                    && let Ok((t, r)) = ng_sqlstate::payload::stamp_fast(&payload)
                {
                    self.stats.raise_stamp(t, r);
                    self.stats.raise_version(ng_sqlstate::payload::release_of(&payload).unwrap_or(0));
                }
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

    /// Writes the floor record and returns once it is synced. The writer moves segments only
    /// after that sync.
    async fn purge(&mut self, upto: LogIdT) -> Result<(), io::Error> {
        let (rec, floor, cut) = {
            let g = self.shared.lock().map_err(poisoned)?;
            if g.floor.is_some_and(|f| f.index >= upto.index) {
                return Ok(());
            }
            let f = seg_id(&upto);
            let (term, chain) = g.chain_at(f.index).ok_or_else(|| io::Error::other(format!("a purge to {}, which the log does not hold", f.index)))?;
            if term != f.term {
                return Err(io::Error::other(format!("a purge to {}/{}, the log holds term {term} there", f.index, f.term)));
            }
            let mut rec = Vec::with_capacity(64);
            ng_seglog::put_floor(&mut rec, f, &chain);
            (rec, (f, chain), g.cut_limit.map(|c| Cut { older: c.older.min(f.index), ..c }))
        };
        let (done, rx) = oneshot::channel();
        self.send(WOp::Floor { rec, floor, cut, done })?;
        rx.await.map_err(|_| io::Error::other("the log writer has stopped"))??;
        let mut g = self.shared.lock().map_err(poisoned)?;
        if g.floor.is_none_or(|f| f.index < upto.index) {
            g.floor = Some(upto);
        }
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
    /// Every segment in the log folder, in order: SEQ, first index, path.
    segs: Vec<(u64, u64, PathBuf)>,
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

/// Makes the next segment, whose base names where the synced log ends, writes the head naming
/// it, and writes to it.
fn roll(ws: &mut WState, shared: &Mutex<Shared>, stats: &LogStats) -> io::Result<()> {
    let base = ng_seglog::Base {
        prev: ws.written.last,
        chain: ws.written.chain,
        vote: ws.written.vote,
        commit: ws.written.commit,
        floor: ws.written.floor,
    };
    let seg = ng_seglog::create_segment(&ws.dir, &ws.store, ws.w.seq + 1, &base)?;
    // The head names the new segment before it takes a group: once it holds one, its loss is
    // seen.
    let first = ws.segs.first().map(|s| s.0).unwrap_or(seg.seq);
    ng_seglog::write_head(&ws.dir, &ng_seglog::Head { store: ws.store, first, last: seg.seq })?;
    let file = Arc::new(File::open(&seg.path)?);
    let w = ng_seglog::Writer::open(&seg)?;
    shared.lock().map_err(poisoned)?.files.insert(seg.seq, file);
    ws.segs.push((seg.seq, seg.first, seg.path.clone()));
    ws.w = w;
    stats.rolls.fetch_add(1, Ordering::Relaxed);
    Ok(())
}

/// The writer has failed: it takes nothing more, and the member halts.
fn fail(ws: &mut WState, shared: &Mutex<Shared>, why: String) {
    eprintln!("ng-member: {why}");
    ws.broken = Some(why.clone());
    if let Ok(mut g) = shared.lock() {
        g.failed = Some(why);
    }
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
        Ok(()) => {
            ws.written = b.tail.clone();
        }
        Err(e) => fail(ws, shared, format!("the log write or sync failed: {e}")),
    }
    finish(b, &r);
}

/// The cut, run on the writer thread once a floor record is synced: writes the head naming the
/// first segment that stays, then moves to history, from the first, each segment that `cut_of`
/// names, and drops its entries from memory. A head or a move that fails stops the cut and is
/// said; the segment stays, which is always safe. One that has left its place by a move whose sync
/// failed is a failure of the writer, as any sync is: a head that a later roll writes would name it.
fn cut(ws: &mut WState, shared: &Mutex<Shared>, stats: &LogStats, upto: Cut) {
    crate::pause("cut-floor-synced");
    let (n, held) = cut_of(&ws.segs, upto);
    stats.rollback_bytes.store(held, Ordering::Release);
    if n > 0 {
        let h = ng_seglog::Head { store: ws.store, first: ws.segs[n].0, last: ws.w.seq };
        if let Err(e) = ng_seglog::write_head(&ws.dir, &h) {
            eprintln!("ng-member: the head was not written, so no segment moves: {e}");
            return;
        }
        crate::pause("cut-head-synced");
    }
    for _ in 0..n {
        let next_first = ws.segs[1].1;
        let (seq, _, path) = ws.segs[0].clone();
        if let Err(e) = ng_seglog::move_to_history(&ws.dir, &path) {
            if path.exists() {
                eprintln!("ng-member: segment {seq} did not move to history: {e}");
            } else {
                fail(ws, shared, format!("segment {seq} moved to history, and that was not synced: {e}"));
            }
            return;
        }
        ws.segs.remove(0);
        if let Ok(mut g) = shared.lock() {
            g.files.remove(&seq);
            let n = next_first.saturating_sub(g.first) as usize;
            if n > 0 && n <= g.slots.len() {
                let s = &g.slots[n - 1];
                let (term, chain) = (s.term, s.chain);
                g.slots.drain(..n);
                g.before = Some(ng_seglog::LogId { index: next_first - 1, term });
                g.before_chain = chain;
                g.first = next_first;
            }
        }
        stats.moved.fetch_add(1, Ordering::Relaxed);
        crate::pause("cut-moved");
    }
    if let Err(e) = ng_seglog::prune_history(&ws.dir, ng_seglog::HISTORY_CAP) {
        eprintln!("ng-member: history was not pruned: {e}");
    }
}

/// The floor of a snapshot installed past the log's end: a segment whose base names the
/// snapshot's entry and chain as the entry before it and as the floor, the head naming it alone,
/// then every older segment moved to history. The read pass takes such a segment as the log's
/// start (`ng_seglog`, `is_reset`), so a kill at any point leaves a log the next start reads: before
/// the head, the old log and a base-only segment after it; after, the new log, with the older
/// segments not yet moved dropped and moved by the start.
fn reset(ws: &mut WState, shared: &Mutex<Shared>, floor: (ng_seglog::LogId, Hash)) -> io::Result<()> {
    if let Some(why) = &ws.broken {
        return Err(io::Error::other(why.clone()));
    }
    let commit = match ws.cur.commit {
        Some(c) if c.index >= floor.0.index => Some(c),
        Some(_) | None => Some(floor.0),
    };
    let tail = Tail { last: Some(floor.0), chain: floor.1, vote: ws.cur.vote, commit, floor: Some(floor) };
    let base = ng_seglog::Base { prev: tail.last, chain: tail.chain, vote: tail.vote, commit: tail.commit, floor: tail.floor };
    let seg = ng_seglog::create_segment(&ws.dir, &ws.store, ws.w.seq + 1, &base)?;
    ng_seglog::write_head(&ws.dir, &ng_seglog::Head { store: ws.store, first: seg.seq, last: seg.seq })?;
    let file = Arc::new(File::open(&seg.path)?);
    let w = ng_seglog::Writer::open(&seg)?;
    let old = std::mem::take(&mut ws.segs);
    ws.segs.push((seg.seq, seg.first, seg.path.clone()));
    ws.w = w;
    ws.written = tail.clone();
    ws.cur = tail;
    shared.lock().map_err(poisoned)?.files.insert(seg.seq, file);
    for (seq, _, path) in &old {
        // A segment left here is dropped by the next start's read pass and moved then.
        if let Err(e) = ng_seglog::move_to_history(&ws.dir, path) {
            eprintln!("ng-member: segment {seq} did not move to history after a reset: {e}");
            break;
        }
        if let Ok(mut g) = shared.lock() {
            g.files.remove(seq);
        }
    }
    Ok(())
}

fn writer_loop(mut ws: WState, rx: mpsc::Receiver<WOp>, shared: Arc<Mutex<Shared>>, stats: Arc<LogStats>) {
    let mut pending_commit: Option<Vec<u8>> = None;
    while let Ok(first) = rx.recv() {
        // The cut asked for by a floor record in these operations, run once they are synced.
        let mut cut_upto: Option<Cut> = None;
        let mut ops = vec![first];
        while let Ok(op) = rx.try_recv() {
            ops.push(op);
        }
        let mut b = Batch::new(ws.cur.clone());
        for op in ops {
            let size = match &op {
                WOp::Append { recs, .. } => recs.len(),
                WOp::Vote { rec, .. } | WOp::Commit { rec, .. } | WOp::CutBack { rec, .. } | WOp::Floor { rec, .. } => rec.len(),
                WOp::Flush { .. } | WOp::Reset { .. } => 0,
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
                WOp::Floor { rec, floor, cut, done } => {
                    b.buf.extend_from_slice(&rec);
                    b.dones.push(done);
                    ws.cur.floor = Some(floor);
                    cut_upto = cut.or(cut_upto);
                }
                WOp::Flush { done } => b.dones.push(done),
                WOp::Reset { floor, done } => {
                    // Everything before the reset is synced first.
                    let next = Batch::new(ws.cur.clone());
                    flush(&mut ws, std::mem::replace(&mut b, next), &shared, &stats);
                    let _ = done.send(reset(&mut ws, &shared, floor));
                    // The new segment's base names the commit; one waiting from before it is older.
                    pending_commit = None;
                    b = Batch::new(ws.cur.clone());
                }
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
        // PLAN.md, S3: no segment moves before its floor record is synced.
        if let Some(upto) = cut_upto
            && ws.broken.is_none()
        {
            cut(&mut ws, &shared, &stats, upto);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The log an install starts again keeps the commit at the floor: a commit record that
    /// waited for a group from before it is not written after it.
    #[tokio::test]
    async fn a_reset_drops_the_commit_that_waited() {
        let dir = std::env::temp_dir().join(format!("ng-member-reset-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        let l = ng_seglog::create(&dir, &[5; 16]).unwrap();
        let mut log = LogStore::start(&l, None).unwrap();
        RaftLogStorage::<TC>::save_committed(&mut log, Some(log_id(3, 1))).await.unwrap();
        log.install_floor(log_id(50, 1), [6; 32]).await.unwrap();
        assert_eq!(log.last(), Some(log_id(50, 1)));
        // The next group, which a waiting commit leaves with.
        log.save_vote(&vote_of(&ng_seglog::Vote { term: 2, node: 1, committed: true })).await.unwrap();
        let l = ng_seglog::read(&dir).unwrap().unwrap();
        assert_eq!((l.first, l.commit.map(|c| c.index), l.vote.map(|v| v.term)), (51, Some(50), Some(2)));
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// A segment that has left the log by a move whose sync failed is named by no head after that:
    /// the writer takes nothing more, and the log is read again.
    #[tokio::test]
    async fn a_move_that_was_not_synced_ends_the_writer() {
        use ng_seglog::{ENTRY_FIXED, GROUP_HEADER_LEN, RECORD_HEADER_LEN, SEGMENT_ROLL};
        use std::os::unix::fs::PermissionsExt;
        let (dir, store) = (std::env::temp_dir().join(format!("ng-member-unsynced-{}", std::process::id())), [7; 16]);
        let _ = std::fs::remove_dir_all(&dir);
        // One entry in each of two segments. The second is a byte short of a roll.
        let l = ng_seglog::create(&dir, &store).unwrap();
        let mut chain = l.last_chain();
        let mut entry = |w: &mut ng_seglog::Writer, index, payload: &[u8]| {
            let hash = ng_seglog::sha256(payload);
            chain = ng_seglog::chain_next(&chain, index, 1, EntryKind::Normal, &hash);
            let mut g = ng_seglog::new_group();
            ng_seglog::put_entry(&mut g, index, 1, EntryKind::Normal, &hash, &chain, payload);
            ng_seglog::seal_group(&mut g);
            w.write_group(&g).unwrap();
            chain
        };
        let chain = entry(&mut ng_seglog::Writer::open(&l.segments[0]).unwrap(), 0, b"first");
        let base = ng_seglog::Base { prev: Some(ng_seglog::LogId { index: 0, term: 1 }), chain, vote: None, commit: None, floor: None };
        let second = ng_seglog::create_segment(&dir, &store, 2, &base).unwrap();
        ng_seglog::write_head(&dir, &ng_seglog::Head { store, first: 1, last: 2 }).unwrap();
        let mut w = ng_seglog::Writer::open(&second).unwrap();
        let rest = SEGMENT_ROLL as usize - 1 - w.len() as usize - GROUP_HEADER_LEN - RECORD_HEADER_LEN - ENTRY_FIXED;
        entry(&mut w, 1, &vec![0; rest]);

        let mut log = LogStore::start(&ng_seglog::read(&dir).unwrap().unwrap(), None).unwrap();
        log.shared.lock().unwrap().cut_limit = Some(Cut { older: 0, rollback: None });
        // A folder that takes a file, and that this user cannot open to sync.
        let history = dir.join(ng_seglog::HISTORY);
        let mode = |m| std::fs::set_permissions(&history, std::fs::Permissions::from_mode(m)).unwrap();
        std::fs::create_dir(&history).unwrap();
        mode(0o300);
        assert!(File::open(&history).is_err(), "root opens every folder: run this as another user");
        log.purge(log_id(0, 1)).await.unwrap();
        // The next write rolls, and a roll writes the head.
        let next = log.save_vote(&vote_of(&ng_seglog::Vote { term: 2, node: 1, committed: true })).await;
        mode(0o700);
        let l = ng_seglog::read(&dir).unwrap().unwrap();
        assert_eq!((l.first, l.last().map(|l| l.index)), (1, Some(1)));
        assert!(next.is_err() && log.failed().is_some(), "the writer goes on");
        let _ = std::fs::remove_dir_all(&dir);
    }
}
