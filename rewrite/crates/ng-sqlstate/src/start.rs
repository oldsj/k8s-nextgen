//! The database's side of the start rules of ADR 0009 and its checkpoints.
//!
//! - **The clean-stop marker.** At a clean stop the applier checkpoints the whole write-ahead log
//!   and truncates it, closes its connection, syncs the database and writes `state.clean`,
//!   synced: the store, the database's size, its SHA-256 and its applied index and term. At start
//!   the database is trusted only if the marker is there, no write-ahead log is left, and the
//!   size, the hash, the applied index and the term all match, and the stamp passes
//!   (`stamp_problem`). The member removes the marker, synced, before it opens the database
//!   for writing. The marker finds damage, not forgery: it has no key, so a marker rewritten to
//!   match a damaged database is believed.
//! - **The probe.** Everything the start reads of the database before it accepts the store is
//!   read here without writing: the marker, the write-ahead log's size, and the `meta` row read
//!   through an immutable read-only connection, which takes no lock, makes no shared-memory file,
//!   and sees the main file only. After an unclean stop that `meta` row is the one of the last
//!   checkpoint: evidence of how far the log reached, never a state that is served.
//! - **Checkpoints off the commit.** SQLite's automatic checkpoint is off. A thread on its own
//!   connection runs a passive checkpoint each time 1 MiB of frames is not yet copied, and at
//!   least once a second while any frame is, then syncs the database file itself. The log
//!   restarts from its first frame only at a write that finds every frame copied, which a
//!   checkpoint beside a stream of writes never leaves, so the applier steps in between its
//!   transactions: once the log since its last restart passes 16 MiB with at most 1 MiB left to
//!   copy, it copies the rest on its own connection, and its next write restarts the log; once
//!   the log or what is left to copy passes 48 MiB, it waits for the checkpointer's step and
//!   copies on its own connection. The policy is the Go build's (`checkpoint.go`): the lines are
//!   on the log's length, not only on what is left to copy.
//! - **What holds the log.** An open read point keeps the log from restarting, so beside one it
//!   grows by what is written: a reader's, or a snapshot's copy, which reads the whole database
//!   from one point. Past 240 MiB the applier waits for a copy to end and then ends every open
//!   reader (`HOLDS_END`): a reader's limit is the writes made beside it, not a time.
//!
//! The checkpointer's connection reads the database once when it opens: SQLite answers a
//! checkpoint on a connection that has never read with nothing to do (a log and a count of -1),
//! and copies nothing. An answer of -1 is an error, never "nothing left".

use crate::read::OpenReaders;
use crate::{Meta, STORE_NEWER, hex, read_meta};
use rusqlite::wal::CheckpointMode;
use rusqlite::{Connection, MAIN_DB, OpenFlags};
use sha2::{Digest, Sha256};
use std::fs::{self, File};
use std::io::{self, Read, Write};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Condvar, Mutex};
use std::thread::JoinHandle;
use std::time::{Duration, Instant};

/// The checkpointer runs a passive checkpoint each time this much is not yet copied.
pub const CHECKPOINT_EVERY: u64 = 1 << 20;
/// Once the log since its last restart passes this with at most `CHECKPOINT_EVERY` left to
/// copy, the applier copies the rest after its commit, so that its next write restarts the log.
pub const APPLIER_CHECKPOINTS: u64 = 16 << 20;
/// Once the log or what is left to copy passes this, the applier waits for the checkpointer's
/// step and copies on its own connection. It is tested after a commit, so the log ends one group
/// of entries above it, and the line stands below the bound, `LOG_BOUND`.
pub const APPLIER_WAITS: u64 = 48 << 20;
/// What the log stays within when nothing holds it. Past it the store says what may.
pub const LOG_BOUND: u64 = 64 << 20;
/// Once the log passes this, something holds it: the applier waits for a snapshot's copy to end,
/// then ends every open reader, so that the log can restart; with the group that passed the line
/// the log stays within 256 MiB. A copy cannot be ended instead: a store whose copies never
/// finish never cuts its log. A program that opens the database on its own is not bounded.
pub const HOLDS_END: u64 = 240 << 20;
/// Once the log passes this and no copy holds it, tenants' readers do, one opened before another
/// ends: they are ended, and no reader opens until the log is copied, after which none holds it.
pub const TENANTS_END: u64 = 192 << 20;
/// How long the system's readers have to finish by themselves then.
const FINISH: Duration = Duration::from_millis(100);
/// The checkpointer runs a step at least this often while any frame is not copied.
const STEP_AT_LEAST: Duration = Duration::from_secs(1);
/// How long the applier waits before it goes on and says so.
const WAIT_LIMIT: Duration = Duration::from_secs(10);

