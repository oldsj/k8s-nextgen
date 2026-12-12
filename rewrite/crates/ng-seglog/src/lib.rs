//! The log's files: groups, records, checksums, the chain, segments, the torn-tail rule and
//! `verify`. Owned by track S. Format 1 of PLAN.md, "The log format", as far as slice S1 needs:
//! one segment, the header, groups, and the entry, vote, commit and cut-back records. The floor
//! and base records, a segment's roll and history are S2 and S3; their record types are
//! reserved here and refused when read.
//!
//! All integers are little-endian.
//!
//! - Segment header, 48 bytes: `"NGLOG\0\0\0"`, format `u32` = 1, store id (16), SEQ `u64`,
//!   first index `u64`, CRC-32C of the 44 bytes before it.
//! - Group: `len u32 | crc u32 | records`; `len` counts the records' bytes, `crc` is CRC-32C over
//!   `len` and the records. One group is one write and one sync, and no record is written
//!   outside a group.
//! - Record: `len u32 | type u8 | body`; `len` counts the body, not the type byte.
//!
//! No system call here needs `unsafe`: syncs and reads at an offset are in the standard library.
#![forbid(unsafe_code)]

use sha2::{Digest, Sha256};
use std::fmt;
use std::fs::{self, File, OpenOptions};
use std::io::{self, Write};
use std::os::unix::fs::FileExt;
use std::path::{Path, PathBuf};

/// A SHA-256.
pub type Hash = [u8; 32];
/// A store's identity, random at bootstrap.
pub type StoreId = [u8; 16];

pub const MAGIC: [u8; 8] = *b"NGLOG\0\0\0";
pub const FORMAT: u32 = 1;
pub const HEADER_LEN: usize = 48;
pub const GROUP_HEADER_LEN: usize = 8;
pub const RECORD_HEADER_LEN: usize = 5;
/// The most a group's records may hold.
pub const GROUP_MAX: usize = 64 << 20;
/// Bytes of an entry record's body before its payload: index, term, kind, payload hash, chain.
pub const ENTRY_FIXED: usize = 8 + 8 + 1 + 32 + 32;
/// The value of an index or term in a log id that does not exist.
pub const NONE: u64 = u64::MAX;

pub const REC_ENTRY: u8 = 1;
pub const REC_VOTE: u8 = 2;
pub const REC_COMMIT: u8 = 3;
pub const REC_CUT_BACK: u8 = 4;
/// Reserved for S3: a log id and its chain below which a snapshot covers the log.
pub const REC_FLOOR: u8 = 5;
/// Reserved for S2: the first record of every segment.
pub const REC_BASE: u8 = 6;

/// The kind of an entry.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum EntryKind {
    Blank,
    Normal,
    Membership,
}

impl EntryKind {
    pub fn byte(self) -> u8 {
        match self {
            EntryKind::Blank => 0,
            EntryKind::Normal => 1,
            EntryKind::Membership => 2,
        }
    }
    pub fn from_byte(b: u8) -> Option<EntryKind> {
        match b {
            0 => Some(EntryKind::Blank),
            1 => Some(EntryKind::Normal),
            2 => Some(EntryKind::Membership),
            _ => None,
        }
    }
}

/// A log id: an index and the term of the leader that wrote it.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct LogId {
    pub index: u64,
    pub term: u64,
}

/// A vote: a term, the node voted for, and whether a quorum granted it.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Vote {
    pub term: u64,
    pub node: u64,
    pub committed: bool,
}

pub fn sha256(b: &[u8]) -> Hash {
    Sha256::digest(b).into()
}

/// The chain before index 0: SHA-256("nextgen-log-1" ‖ store id).
pub fn chain_genesis(store: &StoreId) -> Hash {
    let mut h = Sha256::new();
    h.update(b"nextgen-log-1");
    h.update(store);
    h.finalize().into()
}

/// chain(i) = SHA-256(chain(i-1) ‖ index ‖ term ‖ kind ‖ payload hash).
pub fn chain_next(prev: &Hash, index: u64, term: u64, kind: EntryKind, payload_hash: &Hash) -> Hash {
    let mut h = Sha256::new();
    h.update(prev);
    h.update(index.to_le_bytes());
    h.update(term.to_le_bytes());
    h.update([kind.byte()]);
    h.update(payload_hash);
    h.finalize().into()
}

