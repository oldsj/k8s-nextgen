//! Snapshot files, slice S3 (PLAN.md, "A snapshot and the cut behind it").
//!
//! A snapshot is `snap/INDEX-TERM.db`, made by `VACUUM INTO` on a connection of its own, off the
//! applier, its index and term read from the copy itself. The copy is synced and renamed into
//! place, then `INDEX-TERM.sum` (its size and SHA-256) is written, synced and renamed, and the
//! folder synced. A snapshot is whole only when its sum is there and matches. Its index, term,
//! membership, chain and stamp are its `meta` row.
//!
//! A snapshot is tested before it is used or counted (`check`): the sum, then the `meta` row
//! read immutably (the store, the index and term its name gives, the stamp, a chain);
//! `check_meta` is the second half alone. Once a new snapshot is whole, the others are tested
//! newest first, each at most once in a process while its size and time are unchanged, and the
//! two newest that pass are kept; one that fails is set aside in `snap/damaged/`, never
//! repaired, and every other file is removed. Until an upgrade's finalize one more may be kept,
//! for the release before (`Rollback`).

use crate::start::{WalView, file_sum, open_immutable, stamp_problem};
use crate::{FORMAT, Meta, RELEASE, hex, read_meta};
use rusqlite::{Connection, OpenFlags};
use std::fs::{self, File};
use std::io::{self, Write};
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::time::{Duration, SystemTime};

/// The first word of a sum, naming its format.
const SUM_FORMAT: &str = "nextgen-snap-1";
/// The copy being made.
const MAKING: &str = "making.tmp";
/// Where a snapshot that failed its test is set aside.
pub const DAMAGED: &str = "damaged";
/// How many whole snapshots are kept.
pub const KEEP: usize = 2;

/// A snapshot file found in `snap/`, by its name.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SnapName {
    pub index: u64,
    pub term: u64,
    pub db: PathBuf,
    /// Its sum, when there is one.
    pub sum: Option<PathBuf>,
}

impl SnapName {
    pub fn name(&self) -> String {
        format!("{}-{}", self.index, self.term)
    }
}

fn sync_dir(dir: &Path) -> io::Result<()> {
    File::open(dir)?.sync_all()
}

fn parse_name(stem: &str) -> Option<(u64, u64)> {
    let (i, t) = stem.split_once('-')?;
    Some((i.parse().ok()?, t.parse().ok()?))
}

/// The snapshots in `snap`, newest first. Reads names only.
pub fn list(snap: &Path) -> io::Result<Vec<SnapName>> {
    let rd = match fs::read_dir(snap) {
        Ok(rd) => rd,
        Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(Vec::new()),
        Err(e) => return Err(e),
    };
    let mut out = Vec::new();
    for e in rd {
        let e = e?;
        let name = e.file_name().to_string_lossy().into_owned();
        if let Some(stem) = name.strip_suffix(".db")
            && let Some((index, term)) = parse_name(stem)
        {
            let sum = snap.join(format!("{stem}.sum"));
            out.push(SnapName { index, term, db: e.path(), sum: sum.exists().then_some(sum) });
        }
    }
    out.sort_by_key(|s| std::cmp::Reverse((s.index, s.term)));
    Ok(out)
}

/// What a snapshot made or stopped part-way leaves: the copy being made, a sum being written, a
/// copy with no sum, a sum with no copy. Removed only once the start has accepted the store.
pub fn leftovers(snap: &Path) -> io::Result<Vec<PathBuf>> {
    let rd = match fs::read_dir(snap) {
        Ok(rd) => rd,
        Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(Vec::new()),
        Err(e) => return Err(e),
    };
    let mut out = Vec::new();
    for e in rd {
        let e = e?;
        if e.file_type()?.is_dir() {
            continue;
        }
        let name = e.file_name().to_string_lossy().into_owned();
        let keep = if let Some(stem) = name.strip_suffix(".db") {
            parse_name(stem).is_some() && snap.join(format!("{stem}.sum")).exists()
        } else if let Some(stem) = name.strip_suffix(".sum") {
            parse_name(stem).is_some() && snap.join(format!("{stem}.db")).exists()
        } else {
            false
        };
        if !keep {
            out.push(e.path());
        }
    }
    Ok(out)
}

/// Removes files of `snap` and syncs it.
pub fn remove(snap: &Path, paths: &[PathBuf]) -> io::Result<()> {
    for p in paths {
        match fs::remove_file(p) {
            Ok(()) => {}
            Err(e) if e.kind() == io::ErrorKind::NotFound => {}
            Err(e) => return Err(e),
        }
    }
    if !paths.is_empty() {
        sync_dir(snap)?;
    }
    Ok(())
}