/// The first word of a marker, naming its format.
const MARKER_FORMAT: &str = "nextgen-clean-1";

/// Frames written to the write-ahead log and how many a checkpoint has not yet copied, counted
/// from the applier's write-ahead log hook (the number of frames in the log after each commit)
/// and from each checkpoint's answer.
#[derive(Default)]
struct Counts {
    /// Frames in the log after the last commit.
    last: u64,
    /// Frames written since the database opened; never goes back.
    written: u64,
    /// `written` when the last checkpoint started.
    at_checkpoint: u64,
    /// Frames the last checkpoint left uncopied.
    left: u64,
    /// Times the log restarted from its first frame since the database opened.
    restarts: u64,
    /// The applier's 16 MiB rule stands down from a copy of its own that left frames uncopied
    /// (a reader holds them) until the log next restarts; the checkpointer and the 48 MiB rule
    /// go on.
    stood_down: bool,
    /// Whether the line for a log past 64 MiB with no restart has been printed.
    warned: bool,
}

impl Counts {
    /// Frames not yet copied to the database file: at most this many.
    fn pending(&self) -> u64 {
        self.left + (self.written - self.at_checkpoint)
    }
}

/// The write-ahead log's counts, shared by the applier, its hook and the checkpointer.
pub(crate) struct Wal {
    counts: Mutex<Counts>,
    grew: Condvar,
    page: u64,
    /// The readers that may be holding the log.
    pub(crate) readers: OpenReaders,
    /// Held while a reader opens, and by the applier while it copies a log that readers held.
    pub(crate) gate: Mutex<()>,
    /// Snapshot copies reading the database now.
    copies: AtomicU64,
}

impl Wal {
    pub(crate) fn new(page: u64) -> Arc<Wal> {
        Arc::new(Wal { counts: Mutex::new(Counts::default()), grew: Condvar::new(), page: page.max(512), readers: OpenReaders::default(), gate: Mutex::new(()), copies: AtomicU64::new(0) })
    }

    /// Called by the hook after each commit with the frames now in the log.
    pub(crate) fn committed(&self, frames: u64) {
        let Ok(mut c) = self.counts.lock() else { return };
        // The log restarts from its first frame after a checkpoint copied all of it.
        let delta = if frames >= c.last {
            frames - c.last
        } else {
            c.restarts += 1;
            c.stood_down = false;
            frames
        };
        c.written += delta;
        c.last = frames;
        if c.pending() * self.page >= CHECKPOINT_EVERY {
            self.grew.notify_one();
        }
        if !c.warned && c.last * self.page >= LOG_BOUND {
            c.warned = true;
            let held = if self.copies.load(Ordering::Acquire) > 0 { "a snapshot's copy is reading the database" } else { "a reader may be holding it" };
            eprintln!(
                "ng-sqlstate: the write-ahead log has passed 64 MiB ({} bytes) and has not restarted (restarts since open: {}): {held}",
                c.last * self.page,
                c.restarts
            );
        }
    }

    /// Bytes not yet copied to the database file, at most.
    pub(crate) fn pending_bytes(&self) -> u64 {
        self.counts.lock().map(|c| c.pending() * self.page).unwrap_or(0)
    }