fn put_u32(out: &mut Vec<u8>, v: u32) {
    out.extend_from_slice(&v.to_le_bytes());
}
fn put_u64(out: &mut Vec<u8>, v: u64) {
    out.extend_from_slice(&v.to_le_bytes());
}

fn record_header(out: &mut Vec<u8>, typ: u8, body_len: usize) {
    put_u32(out, body_len as u32);
    out.push(typ);
}

/// Appends an entry record and returns the offset of its payload within `out`.
pub fn put_entry(
    out: &mut Vec<u8>,
    index: u64,
    term: u64,
    kind: EntryKind,
    payload_hash: &Hash,
    chain: &Hash,
    payload: &[u8],
) -> usize {
    record_header(out, REC_ENTRY, ENTRY_FIXED + payload.len());
    put_u64(out, index);
    put_u64(out, term);
    out.push(kind.byte());
    out.extend_from_slice(payload_hash);
    out.extend_from_slice(chain);
    let at = out.len();
    out.extend_from_slice(payload);
    at
}

pub fn put_vote(out: &mut Vec<u8>, v: &Vote) {
    record_header(out, REC_VOTE, 17);
    put_u64(out, v.term);
    put_u64(out, v.node);
    out.push(u8::from(v.committed));
}

pub fn put_commit(out: &mut Vec<u8>, c: Option<LogId>) {
    record_header(out, REC_COMMIT, 16);
    let c = c.unwrap_or(LogId { index: NONE, term: NONE });
    put_u64(out, c.index);
    put_u64(out, c.term);
}

pub fn put_cut_back(out: &mut Vec<u8>, index: u64) {
    record_header(out, REC_CUT_BACK, 8);
    put_u64(out, index);
}

/// A buffer for one group, with room for its header at the front.
pub fn new_group() -> Vec<u8> {
    vec![0u8; GROUP_HEADER_LEN]
}

/// Fills in the header of a group made by `new_group` and filled with records.
pub fn seal_group(buf: &mut [u8]) {
    let len = (buf.len() - GROUP_HEADER_LEN) as u32;
    buf[0..4].copy_from_slice(&len.to_le_bytes());
    let crc = crc32c::crc32c_append(crc32c::crc32c(&buf[0..4]), &buf[GROUP_HEADER_LEN..]);
    buf[4..8].copy_from_slice(&crc.to_le_bytes());
}

fn header_bytes(store: &StoreId, seq: u64, first_index: u64) -> [u8; HEADER_LEN] {
    let mut h = [0u8; HEADER_LEN];
    h[0..8].copy_from_slice(&MAGIC);
    h[8..12].copy_from_slice(&FORMAT.to_le_bytes());
    h[12..28].copy_from_slice(store);
    h[28..36].copy_from_slice(&seq.to_le_bytes());
    h[36..44].copy_from_slice(&first_index.to_le_bytes());
    let crc = crc32c::crc32c(&h[0..44]);
    h[44..48].copy_from_slice(&crc.to_le_bytes());
    h
}

/// The file name of segment SEQ.
pub fn segment_name(seq: u64) -> String {
    format!("{seq:020}.seg")
}

/// Syncs a folder, so a file made or renamed in it stays.
pub fn sync_dir(dir: &Path) -> io::Result<()> {
    File::open(dir)?.sync_all()
}

/// Why a log cannot be started from as it is.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Damage {
    pub segment: String,
    pub offset: u64,
    pub why: String,
}

impl fmt::Display for Damage {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{} at offset {}: {}", self.segment, self.offset, self.why)
    }
}

fn damage(segment: &Path, offset: u64, why: impl Into<String>) -> Damage {
    let name = segment.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
    Damage { segment: name, offset, why: why.into() }
}

/// A torn tail found in the last segment: the bytes from `offset` to the end are cut.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Torn {
    pub segment: PathBuf,
    pub offset: u64,
    pub bytes: u64,
}

/// One entry as the read pass found it: where its payload lies, and its chain.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Slot {
    pub term: u64,
    pub kind: EntryKind,
    pub chain: Hash,
    /// The payload's offset in the segment file.
    pub off: u64,
    pub len: u32,
}