/// Sets a snapshot that failed its test aside in `snap/damaged/`, its sum with it.
pub fn set_aside(snap: &Path, s: &SnapName) -> io::Result<()> {
    let dir = snap.join(DAMAGED);
    if !dir.exists() {
        fs::create_dir(&dir)?;
        sync_dir(snap)?;
    }
    if let Some(sum) = &s.sum {
        fs::rename(sum, dir.join(format!("{}.sum", s.name())))?;
    }
    fs::rename(&s.db, dir.join(format!("{}.db", s.name())))?;
    sync_dir(&dir)?;
    sync_dir(snap)
}

fn read_sum(path: &Path) -> Result<(u64, [u8; 32]), String> {
    let text = fs::read_to_string(path).map_err(|e| format!("its sum does not read: {e}"))?;
    let mut w = text.split_whitespace();
    if w.next() != Some(SUM_FORMAT) {
        return Err("its sum is not of this format".into());
    }
    let mut field = |name: &str| -> Result<String, String> {
        w.next()
            .and_then(|kv| kv.strip_prefix(name)?.strip_prefix('=').map(str::to_string))
            .ok_or_else(|| format!("its sum has no {name}"))
    };
    let size = field("size")?.parse::<u64>().map_err(|e| format!("its sum's size: {e}"))?;
    let h = field("sha256")?;
    if h.len() != 64 {
        return Err("its sum's SHA-256 is not 32 bytes of hex".into());
    }
    let mut sha = [0u8; 32];
    for (i, o) in sha.iter_mut().enumerate() {
        *o = u8::from_str_radix(&h[2 * i..2 * i + 2], 16).map_err(|e| format!("its sum's SHA-256: {e}"))?;
    }
    Ok((size, sha))
}

/// The test of a snapshot: `Ok` with its `meta` when it may be used, `Err` with why not.
/// Hashes the file; writes nothing.
pub fn check(s: &SnapName, store: [u8; 16]) -> Result<Meta, String> {
    let sum = s.sum.as_ref().ok_or("it has no sum")?;
    let (size, sha) = read_sum(sum)?;
    if !cfg!(feature = "break-snapshot-sum") {
        let (n, h) = file_sum(&s.db).map_err(|e| format!("it does not read: {e}"))?;
        if n != size || h != sha {
            return Err(format!("it is {n} bytes with SHA-256 {}, its sum says {size} bytes with {}", hex(&h), hex(&sha)));
        }
    }
    check_meta(s, store)
}

/// The second half of `check`, without the sum: the `meta` row read immutably names the store,
/// the index and term the file's name gives, a stamp this release goes on from
/// (`stamp_problem`), and a chain.
pub fn check_meta(s: &SnapName, store: [u8; 16]) -> Result<Meta, String> {
    let c = open_immutable(&s.db).map_err(|e| format!("it does not open: {e}"))?;
    let (m, format) = read_meta(&c).map_err(|e| format!("its meta does not read: {e}"))?.ok_or("it has no meta row")?;
    if format != FORMAT {
        return Err(format!("it has layout {format}, this build reads {FORMAT}"));
    }
    if m.store != store {
        return Err(format!("it belongs to store {}", hex(&m.store)));
    }
    if m.applied != Some((s.index, s.term)) {
        return Err(format!("its meta says it applied {:?}, its name says {}", m.applied, s.name()));
    }
    if let Some(why) = stamp_problem(&m, RELEASE) {
        return Err(why);
    }
    if m.chain.is_none() {
        return Err("its meta names no chain".into());
    }
    Ok(m)
}

/// A snapshot's `meta` row, read immutably, without testing its sum.
pub fn meta_of(db: &Path) -> Result<Meta, String> {
    let c = open_immutable(db).map_err(|e| format!("{} does not open: {e}", db.display()))?;
    read_meta(&c).map_err(|e| format!("{}: {e}", db.display()))?.map(|(m, _)| m).ok_or_else(|| format!("{} has no meta row", db.display()))
}

/// Copies a snapshot to `db`, which must not exist, and syncs it and its folder.
pub fn restore(s: &SnapName, db: &Path) -> io::Result<()> {
    if db.exists() {
        return Err(io::Error::other(format!("{} exists; a restore writes a new database", db.display())));
    }
    fs::copy(&s.db, db)?;
    File::open(db)?.sync_all()?;
    if let Some(dir) = db.parent() {
        sync_dir(dir)?;
    }
    Ok(())
}