    /// The log's length since its last restart and the bytes not yet copied, at most.
    fn sizes(&self) -> (u64, u64) {
        self.counts.lock().map(|c| (c.last * self.page, c.pending() * self.page)).unwrap_or((0, 0))
    }

    /// Runs a passive checkpoint on `conn`; `false` when it was skipped because a checkpoint was
    /// running on another connection, which is not an error.
    pub(crate) fn checkpoint(&self, conn: &Connection) -> Result<bool, String> {
        let before = self.counts.lock().map(|c| c.written).map_err(|_| "poisoned".to_string())?;
        match conn.wal_checkpoint_v2(Some(MAIN_DB), CheckpointMode::PASSIVE) {
            // -1 is SQLite's answer on a connection that does not see the write-ahead log: it
            // copied nothing, and how much is left is not known.
            Ok((log, done)) if log < 0 || done < 0 => {
                Err(format!("checkpoint: SQLite answered log={log} done={done}: this connection does not see the write-ahead log"))
            }
            Ok((log, done)) => {
                if let Ok(mut c) = self.counts.lock() {
                    c.at_checkpoint = before;
                    c.left = u64::try_from(log - done).unwrap_or(0);
                }
                Ok(true)
            }
            Err(rusqlite::Error::SqliteFailure(e, _)) if e.code == rusqlite::ErrorCode::DatabaseBusy => Ok(false),
            Err(e) => Err(format!("checkpoint: {e}")),
        }
    }
}

/// Registers the hook that counts frames on the applier's connection. The automatic checkpoint
/// is turned off first: it is itself a hook, and setting one replaces the other.
pub(crate) fn hook(conn: &mut Connection, wal: Arc<Wal>) -> rusqlite::Result<()> {
    conn.execute_batch("PRAGMA wal_autocheckpoint=0;")?;
    conn.wal_hook(Some(move |_: &mut rusqlite::hooks::Wal, frames: std::ffi::c_int| {
        wal.committed(u64::try_from(frames).unwrap_or(0));
        Ok(())
    }))
}

/// Syncs a file's data by path.
fn sync_file(path: &Path) -> io::Result<()> {
    File::open(path)?.sync_data()
}

/// The applier's own checkpoints, after its commit, on its own connection: past 48 MiB of log
/// or of frames not copied, a passive checkpoint once the checkpointer's step is done (waiting
/// at most 10 s), past 192 MiB of log tenants' readers ended first, and past
/// 240 MiB whatever holds it let go; past 16 MiB of log with at
/// most 1 MiB not copied, a passive checkpoint that copies the rest, so that the next write
/// restarts the log.
pub(crate) fn after_commit(wal: &Wal, conn: &Connection) -> Result<(), String> {
    let (log, pending) = wal.sizes();
    if log >= APPLIER_WAITS || pending >= APPLIER_WAITS {
        let mut _gate = None;
        if log >= HOLDS_END {
            let started = Instant::now();
            while wal.copies.load(Ordering::Acquire) > 0 {
                std::thread::sleep(Duration::from_millis(1));
            }
            let waited = started.elapsed().as_millis();
            if waited > 0 {
                eprintln!("ng-sqlstate: the write-ahead log is {log} bytes: writes waited {waited} ms for a snapshot's copy to end");
            }
        }
        if log >= TENANTS_END && wal.copies.load(Ordering::Acquire) == 0 {
            _gate = Some(wal.gate.lock().unwrap_or_else(std::sync::PoisonError::into_inner));
            let all = log >= HOLDS_END;
            let ended = wal.readers.end(all);
            if ended > 0 {
                let whose = if all { "readers" } else { "tenants' readers" };
                eprintln!("ng-sqlstate: the write-ahead log is {log} bytes and {whose} hold it: ended {ended} of them, which answer Expired");
            }
            let started = Instant::now();
            while !wal.readers.none() && started.elapsed() < FINISH {
                std::thread::sleep(Duration::from_millis(1));
            }
        }
        let started = Instant::now();
        while !wal.checkpoint(conn)? {
            if started.elapsed() > WAIT_LIMIT {
                eprintln!("ng-sqlstate: the write-ahead log is {log} bytes with {pending} not copied, and no checkpoint ran in 10 s; going on");
                return Ok(());
            }
            std::thread::sleep(Duration::from_millis(5));
        }
        return Ok(());
    }
    let stood_down = wal.counts.lock().map(|c| c.stood_down).unwrap_or(false);
    if log >= APPLIER_CHECKPOINTS && pending <= CHECKPOINT_EVERY && !stood_down {
        wal.checkpoint(conn)?;
        // A copy that left frames: a reader holds them, and the log cannot restart until it lets
        // go. Copying again after every commit would cost a sync each time and gain nothing, so
        // the rule stands down until the log restarts.
        if let Ok(mut c) = wal.counts.lock()
            && c.left > 0
        {
            c.stood_down = true;
        }
    }
    Ok(())
}