/// What the read pass found in a log folder. Nothing was written to find it.
#[derive(Debug)]
pub struct Loaded {
    pub store: StoreId,
    /// The one segment.
    pub path: PathBuf,
    /// Where the last whole group ends: the length the file has once a torn tail is cut.
    pub end: u64,
    pub torn: Option<Torn>,
    /// The index of the first slot.
    pub first: u64,
    /// The entries, contiguous from `first`, after every cut-back.
    pub slots: Vec<Slot>,
    pub vote: Option<Vote>,
    pub commit: Option<LogId>,
    pub groups: u64,
    pub records: u64,
}

impl Loaded {
    /// The log id of the last entry.
    pub fn last(&self) -> Option<LogId> {
        let n = self.slots.len() as u64;
        self.slots.last().map(|s| LogId { index: self.first + n - 1, term: s.term })
    }
}

/// A group's records at a known place in a segment.
struct Group<'a> {
    off: u64,
    records: &'a [u8],
}

/// Whether a whole, valid group starts at `at`.
fn group_at(data: &[u8], at: usize) -> Option<usize> {
    if data.len() < at + GROUP_HEADER_LEN {
        return None;
    }
    let len = u32::from_le_bytes(data[at..at + 4].try_into().ok()?) as usize;
    if !(RECORD_HEADER_LEN..=GROUP_MAX).contains(&len) || data.len() - at - GROUP_HEADER_LEN < len {
        return None;
    }
    let crc = u32::from_le_bytes(data[at + 4..at + 8].try_into().ok()?);
    let body = &data[at + GROUP_HEADER_LEN..at + GROUP_HEADER_LEN + len];
    if crc32c::crc32c_append(crc32c::crc32c(&data[at..at + 4]), body) != crc {
        return None;
    }
    Some(len)
}

/// Splits a segment's bytes after the header into groups. A group that fails its checksum or
/// runs past the end is a torn tail when `last` and no whole group follows it, searched byte by
/// byte to the end; otherwise it is damage.
fn split_groups<'a>(path: &Path, data: &'a [u8], last: bool) -> Result<(Vec<Group<'a>>, usize, Option<usize>), Damage> {
    let mut groups = Vec::new();
    let mut at = HEADER_LEN;
    while at < data.len() {
        match group_at(data, at) {
            Some(len) => {
                groups.push(Group { off: at as u64, records: &data[at + GROUP_HEADER_LEN..at + GROUP_HEADER_LEN + len] });
                at += GROUP_HEADER_LEN + len;
            }
            None => {
                if let Some(next) = (at + 1..data.len()).find(|&i| group_at(data, i).is_some()) {
                    return Err(damage(path, at as u64, format!("a bad group with a whole group after it at offset {next}")));
                }
                if !last {
                    return Err(damage(path, at as u64, "a bad group in a segment that is not the last"));
                }
                return Ok((groups, at, Some(at)));
            }
        }
    }
    Ok((groups, at, None))
}

/// One record as read: its type and body.
pub struct RecordRef<'a> {
    pub typ: u8,
    pub body: &'a [u8],
    /// The body's offset in the file.
    pub off: u64,
}

fn split_records<'a>(path: &Path, g: &Group<'a>) -> Result<Vec<RecordRef<'a>>, Damage> {
    let mut out = Vec::new();
    let mut at = 0usize;
    let b = g.records;
    while at < b.len() {
        let here = g.off + (GROUP_HEADER_LEN + at) as u64;
        if b.len() - at < RECORD_HEADER_LEN {
            return Err(damage(path, here, "a record header runs past its group"));
        }
        let len = u32::from_le_bytes(b[at..at + 4].try_into().map_err(|_| damage(path, here, "short"))?) as usize;
        let typ = b[at + 4];
        let start = at + RECORD_HEADER_LEN;
        if b.len() - start < len {
            return Err(damage(path, here, "a record runs past its group"));
        }
        out.push(RecordRef { typ, body: &b[start..start + len], off: g.off + (GROUP_HEADER_LEN + start) as u64 });
        at = start + len;
    }
    Ok(out)
}

fn u64_at(b: &[u8], at: usize) -> u64 {
    let mut a = [0u8; 8];
    a.copy_from_slice(&b[at..at + 8]);
    u64::from_le_bytes(a)
}