/// What the release before can start from, kept until an upgrade's finalize so that the upgrade
/// can be rolled back (ADR 0020). That release does not go on from a database or a snapshot this
/// one's applier wrote, and those are soon all there is; and it needs the log after its base.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Rollback {
    /// Nothing: the store is at this release's cluster version, or this folder's log began with
    /// a snapshot this release made on another member.
    None,
    /// The newest snapshot the cluster version's release goes on from.
    Snapshot(SnapName),
    /// The log from index 0: there is no such snapshot.
    Log,
}

impl Rollback {
    /// Whether a store at `version` can be rolled back: an upgrade to this release was started
    /// and is not finalized.
    fn open(version: u32) -> bool {
        version != 0 && version < RELEASE
    }

    /// Chooses among snapshots that passed their test, newest first, each with its `meta`, for a
    /// store at `version` whose log starts at `log_first`.
    pub fn of<'a>(mut whole: impl Iterator<Item = (&'a SnapName, Meta)>, version: u32, log_first: u64) -> Rollback {
        if !Rollback::open(version) {
            return Rollback::None;
        }
        match whole.find(|(s, m)| stamp_problem(m, version).is_none() && s.index + 1 >= log_first) {
            Some((s, _)) => Rollback::Snapshot(s.clone()),
            None if log_first == 0 => Rollback::Log,
            None => Rollback::None,
        }
    }

    /// The first entry the log must keep for it.
    pub fn log_from(&self) -> Option<u64> {
        match self {
            Rollback::None => None,
            Rollback::Snapshot(s) => Some(s.index + 1),
            Rollback::Log => Some(0),
        }
    }
}

/// What `make` made.
#[derive(Debug)]
pub struct Made {
    pub snap: SnapName,
    pub meta: Meta,
    /// The snapshots kept, newest first, each tested: at most two.
    pub kept: Vec<SnapName>,
    /// What is kept beside them, or among them, for the release before.
    pub rollback: Rollback,
    /// Snapshots that failed their test, set aside, each with why.
    pub aside: Vec<(SnapName, String)>,
    /// Files removed.
    pub removed: usize,
}

/// Snapshot files this process has tested and found whole: the path, its size and its time.
static TESTED: Mutex<Vec<(PathBuf, u64, SystemTime)>> = Mutex::new(Vec::new());

fn stat(p: &Path) -> Option<(u64, SystemTime)> {
    let m = fs::metadata(p).ok()?;
    Some((m.len(), m.modified().ok()?))
}

/// Notes that a snapshot file is whole, so this process need not hash it again.
fn note_tested(p: &Path) {
    if let (Some((size, at)), Ok(mut g)) = (stat(p), TESTED.lock()) {
        g.retain(|(q, _, _)| q != p);
        g.push((p.to_path_buf(), size, at));
    }
}

/// `check`, once a process while the file's size and time are unchanged.
fn check_once(s: &SnapName, store: [u8; 16]) -> Result<(), String> {
    let now = stat(&s.db);
    if let Ok(g) = TESTED.lock()
        && g.iter().any(|(q, size, at)| q == &s.db && now == Some((*size, *at)))
    {
        return Ok(());
    }
    check(s, store)?;
    note_tested(&s.db);
    Ok(())
}