/// The write-ahead log's counts, read by the member's status.
#[derive(Clone)]
pub struct WalView(pub(crate) Arc<Wal>);

/// What `WalView::read` says.
#[derive(Clone, Copy, Debug, Default)]
pub struct WalCounts {
    /// The log's length since its last restart, in bytes.
    pub log: u64,
    /// Bytes not yet copied to the database file, at most.
    pub pending: u64,
    /// Times the log restarted since the database opened.
    pub restarts: u64,
    /// Whether the applier's 16 MiB rule stands down until the next restart.
    pub stood_down: bool,
}

/// A snapshot's copy reading the database, until it is dropped.
pub(crate) struct Copying(Arc<Wal>);

impl Drop for Copying {
    fn drop(&mut self) {
        self.0.copies.fetch_sub(1, Ordering::AcqRel);
    }
}

impl WalView {
    pub(crate) fn copying(&self) -> Copying {
        self.0.copies.fetch_add(1, Ordering::AcqRel);
        Copying(self.0.clone())
    }
    pub fn read(&self) -> WalCounts {
        let (log, pending) = self.0.sizes();
        let (restarts, stood_down) = self.0.counts.lock().map(|c| (c.restarts, c.stood_down)).unwrap_or((0, false));
        WalCounts { log, pending, restarts, stood_down }
    }
}

/// The replay's checkpoint after each group it applies. A group is many entries in one
/// transaction, so what is left to copy after its commit is seldom under 1 MiB, and the rule of
/// `after_commit` would let the log reach 48 MiB. Past 16 MiB of log the replay copies on its own
/// connection, after the checkpointer's step if one runs (waiting at most 10 s), and its next
/// group restarts the log.
pub(crate) fn after_group(wal: &Wal, conn: &Connection) -> Result<(), String> {
    let (log, pending) = wal.sizes();
    if log < APPLIER_CHECKPOINTS && pending < APPLIER_CHECKPOINTS {
        return Ok(());
    }
    let started = Instant::now();
    while !wal.checkpoint(conn)? {
        if started.elapsed() > WAIT_LIMIT {
            eprintln!("ng-sqlstate: the write-ahead log is {log} bytes with {pending} not copied, and no checkpoint ran in 10 s; going on");
            return Ok(());
        }
        std::thread::sleep(Duration::from_millis(5));
    }
    Ok(())
}

/// The checkpointer's thread.
pub struct Checkpointer {
    stop: Arc<AtomicBool>,
    wal: Arc<Wal>,
    thread: Option<JoinHandle<()>>,
}