fn read_header(path: &Path, data: &[u8]) -> Result<(StoreId, u64, u64), Damage> {
    if data.len() < HEADER_LEN {
        return Err(damage(path, 0, "shorter than a segment header"));
    }
    if data[0..8] != MAGIC {
        return Err(damage(path, 0, "not a segment: the magic does not match"));
    }
    let crc = u32::from_le_bytes([data[44], data[45], data[46], data[47]]);
    if crc32c::crc32c(&data[0..44]) != crc {
        return Err(damage(path, 0, "the segment header fails its checksum"));
    }
    let format = u32::from_le_bytes([data[8], data[9], data[10], data[11]]);
    if format != FORMAT {
        return Err(damage(path, 8, format!("format {format}, this build reads format {FORMAT}")));
    }
    let mut store = [0u8; 16];
    store.copy_from_slice(&data[12..28]);
    Ok((store, u64_at(data, 28), u64_at(data, 36)))
}

/// The segments in a log folder, in order. S1 writes one.
fn list_segments(dir: &Path) -> io::Result<Vec<(u64, PathBuf)>> {
    let mut segs = Vec::new();
    let rd = match fs::read_dir(dir) {
        Ok(rd) => rd,
        Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(segs),
        Err(e) => return Err(e),
    };
    for e in rd {
        let e = e?;
        let name = e.file_name().to_string_lossy().into_owned();
        if let Some(stem) = name.strip_suffix(".seg")
            && stem.len() == 20
            && let Ok(seq) = stem.parse::<u64>()
        {
            segs.push((seq, e.path()));
        }
    }
    segs.sort();
    Ok(segs)
}

/// Why a log folder could not be read.
#[derive(Debug)]
pub enum OpenError {
    Damage(Damage),
    Io(io::Error),
}

impl fmt::Display for OpenError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            OpenError::Damage(d) => write!(f, "damage: {d}"),
            OpenError::Io(e) => write!(f, "{e}"),
        }
    }
}

/// The read pass: reads the log folder without writing, checks every group's checksum, every
/// record, every payload hash and the chain, applies cut-backs, and finds a torn tail. `None`
/// when the folder holds no segment.
pub fn read(dir: &Path) -> Result<Option<Loaded>, OpenError> {
    let segs = list_segments(dir).map_err(OpenError::Io)?;
    if segs.is_empty() {
        return Ok(None);
    }
    if segs.len() > 1 {
        // A segment's roll is S2.
        return Err(OpenError::Damage(damage(&segs[1].1, 0, "more than one segment: this build writes and reads one")));
    }
    let path = segs[0].1.clone();
    let data = fs::read(&path).map_err(OpenError::Io)?;
    let (store, seq, first) = read_header(&path, &data).map_err(OpenError::Damage)?;
    if seq != segs[0].0 {
        return Err(OpenError::Damage(damage(&path, 28, format!("the header names segment {seq}"))));
    }
    let (groups, end, torn_at) = split_groups(&path, &data, true).map_err(OpenError::Damage)?;
    let mut l = Loaded {
        store,
        path: path.clone(),
        end: end as u64,
        torn: torn_at.map(|at| Torn { segment: path.clone(), offset: at as u64, bytes: (data.len() - at) as u64 }),
        first,
        slots: Vec::new(),
        vote: None,
        commit: None,
        groups: groups.len() as u64,
        records: 0,
    };
    let genesis = chain_genesis(&store);
    for g in &groups {
        for r in split_records(&path, g).map_err(OpenError::Damage)? {
            l.records += 1;
            apply_record(&mut l, &path, &r, &genesis).map_err(OpenError::Damage)?;
        }
    }
    Ok(Some(l))
}