/// Makes a snapshot of the database at `db` in `snap`: `VACUUM INTO` on a connection of its
/// own, the copy's `meta` read, the copy synced and renamed to INDEX-TERM.db, its sum written,
/// synced and renamed, the folder synced; then the others sorted (`keep`). `wal` is the write-ahead
/// log the copy holds while it reads. `pause` is called at three points, for the fault script.
pub fn make(db: &Path, snap: &Path, wal: &WalView, log_first: u64, pause: &dyn Fn(&str)) -> Result<Made, String> {
    let e = |what: &str| {
        let what = what.to_string();
        move |x: io::Error| format!("{what}: {x}")
    };
    if !snap.exists() {
        fs::create_dir_all(snap).map_err(e("make the snapshot folder"))?;
        if let Some(parent) = snap.parent() {
            sync_dir(parent).map_err(e("sync the member folder"))?;
        }
    }
    let tmp = snap.join(MAKING);
    remove(snap, std::slice::from_ref(&tmp)).map_err(e("remove an old copy"))?;
    {
        let _reading = wal.copying();
        let c = Connection::open_with_flags(db, OpenFlags::SQLITE_OPEN_READ_WRITE | OpenFlags::SQLITE_OPEN_NO_MUTEX)
            .map_err(|x| format!("the snapshot's connection: {x}"))?;
        c.busy_timeout(Duration::from_secs(5)).map_err(|x| format!("the snapshot's connection: {x}"))?;
        c.execute("VACUUM INTO ?1", [tmp.to_string_lossy().as_ref()]).map_err(|x| format!("VACUUM INTO: {x}"))?;
    }
    pause("snapshot-copied");
    let meta = {
        let c = open_immutable(&tmp).map_err(|x| format!("the copy does not open: {x}"))?;
        read_meta(&c).map_err(|x| format!("the copy's meta: {x}"))?.ok_or("the copy has no meta row")?.0
    };
    let (index, term) = meta.applied.ok_or("a snapshot of a database that applied nothing")?;
    File::open(&tmp).and_then(|f| f.sync_all()).map_err(e("sync the copy"))?;
    let (size, sha) = file_sum(&tmp).map_err(e("hash the copy"))?;
    let name = format!("{index}-{term}");
    let dbp = snap.join(format!("{name}.db"));
    let sump = snap.join(format!("{name}.sum"));
    if sump.exists() && dbp.exists() {
        // Nothing was applied since the last snapshot: it stands.
        remove(snap, &[tmp]).map_err(e("remove the copy"))?;
    } else {
        fs::rename(&tmp, &dbp).map_err(e("rename the copy"))?;
        // The copy was hashed as the file now named `dbp`.
        note_tested(&dbp);
        sync_dir(snap).map_err(e("sync the snapshot folder"))?;
        pause("snapshot-renamed");
        let stmp = snap.join(format!("{name}.sum.tmp"));
        let mut f = File::create(&stmp).map_err(e("write the sum"))?;
        f.write_all(format!("{SUM_FORMAT} size={size} sha256={}\n", hex(&sha)).as_bytes()).map_err(e("write the sum"))?;
        f.sync_all().map_err(e("sync the sum"))?;
        drop(f);
        fs::rename(&stmp, &sump).map_err(e("rename the sum"))?;
        sync_dir(snap).map_err(e("sync the snapshot folder"))?;
        pause("snapshot-summed");
    }
    let made = SnapName { index, term, db: dbp.clone(), sum: Some(sump.clone()) };
    if let Err(why) = check_once(&made, meta.store) {
        return Err(format!("the snapshot just made, {name}, does not pass its test: {why}"));
    }
    keep(snap, made, meta, log_first)
}

/// After a snapshot is made or installed: keep it and the newest older one that passes its
/// test; set aside each that fails, and each above it, which the database has not reached;
/// remove every other copy and sum, the sum first. A received snapshot above it is left as it
/// is: its install comes next, and this one was made between the two. What the release before can
/// start from is kept too, until the finalize (`Rollback`).
pub fn keep(snap: &Path, made: SnapName, meta: Meta, log_first: u64) -> Result<Made, String> {
    let e = |what: &str| {
        let what = what.to_string();
        move |x: io::Error| format!("{what}: {x}")
    };
    let (index, term, name) = (made.index, made.term, made.name());
    let all = list(snap).map_err(e("list the snapshots"))?;
    let (mut kept, mut aside, mut extra) = (vec![made.clone()], Vec::new(), Vec::new());
    for s in &all {
        if s.db == made.db {
            continue;
        }
        if s.sum.is_some() && (s.index, s.term) > (index, term) {
            if is_received(s) {
                continue;
            }
            aside.push((s.clone(), format!("it is above the snapshot {name}, which the database has not reached")));
            continue;
        }
        if s.sum.is_some() && kept.len() < KEEP {
            match check_once(s, meta.store) {
                Ok(()) => kept.push(s.clone()),
                Err(why) => aside.push((s.clone(), why)),
            }
            continue;
        }
        extra.push(s);
    }
    // Beyond the two, a snapshot is tested only while a rollback may start from it.
    let mut whole = kept.clone();
    if Rollback::open(meta.cluster_version) {
        for s in extra.iter().filter(|s| s.sum.is_some()) {
            match check_once(s, meta.store) {
                Ok(()) => whole.push((*s).clone()),
                Err(why) => aside.push(((*s).clone(), why)),
            }
        }
    }
    let rollback = Rollback::of(whole.iter().filter_map(|s| Some((s, meta_of(&s.db).ok()?))), meta.cluster_version, log_first);
    let mut gone = Vec::new();
    for s in extra {
        if matches!(&rollback, Rollback::Snapshot(r) if r.db == s.db) || aside.iter().any(|(a, _)| a.db == s.db) {
            continue;
        }
        if let Some(sum) = &s.sum {
            gone.push(sum.clone());
        }
        gone.push(s.db.clone());
        if is_received(s) {
            gone.push(received_mark(s));
        }
    }
    for (s, _) in &aside {
        set_aside(snap, s).map_err(e("set a snapshot aside"))?;
    }
    // A received snapshot kept here has been installed.
    if is_received(&made) {
        gone.push(received_mark(&made));
    }
    remove(snap, &gone).map_err(e("remove old snapshots"))?;
    Ok(Made { snap: made, meta, kept, rollback, aside, removed: gone.len() })
}