impl Checkpointer {
    pub(crate) fn start(path: &Path, wal: Arc<Wal>) -> Result<Checkpointer, String> {
        let conn = Connection::open_with_flags(path, OpenFlags::SQLITE_OPEN_READ_WRITE | OpenFlags::SQLITE_OPEN_NO_MUTEX)
            .and_then(|c| c.execute_batch("PRAGMA busy_timeout=1000;").map(|_| c))
            .map_err(|e| format!("the checkpointer's connection: {e}"))?;
        // One read, so that the connection opens the write-ahead log and its index: until it
        // has read, a checkpoint on it does nothing (the break of PLAN.md's slice S3b skips it).
        if !cfg!(feature = "break-checkpointer-read") {
            conn.query_row("SELECT count(*) FROM sqlite_schema", [], |r| r.get::<_, i64>(0))
                .map_err(|e| format!("the checkpointer's first read: {e}"))?;
        }
        let stop = Arc::new(AtomicBool::new(false));
        let (st, w, p) = (stop.clone(), wal.clone(), path.to_path_buf());
        let thread = std::thread::Builder::new()
            .name("ng-checkpointer".into())
            .spawn(move || checkpointer_loop(conn, &w, &st, &p))
            .map_err(|e| e.to_string())?;
        Ok(Checkpointer { stop, wal, thread: Some(thread) })
    }

    /// Stops the thread and closes its connection.
    pub fn stop(mut self) {
        self.halt();
    }

    fn halt(&mut self) {
        self.stop.store(true, Ordering::Release);
        self.wal.grew.notify_all();
        if let Some(t) = self.thread.take() {
            let _ = t.join();
        }
    }
}

impl Drop for Checkpointer {
    fn drop(&mut self) {
        self.halt();
    }
}

fn checkpointer_loop(conn: Connection, wal: &Wal, stop: &AtomicBool, path: &Path) {
    // An error is said once every 10 s at most, with how many times it came.
    let mut said: Option<(Instant, u64)> = None;
    // A step runs at least once a second while any frame is not copied, as in the Go build.
    let mut stepped = Instant::now();
    loop {
        {
            let Ok(c) = wal.counts.lock() else { return };
            let page = wal.page;
            let r = wal.grew.wait_timeout_while(c, Duration::from_millis(200), |c| {
                !stop.load(Ordering::Acquire) && c.pending() * page < CHECKPOINT_EVERY
            });
            if r.is_err() {
                return;
            }
        }
        if stop.load(Ordering::Acquire) {
            return;
        }
        let pending = wal.pending_bytes();
        if pending == 0 || (pending < CHECKPOINT_EVERY && stepped.elapsed() < STEP_AT_LEAST) {
            continue;
        }
        stepped = Instant::now();
        if let Err(e) = wal.checkpoint(&conn) {
            match &mut said {
                Some((at, n)) if at.elapsed() < Duration::from_secs(10) => *n += 1,
                _ => {
                    let n = said.map(|(_, n)| n).unwrap_or(0);
                    eprintln!("ng-sqlstate: the checkpointer: {e} ({n} more since it was last said)");
                    said = Some((Instant::now(), 0));
                }
            }
            std::thread::sleep(Duration::from_millis(100));
            continue;
        }
        // SQLite syncs the database file only after a checkpoint that copied the whole log.
        if let Err(e) = sync_file(path) {
            eprintln!("ng-sqlstate: the checkpointer's sync: {e}");
        }
    }
}

/// What a clean stop recorded.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Marker {
    pub store: [u8; 16],
    pub size: u64,
    pub sha256: [u8; 32],
    pub applied: Option<(u64, u64)>,
}

impl Marker {
    fn line(&self) -> String {
        format!(
            "{MARKER_FORMAT} store={} size={} sha256={} applied={}\n",
            hex(&self.store),
            self.size,
            hex(&self.sha256),
            self.applied.map(|(i, t)| format!("{i}/{t}")).unwrap_or_else(|| "-".into())
        )
    }