fn apply_record(l: &mut Loaded, path: &Path, r: &RecordRef<'_>, genesis: &Hash) -> Result<(), Damage> {
    let at = r.off;
    let b = r.body;
    match r.typ {
        REC_ENTRY => {
            if b.len() < ENTRY_FIXED {
                return Err(damage(path, at, "an entry record shorter than its fixed fields"));
            }
            let index = u64_at(b, 0);
            let term = u64_at(b, 8);
            let kind = EntryKind::from_byte(b[16]).ok_or_else(|| damage(path, at, format!("entry kind {}", b[16])))?;
            let mut ph = [0u8; 32];
            ph.copy_from_slice(&b[17..49]);
            let mut chain = [0u8; 32];
            chain.copy_from_slice(&b[49..81]);
            let payload = &b[ENTRY_FIXED..];
            let end = l.first + l.slots.len() as u64;
            if index != end {
                return Err(damage(path, at, format!("entry {index} where the log ends before {end} and no cut-back moved it")));
            }
            if sha256(payload) != ph {
                return Err(damage(path, at, format!("entry {index}: the payload hash does not match")));
            }
            let prev = match l.slots.last() {
                Some(s) => s.chain,
                None if index == 0 => *genesis,
                None => return Err(damage(path, at, format!("entry {index} first in a log with no floor"))),
            };
            if chain_next(&prev, index, term, kind, &ph) != chain {
                return Err(damage(path, at, format!("entry {index}: the chain does not follow")));
            }
            l.slots.push(Slot { term, kind, chain, off: at + ENTRY_FIXED as u64, len: payload.len() as u32 });
        }
        REC_VOTE => {
            if b.len() != 17 {
                return Err(damage(path, at, "a vote record of the wrong length"));
            }
            l.vote = Some(Vote { term: u64_at(b, 0), node: u64_at(b, 8), committed: b[16] != 0 });
        }
        REC_COMMIT => {
            if b.len() != 16 {
                return Err(damage(path, at, "a commit record of the wrong length"));
            }
            let (index, term) = (u64_at(b, 0), u64_at(b, 8));
            l.commit = if index == NONE && term == NONE { None } else { Some(LogId { index, term }) };
        }
        REC_CUT_BACK => {
            if b.len() != 8 {
                return Err(damage(path, at, "a cut-back record of the wrong length"));
            }
            let index = u64_at(b, 0);
            let end = l.first + l.slots.len() as u64;
            if index < l.first || index > end {
                return Err(damage(path, at, format!("a cut-back to {index} outside the log, which holds {} to {end}", l.first)));
            }
            l.slots.truncate((index - l.first) as usize);
        }
        REC_FLOOR | REC_BASE => {
            return Err(damage(path, at, format!("record type {} is not read by this build", r.typ)));
        }
        t => return Err(damage(path, at, format!("unknown record type {t}"))),
    }
    Ok(())
}

/// Makes a new log folder with its first segment: the header written to a temporary file,
/// synced, renamed, and the folder synced.
pub fn create(dir: &Path, store: &StoreId) -> io::Result<Loaded> {
    fs::create_dir_all(dir)?;
    let name = segment_name(1);
    let tmp = dir.join(format!("{name}.tmp"));
    let path = dir.join(&name);
    let mut f = File::create(&tmp)?;
    f.write_all(&header_bytes(store, 1, 0))?;
    f.sync_all()?;
    drop(f);
    fs::rename(&tmp, &path)?;
    sync_dir(dir)?;
    if let Some(parent) = dir.parent() {
        sync_dir(parent)?;
    }
    Ok(Loaded {
        store: *store,
        path,
        end: HEADER_LEN as u64,
        torn: None,
        first: 0,
        slots: Vec::new(),
        vote: None,
        commit: None,
        groups: 0,
        records: 0,
    })
}

/// Cuts a torn tail the read pass found, and syncs.
pub fn cut_torn(t: &Torn) -> io::Result<()> {
    let f = OpenOptions::new().write(true).open(&t.segment)?;
    f.set_len(t.offset)?;
    f.sync_all()
}

/// Appends sealed groups to the segment: one write and one data sync a group.
pub struct Writer {
    file: File,
    len: u64,
    pub groups: u64,
}

impl Writer {
    /// Opens the segment for appending. `end` is where its last whole group ends.
    pub fn open(path: &Path, end: u64) -> io::Result<Writer> {
        let file = OpenOptions::new().write(true).open(path)?;
        let len = file.metadata()?.len();
        if len != end {
            return Err(io::Error::other(format!("{} is {len} bytes, the log ends at {end}: cut its tail first", path.display())));
        }
        Ok(Writer { file, len, groups: 0 })
    }