/// The copy of a received snapshot being written.
const RECEIVING: &str = "receiving.tmp";

/// The file beside a received snapshot, `INDEX-TERM.received`, that says it came from another
/// member and its install has not finished. A snapshot made here is of entries this member
/// applied, so the log reached its index; a received one is not, and a start that finds one
/// above the log's end knows the install stopped before its floor, not that the log lost its
/// tail. `keep` removes it once the install has replaced the database.
pub fn received_mark(s: &SnapName) -> PathBuf {
    s.db.with_extension("received")
}

/// Whether `s` carries the mark of a received snapshot whose install has not finished.
pub fn is_received(s: &SnapName) -> bool {
    received_mark(s).exists()
}

/// Writes a snapshot received from another member into `snap` as `INDEX-TERM.db` with its sum,
/// the way `make` writes its own: the copy written and synced under another name, renamed, the
/// folder synced, the sum written, synced and renamed, the folder synced. Then tests it as a
/// start would (`check`): it must name this store and the index and term it was sent as. A
/// snapshot already whole under that name is tested and used as it is. On any failure the file
/// is not left under its name. Nothing older is removed here: `keep` does that once the install
/// has replaced the database.
pub fn receive(snap: &Path, index: u64, term: u64, bytes: &[u8], store: [u8; 16]) -> Result<SnapName, String> {
    let e = |what: &str| {
        let what = what.to_string();
        move |x: io::Error| format!("{what}: {x}")
    };
    if !snap.exists() {
        fs::create_dir_all(snap).map_err(e("make the snapshot folder"))?;
        if let Some(parent) = snap.parent() {
            sync_dir(parent).map_err(e("sync the member folder"))?;
        }
    }
    let name = format!("{index}-{term}");
    let dbp = snap.join(format!("{name}.db"));
    let sump = snap.join(format!("{name}.sum"));
    let s = SnapName { index, term, db: dbp.clone(), sum: Some(sump.clone()) };
    if dbp.exists() && sump.exists() && check_once(&s, store).is_ok() {
        return Ok(s);
    }
    // A copy or a sum of this name that is not whole goes first, the sum first.
    let markp = received_mark(&s);
    remove(snap, &[sump.clone(), dbp.clone(), markp.clone()]).map_err(e("remove a part-written snapshot"))?;
    let tmp = snap.join(RECEIVING);
    remove(snap, std::slice::from_ref(&tmp)).map_err(e("remove an old received copy"))?;
    {
        let mut f = File::create(&tmp).map_err(e("write the received copy"))?;
        f.write_all(bytes).map_err(e("write the received copy"))?;
        f.sync_all().map_err(e("sync the received copy"))?;
    }
    let (size, sha) = file_sum(&tmp).map_err(e("hash the received copy"))?;
    fs::rename(&tmp, &dbp).map_err(e("rename the received copy"))?;
    sync_dir(snap).map_err(e("sync the snapshot folder"))?;
    // The mark is in place before the sum makes the snapshot whole.
    File::create(&markp).and_then(|f| f.sync_all()).map_err(e("write the received mark"))?;
    sync_dir(snap).map_err(e("sync the snapshot folder"))?;
    let stmp = snap.join(format!("{name}.sum.tmp"));
    let mut f = File::create(&stmp).map_err(e("write the sum"))?;
    f.write_all(format!("{SUM_FORMAT} size={size} sha256={}\n", hex(&sha)).as_bytes()).map_err(e("write the sum"))?;
    f.sync_all().map_err(e("sync the sum"))?;
    drop(f);
    fs::rename(&stmp, &sump).map_err(e("rename the sum"))?;
    sync_dir(snap).map_err(e("sync the snapshot folder"))?;
    match check_meta(&s, store) {
        Ok(_) => {
            note_tested(&dbp);
            Ok(s)
        }
        Err(why) => {
            let _ = remove(snap, &[sump, dbp]);
            Err(format!("the snapshot received as {name} does not pass its test: {why}"))
        }
    }
}