    fn parse(text: &str) -> Result<Marker, String> {
        let mut w = text.split_whitespace();
        if w.next() != Some(MARKER_FORMAT) {
            return Err("not a marker of this format".into());
        }
        let mut field = |name: &str| -> Result<String, String> {
            w.next()
                .and_then(|kv| kv.strip_prefix(name)?.strip_prefix('=').map(str::to_string))
                .ok_or_else(|| format!("no {name}"))
        };
        let store = unhex::<16>(&field("store")?)?;
        let size = field("size")?.parse::<u64>().map_err(|e| e.to_string())?;
        let sha256 = unhex::<32>(&field("sha256")?)?;
        let applied = match field("applied")?.as_str() {
            "-" => None,
            a => {
                let (i, t) = a.split_once('/').ok_or("applied is not index/term")?;
                Some((i.parse::<u64>().map_err(|e| e.to_string())?, t.parse::<u64>().map_err(|e| e.to_string())?))
            }
        };
        Ok(Marker { store, size, sha256, applied })
    }
}

fn unhex<const N: usize>(s: &str) -> Result<[u8; N], String> {
    if s.len() != 2 * N {
        return Err(format!("{s:?} is not {N} bytes of hex"));
    }
    let mut out = [0u8; N];
    for (i, o) in out.iter_mut().enumerate() {
        *o = u8::from_str_radix(&s[2 * i..2 * i + 2], 16).map_err(|e| format!("{s:?}: {e}"))?;
    }
    Ok(out)
}

/// The size and SHA-256 of a file.
pub fn file_sum(path: &Path) -> io::Result<(u64, [u8; 32])> {
    let mut f = File::open(path)?;
    let mut h = Sha256::new();
    let mut buf = vec![0u8; 1 << 20];
    let mut n = 0u64;
    loop {
        let k = f.read(&mut buf)?;
        if k == 0 {
            break;
        }
        h.update(&buf[..k]);
        n += k as u64;
    }
    Ok((n, h.finalize().into()))
}

/// The write-ahead log and shared-memory files of a database.
pub fn side_files(db: &Path) -> [PathBuf; 2] {
    let s = db.as_os_str().to_string_lossy();
    [PathBuf::from(format!("{s}-wal")), PathBuf::from(format!("{s}-shm"))]
}

/// Writes the marker: to a temporary file, synced, renamed, and the folder synced.
pub(crate) fn write_marker(path: &Path, m: &Marker) -> io::Result<()> {
    let tmp = path.with_extension("tmp");
    let mut f = File::create(&tmp)?;
    f.write_all(m.line().as_bytes())?;
    f.sync_all()?;
    drop(f);
    fs::rename(&tmp, path)?;
    if let Some(dir) = path.parent() {
        File::open(dir)?.sync_all()?;
    }
    Ok(())
}

/// Removes the marker, synced. Nothing to do when there is none.
pub fn remove_marker(path: &Path) -> io::Result<bool> {
    match fs::remove_file(path) {
        Ok(()) => {
            if let Some(dir) = path.parent() {
                File::open(dir)?.sync_all()?;
            }
            Ok(true)
        }
        Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(false),
        Err(e) => Err(e),
    }
}

/// Removes a database and its side files, then syncs the folder.
pub fn remove_database(db: &Path) -> io::Result<()> {
    for p in std::iter::once(db.to_path_buf()).chain(side_files(db)) {
        match fs::remove_file(&p) {
            Ok(()) => {}
            Err(e) if e.kind() == io::ErrorKind::NotFound => {}
            Err(e) => return Err(e),
        }
    }
    if let Some(dir) = db.parent() {
        File::open(dir)?.sync_all()?;
    }
    Ok(())
}

/// An immutable, read-only connection: no lock, no shared-memory file, the main file only.
pub(crate) fn open_immutable(path: &Path) -> rusqlite::Result<Connection> {
    let mut uri = String::from("file:");
    for c in path.to_string_lossy().chars() {
        match c {
            '%' => uri.push_str("%25"),
            '?' => uri.push_str("%3f"),
            '#' => uri.push_str("%23"),
            c => uri.push(c),
        }
    }
    uri.push_str("?immutable=1");
    Connection::open_with_flags(uri, OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_URI | OpenFlags::SQLITE_OPEN_NO_MUTEX)
}