    /// Writes one group sealed by `seal_group` at the end of the segment and syncs it. Returns
    /// the group's offset. No write starts before the sync before it returned: the caller
    /// holds the writer.
    pub fn write_group(&mut self, sealed: &[u8]) -> io::Result<u64> {
        let at = self.len;
        self.file.write_all_at(sealed, at)?;
        self.file.sync_data()?;
        self.len += sealed.len() as u64;
        self.groups += 1;
        Ok(at)
    }

    pub fn len(&self) -> u64 {
        self.len
    }

    pub fn is_empty(&self) -> bool {
        self.len <= HEADER_LEN as u64
    }
}

/// Reads a payload from a segment at an offset the read pass or the writer recorded.
pub fn read_payload(file: &File, off: u64, len: u32) -> io::Result<Vec<u8>> {
    let mut buf = vec![0u8; len as usize];
    file.read_exact_at(&mut buf, off)?;
    Ok(buf)
}

/// What `verify` found.
#[derive(Debug)]
pub struct Summary {
    pub store: StoreId,
    pub groups: u64,
    pub records: u64,
    pub first: u64,
    pub last: Option<LogId>,
    pub commit: Option<LogId>,
    pub vote: Option<Vote>,
    pub torn: Option<Torn>,
}

/// Verifies a log folder: the read pass, reporting what it found. Writes nothing.
pub fn verify(dir: &Path) -> Result<Option<Summary>, OpenError> {
    Ok(read(dir)?.map(|l| Summary {
        store: l.store,
        groups: l.groups,
        records: l.records,
        first: l.first,
        last: l.last(),
        commit: l.commit,
        vote: l.vote,
        torn: l.torn.clone(),
    }))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn tmpdir(name: &str) -> PathBuf {
        let d = std::env::temp_dir().join(format!("ng-seglog-{name}-{}", std::process::id()));
        let _ = fs::remove_dir_all(&d);
        fs::create_dir_all(&d).unwrap();
        d
    }

    /// Writes `n` entries, one group each, and returns the segment's path and each group's
    /// offset.
    fn write_entries(dir: &Path, store: &StoreId, n: u64) -> (PathBuf, Vec<u64>) {
        let l = create(dir, store).unwrap();
        let mut w = Writer::open(&l.path, l.end).unwrap();
        let mut prev = chain_genesis(store);
        let mut offs = Vec::new();
        for i in 0..n {
            let payload = format!("payload {i}").into_bytes();
            let ph = sha256(&payload);
            let c = chain_next(&prev, i, 1, EntryKind::Normal, &ph);
            let mut g = new_group();
            put_entry(&mut g, i, 1, EntryKind::Normal, &ph, &c, &payload);
            put_commit(&mut g, Some(LogId { index: i, term: 1 }));
            seal_group(&mut g);
            offs.push(w.write_group(&g).unwrap());
            prev = c;
        }
        (l.path, offs)
    }

    #[test]
    fn group_checksum_covers_len_and_records() {
        let mut g = new_group();
        put_cut_back(&mut g, 7);
        seal_group(&mut g);
        let mut data = vec![0u8; HEADER_LEN];
        data.extend_from_slice(&g);
        assert!(group_at(&data, HEADER_LEN).is_some());
        // A flipped bit in a record fails the checksum.
        let mut bad = data.clone();
        let last = bad.len() - 1;
        bad[last] ^= 1;
        assert!(group_at(&bad, HEADER_LEN).is_none());
        // So does a changed length, even one that still fits.
        let mut bad = data.clone();
        bad.extend_from_slice(&[0u8; 4]);
        let len = u32::from_le_bytes(bad[HEADER_LEN..HEADER_LEN + 4].try_into().unwrap()) + 4;
        bad[HEADER_LEN..HEADER_LEN + 4].copy_from_slice(&len.to_le_bytes());
        assert!(group_at(&bad, HEADER_LEN).is_none());
    }

    #[test]
    fn chain_is_checked_on_read() {
        let d = tmpdir("chain");
        let store = [7u8; 16];
        write_entries(&d, &store, 5);
        let l = read(&d).unwrap().unwrap();
        assert_eq!(l.slots.len(), 5);
        assert_eq!(l.last(), Some(LogId { index: 4, term: 1 }));
        assert_eq!(l.commit, Some(LogId { index: 4, term: 1 }));
        // A group whose checksum is right but whose chain is wrong is damage, not a torn tail.
        let l2 = create(&tmpdir("chain2"), &store).unwrap();
        let mut w = Writer::open(&l2.path, l2.end).unwrap();
        let payload = b"x".to_vec();
        let ph = sha256(&payload);
        let wrong = chain_next(&[0u8; 32], 0, 1, EntryKind::Normal, &ph);
        let mut g = new_group();
        put_entry(&mut g, 0, 1, EntryKind::Normal, &ph, &wrong, &payload);
        seal_group(&mut g);
        w.write_group(&g).unwrap();
        match read(l2.path.parent().unwrap()) {
            Err(OpenError::Damage(dmg)) => assert!(dmg.why.contains("chain"), "{dmg}"),
            other => panic!("expected damage, got {other:?}"),
        }
        let _ = fs::remove_dir_all(&d);
        let _ = fs::remove_dir_all(l2.path.parent().unwrap());
    }

    #[test]
    fn torn_tail_is_cut_and_damage_is_refused() {
        let store = [9u8; 16];
        // A last group cut part-way is a torn tail: the four whole groups before it stay.
        let d = tmpdir("torn");
        let (path, offs) = write_entries(&d, &store, 5);
        let full = fs::metadata(&path).unwrap().len();
        let f = OpenOptions::new().write(true).open(&path).unwrap();
        f.set_len(full - 3).unwrap();
        drop(f);
        let l = read(&d).unwrap().unwrap();
        assert_eq!(l.slots.len(), 4);
        let t = l.torn.clone().unwrap();
        assert_eq!(t.offset, offs[4]);
        cut_torn(&t).unwrap();
        let l = read(&d).unwrap().unwrap();
        assert!(l.torn.is_none());
        assert_eq!(l.slots.len(), 4);

        // A byte flipped in a group with a whole group after it is damage, named by offset.
        let d = tmpdir("damage");
        let (path, offs) = write_entries(&d, &store, 5);
        let mut data = fs::read(&path).unwrap();
        data[offs[2] as usize + 20] ^= 0xff;
        fs::write(&path, &data).unwrap();
        match read(&d) {
            Err(OpenError::Damage(dmg)) => assert_eq!(dmg.offset, offs[2]),
            other => panic!("expected damage, got {other:?}"),
        }

        // Garbage after the last whole group, with no whole group in it, is a torn tail.
        let d = tmpdir("garbage");
        let (path, _) = write_entries(&d, &store, 3);
        let mut f = OpenOptions::new().append(true).open(&path).unwrap();
        f.write_all(&[0xab; 100]).unwrap();
        drop(f);
        let l = read(&d).unwrap().unwrap();
        assert_eq!(l.slots.len(), 3);
        assert_eq!(l.torn.unwrap().bytes, 100);
        for n in ["torn", "damage", "garbage"] {
            let _ = fs::remove_dir_all(tmpdir(n));
        }
    }

    #[test]
    fn cut_back_drops_entries_and_the_chain_resumes() {
        let d = tmpdir("cutback");
        let store = [3u8; 16];
        let l = create(&d, &store).unwrap();
        let mut w = Writer::open(&l.path, l.end).unwrap();
        let mut chains = vec![chain_genesis(&store)];
        let mut g = new_group();
        for i in 0..3u64 {
            let ph = sha256(&[i as u8]);
            let c = chain_next(chains.last().unwrap(), i, 1, EntryKind::Normal, &ph);
            put_entry(&mut g, i, 1, EntryKind::Normal, &ph, &c, &[i as u8]);
            chains.push(c);
        }
        put_cut_back(&mut g, 1);
        let ph = sha256(b"new");
        let c = chain_next(&chains[1], 1, 2, EntryKind::Blank, &ph);
        put_entry(&mut g, 1, 2, EntryKind::Blank, &ph, &c, b"new");
        seal_group(&mut g);
        w.write_group(&g).unwrap();
        let l = read(&d).unwrap().unwrap();
        assert_eq!(l.last(), Some(LogId { index: 1, term: 2 }));
        let _ = fs::remove_dir_all(&d);
    }
}