/// What the start reads of the database before it accepts the store. Reading it writes nothing.
#[derive(Debug)]
pub struct Probe {
    pub exists: bool,
    /// The write-ahead log's size, when there is one.
    pub wal_bytes: Option<u64>,
    pub marker: Option<Result<Marker, String>>,
    /// The `meta` row of the main file, read immutably.
    pub meta: Option<Result<Meta, String>>,
}

impl Probe {
    /// Whether anything of a database or its marker is there.
    pub fn anything(&self) -> bool {
        self.exists || self.wal_bytes.is_some() || self.marker.is_some()
    }
}

pub fn probe(db: &Path, marker: &Path) -> Probe {
    let exists = db.exists();
    let wal_bytes = fs::metadata(&side_files(db)[0]).ok().map(|m| m.len());
    let marker = match fs::read_to_string(marker) {
        Ok(text) => Some(Marker::parse(&text)),
        Err(e) if e.kind() == io::ErrorKind::NotFound => None,
        Err(e) => Some(Err(e.to_string())),
    };
    let meta = exists.then(|| {
        open_immutable(db)
            .and_then(|c| read_meta(&c))
            .map_err(|e| e.to_string())
            .and_then(|m| m.map(|(m, _)| m).ok_or_else(|| "no meta row".to_string()))
    });
    Probe { exists, wal_bytes, marker, meta }
}

/// Why the database `m` is the `meta` of is not one `release` goes on from, or `None` when it is.
/// The one place a stamp is judged, for the state database and for a snapshot of it, from what
/// that file says of itself and nothing else, so every start of one folder gets one answer
/// (ADR 0020; the Go build's `stampProblem`).
///
/// The stamp must be of the applied index. At `release`'s own cluster version, or before a
/// bootstrap, it must be `release`'s. At an earlier version the database is from before
/// `release`'s finalize entry, and every entry after it is in the log, the finalize included: a
/// stamp from that version up to `release` is gone on from. One at a later version is a later
/// release's.
pub(crate) fn stamp_problem(m: &Meta, release: u32) -> Option<String> {
    if m.cluster_version > release {
        return Some(format!("{STORE_NEWER}: it is at cluster version {}, above this release, {release}", m.cluster_version));
    }
    let (applied, _) = m.applied?;
    let lowest = if m.cluster_version == 0 { release } else { m.cluster_version };
    if m.stamp_index == Some(applied) && (lowest..=release).contains(&m.stamp_release) {
        return None;
    }
    Some(format!(
        "it applied through {applied} at cluster version {}, and its stamp names release {} at {}: not one that release {release} goes on from",
        m.cluster_version,
        m.stamp_release,
        m.stamp_index.map(|i| i.to_string()).unwrap_or_else(|| "nothing".into())
    ))
}

/// The start's test of a database: `Ok` with its `meta` when it may be trusted, `Err` with why
/// not. Reads the database file to hash it; writes nothing.
pub fn trust(db: &Path, p: &Probe) -> Result<Meta, String> {
    let marker = match &p.marker {
        None => return Err("no clean-stop marker: the last stop was not clean".into()),
        Some(Err(e)) => return Err(format!("the clean-stop marker does not read: {e}")),
        Some(Ok(m)) => m,
    };
    if !p.exists {
        return Err("no database".into());
    }
    if let Some(n) = p.wal_bytes
        && n > 0
    {
        return Err(format!("a write-ahead log of {n} bytes is left"));
    }
    let meta = match &p.meta {
        Some(Ok(m)) => m.clone(),
        Some(Err(e)) => return Err(format!("the database does not read: {e}")),
        None => return Err("no database".into()),
    };
    let (size, sum) = file_sum(db).map_err(|e| format!("the database does not read: {e}"))?;
    if size != marker.size || sum != marker.sha256 {
        return Err(format!(
            "the database is {size} bytes with SHA-256 {}, the marker says {} bytes with {}",
            hex(&sum),
            marker.size,
            hex(&marker.sha256)
        ));
    }
    if meta.store != marker.store || meta.applied != marker.applied {
        return Err("the database's store or applied index is not the marker's".into());
    }
    if let Some(why) = stamp_problem(&meta, crate::RELEASE) {
        return Err(format!("the database's stamp: {why}"));
    }
    Ok(meta)
}

/// The root page of the `meta` table and the page size: for the fault script, which puts a
/// database's pages back to an older copy but for that one.
pub fn meta_page(db: &Path) -> Result<(u32, u64), String> {
    let c = open_immutable(db).map_err(|e| e.to_string())?;
    let page: i64 = c.query_row("PRAGMA page_size", [], |r| r.get(0)).map_err(|e| e.to_string())?;
    let root: i64 = c
        .query_row("SELECT rootpage FROM sqlite_schema WHERE type = 'table' AND name = 'meta'", [], |r| r.get(0))
        .map_err(|e| e.to_string())?;
    Ok((u32::try_from(root).map_err(|e| e.to_string())?, u64::try_from(page).map_err(|e| e.to_string())?))
}

/// The applier's clean close: a checkpoint of the whole log that truncates it, the connection
/// closed, the database synced, hashed, and the marker written.
pub(crate) fn close_clean(conn: Connection, db: &Path, marker: &Path, meta: &Meta) -> Result<Marker, String> {
    // This member's readers are closed by now, so what is still in the way is another program's.
    let (log, done) = conn
        .wal_checkpoint_v2(Some(MAIN_DB), CheckpointMode::TRUNCATE)
        .map_err(|e| format!("the last checkpoint: {e}; another program may have the state database open"))?;
    if log != 0 || done != 0 {
        return Err(format!("the last checkpoint left {log} frames with {done} copied"));
    }
    conn.close().map_err(|(_, e)| format!("close: {e}"))?;
    sync_file(db).map_err(|e| format!("sync: {e}"))?;
    let (size, sha256) = file_sum(db).map_err(|e| format!("hash: {e}"))?;
    let m = Marker { store: meta.store, size, sha256, applied: meta.applied };
    write_marker(marker, &m).map_err(|e| format!("the marker: {e}"))?;
    Ok(m)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn marker_round_trips() {
        let m = Marker { store: [1; 16], size: 4096, sha256: [2; 32], applied: Some((7, 3)) };
        assert_eq!(Marker::parse(&m.line()), Ok(m.clone()));
        let none = Marker { applied: None, ..m };
        assert_eq!(Marker::parse(&none.line()), Ok(none));
        assert!(Marker::parse("nextgen-clean-1 store=00").is_err());
    }

    /// ADR 0020: what release 2 goes on from. (cluster version, stamp's release, stamp's index),
    /// for a database that applied through 9.
    #[test]
    fn a_stamp_is_judged_by_its_own_database() {
        let meta = |(cluster_version, stamp_release, stamp_index)| Meta {
            store: [1; 16],
            applied: Some((9, 1)),
            change: 9,
            chain: Some([0; 32]),
            membership: None,
            time: 0,
            running: 0,
            cluster_version,
            stamp_release,
            stamp_index: Some(stamp_index),
        };
        for ok in [(2, 2, 9), (1, 1, 9), (1, 2, 9), (0, 2, 9)] {
            assert_eq!(stamp_problem(&meta(ok), 2), None, "{ok:?}");
        }
        // Another index; an earlier release's applier at this version, or before a bootstrap; a
        // later release's applier; a later cluster version.
        for bad in [(2, 2, 8), (1, 1, 8), (2, 1, 9), (0, 1, 9), (1, 3, 9), (3, 3, 9), (3, 2, 9)] {
            assert!(stamp_problem(&meta(bad), 2).is_some(), "{bad:?}");
        }
    }
}
