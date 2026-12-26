//! The log's files: groups, records, checksums, the chain, segments, the floor, history, the
//! torn-tail rule and `verify`. Owned by track S. Format 1 of FOUNDATION.md, "The log format":
//! segments that roll at 8 MiB, each starting with its header and a base record, groups, and the
//! entry, vote, commit, cut-back, floor and base records.
//!
//! The floor (slice S3) is a log id and its chain at or below which a snapshot covers the log.
//! It is written in a group and synced before any segment leaves the log folder, and every base
//! written after it names it. A log whose first segment starts above index 0 is read only when a
//! floor at or above the entry before that segment is found in it: segments that left without a
//! floor are damage. Segments that left go to `history/` inside the log folder, which only
//! `read_with_history` (for `verify` and the rebuild) reads, never a start.
//!
//! The head (slice S3b) is a small file, `head`, beside the segments: the store, the SEQ of the
//! first segment the log folder holds and of the last. It is written to `head.tmp`, synced,
//! renamed and the folder synced: after the first segment is made, after each roll's new segment
//! is made and before it takes a group, and after a cut's floor is synced and before any segment
//! moves. So the log folder must hold every segment from the head's first, or from below it (a
//! cut that stopped before its moves ended; those segments are below a synced floor), to the
//! head's last, or the one after it holding only its base (a roll that stopped before the head). A segment the head names that is absent is a loss, and
//! the read pass refuses it, the first or the last. A log folder with segments and no head is
//! damage, except a first segment that holds only its base: a create that stopped before it.
//!
//! All integers are little-endian.
//!
//! - Segment header, 48 bytes: `"NGLOG\0\0\0"`, format `u32` = 1, store id (16), SEQ `u64`,
//!   first index `u64`, CRC-32C of the 44 bytes before it.
//! - Group: `len u32 | crc u32 | records`; `len` counts the records' bytes, `crc` is CRC-32C over
//!   `len` and the records. One group is one write and one sync, and no record is written
//!   outside a group.
//! - Record: `len u32 | type u8 | body`; `len` counts the body, not the type byte.
//! - Base, the first record of every segment, in a group of its own written with the header:
//!   the log id before the segment's first entry, the chain there, the newest vote, the newest
//!   commit and the floor. A log id, vote or floor that does not exist is `u64::MAX` in each
//!   integer and zeros in its chain.
//!
//! The read pass streams each segment group by group and holds one group in memory at a time;
//! it keeps each entry's place, term, kind and chain, about 64 bytes an entry.
//!
//! No system call here needs `unsafe`: syncs and reads at an offset are in the standard library.
#![forbid(unsafe_code)]

use sha2::{Digest, Sha256};
use std::fmt;
use std::fs::{self, File, OpenOptions};
use std::io::{self, BufReader, Read, Write};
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
/// A log id and its chain at or below which a snapshot covers the log.
pub const REC_FLOOR: u8 = 5;
/// The first record of every segment.
pub const REC_BASE: u8 = 6;
/// A segment rolls once it holds this many bytes, between groups.
pub const SEGMENT_ROLL: u64 = 8 << 20;
/// A base record's body: prev (16), chain (32), vote (17), commit (16), floor (16 + 32).
pub const BASE_LEN: usize = 16 + 32 + 17 + 16 + 16 + 32;
/// A floor record's body: the log id (16) and the chain there (32).
pub const FLOOR_LEN: usize = 16 + 32;
/// The folder inside the log folder that segments move to once a snapshot covers them.
pub const HISTORY: &str = "history";
/// History is capped by size, oldest removed first.
pub const HISTORY_CAP: u64 = 1 << 30;
/// The ending of a file in the log folder that keeps the bytes of a torn tail that was cut.
pub const TORN: &str = ".torn";
/// How many of those files are kept, and how many bytes in all. The newest stays whatever its size,
/// which is at most a group's.
pub const TORN_FILES: usize = 8;
pub const TORN_CAP: u64 = 128 << 20;
/// The file in the log folder that names its first and last segments.
pub const HEAD: &str = "head";
/// The first word of the head, naming its format.
const HEAD_FORMAT: &str = "nextgen-head-1";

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

pub fn put_floor(out: &mut Vec<u8>, floor: LogId, chain: &Hash) {
    record_header(out, REC_FLOOR, FLOOR_LEN);
    put_u64(out, floor.index);
    put_u64(out, floor.term);
    out.extend_from_slice(chain);
}

/// A segment's base record.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Base {
    /// The log id before the segment's first entry; `None` when that entry is index 0.
    pub prev: Option<LogId>,
    /// The chain at `prev`, or the chain before index 0.
    pub chain: Hash,
    pub vote: Option<Vote>,
    pub commit: Option<LogId>,
    /// The newest floor synced before the segment was made, and its chain.
    pub floor: Option<(LogId, Hash)>,
}

fn put_log_id(out: &mut Vec<u8>, l: Option<LogId>) {
    let l = l.unwrap_or(LogId { index: NONE, term: NONE });
    put_u64(out, l.index);
    put_u64(out, l.term);
}

fn log_id_at(b: &[u8], at: usize) -> Option<LogId> {
    let (index, term) = (u64_at(b, at), u64_at(b, at + 8));
    if index == NONE && term == NONE { None } else { Some(LogId { index, term }) }
}

pub fn put_base(out: &mut Vec<u8>, b: &Base) {
    record_header(out, REC_BASE, BASE_LEN);
    put_log_id(out, b.prev);
    out.extend_from_slice(&b.chain);
    match &b.vote {
        Some(v) => {
            put_u64(out, v.term);
            put_u64(out, v.node);
            out.push(u8::from(v.committed));
        }
        None => {
            put_u64(out, NONE);
            put_u64(out, NONE);
            out.push(0);
        }
    }
    put_log_id(out, b.commit);
    match &b.floor {
        Some((l, c)) => {
            put_log_id(out, Some(*l));
            out.extend_from_slice(c);
        }
        None => {
            put_log_id(out, None);
            out.extend_from_slice(&[0u8; 32]);
        }
    }
}

fn read_base(b: &[u8]) -> Option<Base> {
    if b.len() != BASE_LEN {
        return None;
    }
    let mut chain = [0u8; 32];
    chain.copy_from_slice(&b[16..48]);
    let vote = match (u64_at(b, 48), u64_at(b, 56)) {
        (NONE, NONE) => None,
        (term, node) => Some(Vote { term, node, committed: b[64] != 0 }),
    };
    let mut fchain = [0u8; 32];
    fchain.copy_from_slice(&b[97..129]);
    Some(Base { prev: log_id_at(b, 0), chain, vote, commit: log_id_at(b, 65), floor: log_id_at(b, 81).map(|l| (l, fchain)) })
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

/// What the head says: the log folder holds the segments `first` to `last` of store `store`.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Head {
    pub store: StoreId,
    pub first: u64,
    pub last: u64,
}

fn hex(b: &[u8]) -> String {
    b.iter().map(|x| format!("{x:02x}")).collect()
}

fn unhex16(s: &str) -> Option<StoreId> {
    if s.len() != 32 {
        return None;
    }
    let mut out = [0u8; 16];
    for (i, o) in out.iter_mut().enumerate() {
        *o = u8::from_str_radix(s.get(2 * i..2 * i + 2)?, 16).ok()?;
    }
    Some(out)
}

/// Writes the head: to `head.tmp`, synced, renamed, and the folder synced.
pub fn write_head(dir: &Path, h: &Head) -> io::Result<()> {
    let body = format!("{HEAD_FORMAT} store={} first={} last={}", hex(&h.store), h.first, h.last);
    let line = format!("{body} crc={:08x}\n", crc32c::crc32c(body.as_bytes()));
    let tmp = dir.join(format!("{HEAD}.tmp"));
    let mut f = File::create(&tmp)?;
    f.write_all(line.as_bytes())?;
    f.sync_all()?;
    drop(f);
    fs::rename(&tmp, dir.join(HEAD))?;
    sync_dir(dir)
}

/// Reads the head; `None` when there is none. A head that does not parse or fails its checksum
/// is damage.
pub fn read_head(dir: &Path) -> Result<Option<Head>, OpenError> {
    let path = dir.join(HEAD);
    let text = match fs::read_to_string(&path) {
        Ok(t) => t,
        Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(None),
        Err(e) if e.kind() == io::ErrorKind::InvalidData => return Err(damage(&path, 0, "the head is not text").into()),
        Err(e) => return Err(e.into()),
    };
    let bad = |why: &str| -> OpenError { damage(&path, 0, format!("the head {why}")).into() };
    let line = text.strip_suffix('\n').ok_or_else(|| bad("does not end its line"))?;
    let (body, crc) = line.rsplit_once(" crc=").ok_or_else(|| bad("has no checksum"))?;
    if u32::from_str_radix(crc, 16).ok() != Some(crc32c::crc32c(body.as_bytes())) || crc.len() != 8 {
        return Err(bad("fails its checksum"));
    }
    let mut w = body.split(' ');
    if w.next() != Some(HEAD_FORMAT) {
        return Err(bad("is not of this format"));
    }
    let mut field = |name: &str| w.next().and_then(|kv| kv.strip_prefix(name)?.strip_prefix('=').map(str::to_string));
    let store = field("store").and_then(|v| unhex16(&v)).ok_or_else(|| bad("has no store"))?;
    let first = field("first").and_then(|v| v.parse::<u64>().ok()).ok_or_else(|| bad("has no first segment"))?;
    let last = field("last").and_then(|v| v.parse::<u64>().ok()).ok_or_else(|| bad("has no last segment"))?;
    if w.next().is_some() {
        return Err(bad("has words after its last"));
    }
    if first == 0 || first > last {
        return Err(bad(&format!("names segments {first} to {last}")));
    }
    Ok(Some(Head { store, first, last }))
}

/// The bytes of a segment that holds only its header and its base group.
const BASE_ONLY: u64 = (HEADER_LEN + GROUP_HEADER_LEN + RECORD_HEADER_LEN + BASE_LEN) as u64;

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

/// One entry as the read pass found it: which segment holds it, where its payload lies, and its
/// chain.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Slot {
    pub term: u64,
    pub kind: EntryKind,
    pub chain: Hash,
    /// The segment's SEQ.
    pub seg: u64,
    /// The payload's offset in the segment file.
    pub off: u64,
    pub len: u32,
}

/// One segment as the read pass found it.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Segment {
    pub seq: u64,
    pub path: PathBuf,
    /// The index of its first entry, from its header.
    pub first: u64,
    /// Where its last whole group ends: its length once a torn tail is cut.
    pub end: u64,
}

/// What the read pass found in a log folder. Nothing was written to find it.
#[derive(Debug)]
pub struct Loaded {
    pub dir: PathBuf,
    pub store: StoreId,
    /// Every segment, in order; the last is the one written to.
    pub segments: Vec<Segment>,
    pub torn: Option<Torn>,
    /// The log id before `first`, and the chain there.
    pub before: Option<LogId>,
    pub before_chain: Hash,
    /// The index of the first slot.
    pub first: u64,
    /// The entries, contiguous from `first`, after every cut-back.
    pub slots: Vec<Slot>,
    pub vote: Option<Vote>,
    pub commit: Option<LogId>,
    /// The newest floor and its chain.
    pub floor: Option<(LogId, Hash)>,
    /// How many of `segments`, from the front, were read from `history/`.
    pub history: u64,
    /// The head as read; `None` only for a create that stopped before it.
    pub head: Option<Head>,
    pub groups: u64,
    pub records: u64,
    /// Bytes read, the torn tail's included.
    pub bytes: u64,
    /// Segments of the log folder before a reset (slice S4): a snapshot installed past the
    /// log's end starts the log again in a new segment, and those before it are moved to
    /// `history/` once the start has accepted the store. Read but not part of the log.
    pub dropped: Vec<PathBuf>,
}

impl Loaded {
    /// The log id of the last entry.
    pub fn last(&self) -> Option<LogId> {
        let n = self.slots.len() as u64;
        self.slots.last().map(|s| LogId { index: self.first + n - 1, term: s.term })
    }

    /// The index after the last entry.
    pub fn end(&self) -> u64 {
        self.first + self.slots.len() as u64
    }

    /// The chain at the last entry, or before the first when there is none.
    pub fn last_chain(&self) -> Hash {
        self.slots.last().map(|s| s.chain).unwrap_or(self.before_chain)
    }

    /// The segment written to.
    pub fn tail(&self) -> Option<&Segment> {
        self.segments.last()
    }

    /// The term and chain at `index`, when the log holds it or it is the entry before the first.
    pub fn chain_at(&self, index: u64) -> Option<(u64, Hash)> {
        if let Some(b) = self.before
            && b.index == index
        {
            return Some((b.term, self.before_chain));
        }
        index.checked_sub(self.first).and_then(|i| self.slots.get(i as usize)).map(|s| (s.term, s.chain))
    }
}

/// Whether a whole, valid group starts at `at` of `data`; its records' length if so.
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

/// One record as read: its type and body.
pub struct RecordRef<'a> {
    pub typ: u8,
    pub body: &'a [u8],
    /// The body's offset in the file.
    pub off: u64,
}

/// Splits a group's records; `goff` is the group's offset in the file.
fn split_records<'a>(path: &Path, goff: u64, b: &'a [u8]) -> Result<Vec<RecordRef<'a>>, Damage> {
    let mut out = Vec::new();
    let mut at = 0usize;
    while at < b.len() {
        let here = goff + (GROUP_HEADER_LEN + at) as u64;
        if b.len() - at < RECORD_HEADER_LEN {
            return Err(damage(path, here, "a record header runs past its group"));
        }
        let len = u32::from_le_bytes([b[at], b[at + 1], b[at + 2], b[at + 3]]) as usize;
        let typ = b[at + 4];
        let start = at + RECORD_HEADER_LEN;
        if b.len() - start < len {
            return Err(damage(path, here, "a record runs past its group"));
        }
        out.push(RecordRef { typ, body: &b[start..start + len], off: goff + (GROUP_HEADER_LEN + start) as u64 });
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

/// The segments in a log folder, in order. A name that is not 20 digits and `.seg` is not a
/// segment (a `.tmp` left by a roll that did not finish is ignored).
pub fn list_segments(dir: &Path) -> io::Result<Vec<(u64, PathBuf)>> {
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

impl From<Damage> for OpenError {
    fn from(d: Damage) -> OpenError {
        OpenError::Damage(d)
    }
}

impl From<io::Error> for OpenError {
    fn from(e: io::Error) -> OpenError {
        OpenError::Io(e)
    }
}

/// Fills `buf` from `r` as far as it can; returns how many bytes it read.
fn read_full(r: &mut impl Read, buf: &mut [u8]) -> io::Result<usize> {
    let mut n = 0;
    while n < buf.len() {
        match r.read(&mut buf[n..]) {
            Ok(0) => break,
            Ok(k) => n += k,
            Err(e) if e.kind() == io::ErrorKind::Interrupted => {}
            Err(e) => return Err(e),
        }
    }
    Ok(n)
}

/// The read pass: reads every segment of the log folder without writing, group by group, and
/// checks the headers, the order of the segments, every group's checksum, every record, every
/// payload hash, every base record and the chain; applies cut-backs; and finds a torn tail. A
/// group that fails its checksum or runs past the end of its file is a torn tail when it is in
/// the last segment and no whole group follows it, searched byte by byte to the end; anywhere
/// else it is damage. `None` when the folder holds no segment.
pub fn read(dir: &Path) -> Result<Option<Loaded>, OpenError> {
    read_segments(dir, list_segments(dir)?, 0)
}

/// The read pass over `history/` and the log folder together, as one log: for `verify` and the
/// rebuild, never for a start. Writes nothing.
pub fn read_with_history(dir: &Path) -> Result<Option<Loaded>, OpenError> {
    let mut segs = list_segments(&dir.join(HISTORY))?;
    let history = segs.len() as u64;
    segs.extend(list_segments(dir)?);
    read_segments(dir, segs, history)
}

fn read_segments(dir: &Path, segs: Vec<(u64, PathBuf)>, history: u64) -> Result<Option<Loaded>, OpenError> {
    let head = read_head(dir)?;
    let live = &segs[history as usize..];
    if live.is_empty() {
        if let Some(h) = head {
            return Err(damage(&dir.join(HEAD), 0, format!("the head names segments {} to {} and the log folder holds none", h.first, h.last)).into());
        }
        if segs.is_empty() {
            return Ok(None);
        }
    }
    for w in segs.windows(2) {
        if w[1].0 != w[0].0 + 1 {
            return Err(damage(&w[1].1, 0, format!("segment {} is missing before it", segment_name(w[0].0 + 1))).into());
        }
    }
    // The segments the head names must be there: from its first, or from below it, to its last.
    if let (Some(h), Some((lo, lo_path)), Some((hi, _))) = (head, live.first(), live.last()) {
        if *lo > h.first {
            return Err(damage(
                lo_path,
                0,
                format!("the head names segment {} as the log's first and the log folder starts at segment {lo}: segments at its start are missing", h.first),
            )
            .into());
        }
        if *hi < h.last {
            return Err(damage(
                &dir.join(segment_name(h.last)),
                0,
                format!("segment {} is named by the head as the log's last and is absent: the log folder ends at segment {hi}", h.last),
            )
            .into());
        }
        if *hi > h.last + 1 {
            return Err(damage(&dir.join(HEAD), 0, format!("the head names segment {} as the last and the log folder holds segment {hi}", h.last)).into());
        }
    }
    let mut l = Loaded {
        dir: dir.to_path_buf(),
        store: [0u8; 16],
        segments: Vec::with_capacity(segs.len()),
        torn: None,
        before: None,
        before_chain: [0u8; 32],
        first: 0,
        slots: Vec::new(),
        vote: None,
        commit: None,
        floor: None,
        history,
        head,
        groups: 0,
        records: 0,
        bytes: 0,
        dropped: Vec::new(),
    };
    let mut buf: Vec<u8> = Vec::new();
    let n = segs.len();
    for (i, (seq, path)) in segs.iter().enumerate() {
        read_segment(&mut l, *seq, path, i == 0, i + 1 == n, &mut buf)?;
    }
    if !l.dropped.is_empty() {
        let hist = dir.join(HISTORY);
        l.history = l.segments.iter().filter(|s| s.path.starts_with(&hist)).count() as u64;
    }
    match head {
        Some(h) => {
            if h.store != l.store {
                return Err(damage(&dir.join(HEAD), 0, format!("the head names store {}, the log is store {}", hex(&h.store), hex(&l.store))).into());
            }
            // A last segment after the head's is a roll that stopped before the head: it holds
            // only its base.
            if let Some(t) = l.segments.last()
                && t.seq > h.last
                && (t.end != BASE_ONLY || l.torn.is_some())
            {
                return Err(damage(&t.path, BASE_ONLY, format!("segment {} is after the head's last, {}, and holds more than its base", t.seq, h.last)).into());
            }
        }
        None => {
            let fresh = history == 0 && segs.len() == 1 && segs[0].0 == 1 && l.records == 1 && l.torn.is_none();
            if !fresh {
                return Err(damage(&dir.join(HEAD), 0, "the log folder has segments and no head: which segments it should hold is not known").into());
            }
        }
    }
    // Segments leave the log only below a floor synced before they left.
    if let Some(b) = l.before
        && l.floor.is_none_or(|(f, _)| f.index < b.index)
    {
        let (_, first_path) = &segs[0];
        return Err(damage(
            first_path,
            HEADER_LEN as u64,
            format!(
                "the log starts after entry {} and its newest floor is {}: segments before it are missing",
                b.index,
                l.floor.map(|(f, _)| f.index.to_string()).unwrap_or_else(|| "none".into())
            ),
        )
        .into());
    }
    Ok(Some(l))
}

fn read_segment(l: &mut Loaded, seq: u64, path: &Path, first_seg: bool, last_seg: bool, buf: &mut Vec<u8>) -> Result<(), OpenError> {
    let file = File::open(path)?;
    let size = file.metadata()?.len();
    let mut r = BufReader::with_capacity(1 << 20, &file);
    let mut head = [0u8; HEADER_LEN];
    let got = read_full(&mut r, &mut head)?;
    let (store, hseq, first_index) = read_header(path, &head[..got])?;
    if hseq != seq {
        return Err(damage(path, 28, format!("the header names segment {hseq}")).into());
    }
    if first_seg {
        l.store = store;
    } else {
        if store != l.store {
            return Err(damage(path, 12, "a segment of another store").into());
        }
        if first_index > l.end() && is_reset(&file, path, first_index)? {
            // A reset (slice S4): the log starts again here, and what came before is dropped.
            restart(l);
            return read_segment(l, seq, path, true, last_seg, buf);
        }
        if first_index != l.end() {
            return Err(damage(path, 36, format!("the header's first index is {first_index}, the log ends before {}", l.end())).into());
        }
    }
    let mut at = HEADER_LEN as u64;
    let mut seen_base = false;
    loop {
        let mut gh = [0u8; GROUP_HEADER_LEN];
        let got = read_full(&mut r, &mut gh)?;
        if got == 0 {
            break;
        }
        let len = u32::from_le_bytes([gh[0], gh[1], gh[2], gh[3]]) as usize;
        let whole = got == GROUP_HEADER_LEN && (RECORD_HEADER_LEN..=GROUP_MAX).contains(&len) && {
            buf.resize(len, 0);
            read_full(&mut r, buf)? == len
                && crc32c::crc32c_append(crc32c::crc32c(&gh[0..4]), buf) == u32::from_le_bytes([gh[4], gh[5], gh[6], gh[7]])
        };
        if !whole {
            return bad_group(l, &file, path, seq, first_index, at, size, last_seg);
        }
        for rec in split_records(path, at, buf)? {
            if !seen_base {
                if rec.typ != REC_BASE {
                    return Err(damage(path, rec.off, "the segment's first record is not its base").into());
                }
                seen_base = true;
                apply_base(l, path, &rec, first_seg, first_index)?;
            } else {
                apply_record(l, path, seq, &rec)?;
            }
            l.records += 1;
        }
        l.groups += 1;
        at += (GROUP_HEADER_LEN + len) as u64;
    }
    if !seen_base {
        return Err(damage(path, HEADER_LEN as u64, "a segment with no base record").into());
    }
    l.bytes += at;
    l.segments.push(Segment { seq, path: path.to_path_buf(), first: first_index, end: at });
    Ok(())
}

/// Whether the segment in `file` starts the log again (slice S4): its base group is whole and
/// its base names the entry before `first_index` with a floor there whose chain is the base's.
/// Such a segment is made only by the install of a snapshot past the log's end, after the
/// snapshot file is whole and before the head names it. Reads the base group only.
fn is_reset(file: &File, path: &Path, first_index: u64) -> Result<bool, OpenError> {
    let size = file.metadata()?.len();
    let want = (HEADER_LEN + GROUP_HEADER_LEN + 4096) as u64;
    let mut data = vec![0u8; size.min(want) as usize];
    file.read_exact_at(&mut data, 0)?;
    let Some(len) = group_at(&data, HEADER_LEN) else {
        return Ok(false);
    };
    let recs = split_records(path, HEADER_LEN as u64, &data[HEADER_LEN + GROUP_HEADER_LEN..HEADER_LEN + GROUP_HEADER_LEN + len])?;
    let Some(r) = recs.first().filter(|r| r.typ == REC_BASE) else {
        return Ok(false);
    };
    let Some(b) = read_base(r.body) else {
        return Ok(false);
    };
    Ok(match (b.prev, b.floor) {
        (Some(p), Some((f, fc))) => p.index + 1 == first_index && f == p && fc == b.chain,
        (Some(_), None) | (None, Some(_)) | (None, None) => false,
    })
}

/// Drops what the read pass has read so far: a reset starts the log again.
fn restart(l: &mut Loaded) {
    l.dropped.extend(l.segments.drain(..).map(|s| s.path));
    l.slots.clear();
    l.before = None;
    l.before_chain = [0u8; 32];
    l.first = 0;
    l.vote = None;
    l.commit = None;
    l.floor = None;
}

/// A group at `at` of segment `seq` that failed its checksum or ran past the end of the file.
#[allow(clippy::too_many_arguments)]
fn bad_group(l: &mut Loaded, file: &File, path: &Path, seq: u64, first_index: u64, at: u64, size: u64, last_seg: bool) -> Result<(), OpenError> {
    if !last_seg {
        return Err(damage(path, at, "a bad group in a segment that is not the last").into());
    }
    if at == HEADER_LEN as u64 {
        // The base group is written with the header before the segment is renamed into place.
        return Err(damage(path, at, "the segment's base group is not whole").into());
    }
    // The rest of the last segment, searched byte by byte for a whole group.
    let mut rest = vec![0u8; (size - at) as usize];
    file.read_exact_at(&mut rest, at)?;
    if let Some(next) = (1..rest.len()).find(|&i| group_at(&rest, i).is_some()) {
        return Err(damage(path, at, format!("a bad group with a whole group after it at offset {}", at + next as u64)).into());
    }
    l.torn = Some(Torn { segment: path.to_path_buf(), offset: at, bytes: size - at });
    l.bytes += size;
    l.segments.push(Segment { seq, path: path.to_path_buf(), first: first_index, end: at });
    Ok(())
}

fn apply_base(l: &mut Loaded, path: &Path, r: &RecordRef<'_>, first_seg: bool, first_index: u64) -> Result<(), Damage> {
    let b = read_base(r.body).ok_or_else(|| damage(path, r.off, "a base record of the wrong length"))?;
    let expect_first = b.prev.map(|p| p.index + 1).unwrap_or(0);
    if expect_first != first_index {
        return Err(damage(path, r.off, format!("the base's entry before is {:?}, the header's first index is {first_index}", b.prev)));
    }
    if first_seg {
        // A log that starts above index 0 is read only with a floor at or above the entry
        // before it, tested once every segment is read. Its chain there is taken from the base.
        if b.prev.is_none() && b.chain != chain_genesis(&l.store) {
            return Err(damage(path, r.off, "the base's chain is not the store's first"));
        }
        l.before = b.prev;
        l.before_chain = b.chain;
        l.first = expect_first;
        l.vote = b.vote;
        l.commit = b.commit;
        l.floor = b.floor;
        return Ok(());
    }
    if b.floor != l.floor {
        return Err(damage(path, r.off, "the base's floor is not the newest floor before it"));
    }
    if b.prev != l.last() || b.chain != l.last_chain() {
        return Err(damage(path, r.off, format!("the base names entry {:?} and its chain, which are not where the log before it ends ({:?})", b.prev, l.last())));
    }
    if b.vote != l.vote {
        return Err(damage(path, r.off, "the base's vote is not the newest vote before it"));
    }
    if b.commit.map(|c| c.index) > l.commit.map(|c| c.index) {
        l.commit = b.commit;
    }
    Ok(())
}

fn apply_record(l: &mut Loaded, path: &Path, seq: u64, r: &RecordRef<'_>) -> Result<(), Damage> {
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
            let end = l.end();
            if index != end {
                return Err(damage(path, at, format!("entry {index} where the log ends before {end} and no cut-back moved it")));
            }
            if sha256(payload) != ph {
                return Err(damage(path, at, format!("entry {index}: the payload hash does not match")));
            }
            if chain_next(&l.last_chain(), index, term, kind, &ph) != chain {
                return Err(damage(path, at, format!("entry {index}: the chain does not follow")));
            }
            l.slots.push(Slot { term, kind, chain, seg: seq, off: at + ENTRY_FIXED as u64, len: payload.len() as u32 });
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
            l.commit = log_id_at(b, 0);
        }
        REC_CUT_BACK => {
            if b.len() != 8 {
                return Err(damage(path, at, "a cut-back record of the wrong length"));
            }
            let index = u64_at(b, 0);
            let end = l.end();
            if index < l.first || index > end {
                return Err(damage(path, at, format!("a cut-back to {index} outside the log, which holds {} to {end}", l.first)));
            }
            if let Some((f, _)) = l.floor
                && index <= f.index
            {
                return Err(damage(path, at, format!("a cut-back to {index}, at or below the floor {}", f.index)));
            }
            l.slots.truncate((index - l.first) as usize);
        }
        REC_FLOOR => {
            if b.len() != FLOOR_LEN {
                return Err(damage(path, at, "a floor record of the wrong length"));
            }
            let floor = LogId { index: u64_at(b, 0), term: u64_at(b, 8) };
            let mut chain = [0u8; 32];
            chain.copy_from_slice(&b[16..48]);
            if let Some((f, _)) = l.floor
                && floor.index < f.index
            {
                return Err(damage(path, at, format!("a floor at {} below the floor before it at {}", floor.index, f.index)));
            }
            if floor.index >= l.end() {
                return Err(damage(path, at, format!("a floor at {}, past the log's last entry", floor.index)));
            }
            // A floor the log still holds, or the entry before it, must be the log's own.
            if let Some((term, c)) = l.chain_at(floor.index)
                && (term != floor.term || c != chain)
            {
                return Err(damage(path, at, format!("the floor at {} is not the log's entry there", floor.index)));
            }
            l.floor = Some((floor, chain));
        }
        REC_BASE => return Err(damage(path, at, "a base record that is not the first record of its segment")),
        t => return Err(damage(path, at, format!("unknown record type {t}"))),
    }
    Ok(())
}

/// Makes segment `seq` in `dir`: the header and the base group are written to a temporary file,
/// synced, renamed into place, and the folder synced. A roll that stops part-way leaves a
/// `.tmp` the read pass ignores, or a whole segment.
pub fn create_segment(dir: &Path, store: &StoreId, seq: u64, base: &Base) -> io::Result<Segment> {
    let first = base.prev.map(|p| p.index + 1).unwrap_or(0);
    let name = segment_name(seq);
    let tmp = dir.join(format!("{name}.tmp"));
    let path = dir.join(&name);
    let mut g = new_group();
    put_base(&mut g, base);
    seal_group(&mut g);
    let mut bytes = header_bytes(store, seq, first).to_vec();
    bytes.extend_from_slice(&g);
    let mut f = File::create(&tmp)?;
    f.write_all(&bytes)?;
    f.sync_all()?;
    drop(f);
    fs::rename(&tmp, &path)?;
    sync_dir(dir)?;
    Ok(Segment { seq, path, first, end: bytes.len() as u64 })
}

fn parent_of(d: &Path) -> PathBuf {
    match d.parent() {
        Some(p) if !p.as_os_str().is_empty() => p.to_path_buf(),
        _ => PathBuf::from("."),
    }
}

/// Makes a new log folder with its first segment and its head. Every folder it makes has its
/// entry in its parent synced, the member folder's included.
pub fn create(dir: &Path, store: &StoreId) -> io::Result<Loaded> {
    let mut made = Vec::new();
    let mut at = Some(dir);
    while let Some(d) = at {
        if d.as_os_str().is_empty() || d.exists() {
            break;
        }
        made.push(d.to_path_buf());
        at = d.parent();
    }
    fs::create_dir_all(dir)?;
    let base = Base { prev: None, chain: chain_genesis(store), vote: None, commit: None, floor: None };
    let seg = create_segment(dir, store, 1, &base)?;
    let head = Head { store: *store, first: 1, last: 1 };
    write_head(dir, &head)?;
    sync_dir(&parent_of(dir))?;
    // From the deepest up: each folder made is synced into its parent.
    for d in &made {
        sync_dir(&parent_of(d))?;
    }
    let bytes = seg.end;
    Ok(Loaded {
        dir: dir.to_path_buf(),
        store: *store,
        segments: vec![seg],
        torn: None,
        before: None,
        before_chain: base.chain,
        first: 0,
        slots: Vec::new(),
        vote: None,
        commit: None,
        floor: None,
        history: 0,
        head: Some(head),
        groups: 1,
        records: 1,
        bytes,
        dropped: Vec::new(),
    })
}

/// Moves a segment the floor covers to `history/`: the rename, then both folders synced. The
/// caller has synced the floor record that covers it.
pub fn move_to_history(dir: &Path, seg: &Path) -> io::Result<PathBuf> {
    let hist = dir.join(HISTORY);
    if !hist.exists() {
        fs::create_dir(&hist)?;
        sync_dir(dir)?;
    }
    let name = seg.file_name().ok_or_else(|| io::Error::other(format!("{} has no file name", seg.display())))?;
    let to = hist.join(name);
    fs::rename(seg, &to)?;
    sync_dir(&hist)?;
    sync_dir(dir)?;
    Ok(to)
}

/// Removes the oldest segments of `history/` until it holds at most `cap` bytes. Returns how
/// many it removed.
pub fn prune_history(dir: &Path, cap: u64) -> io::Result<u64> {
    let hist = dir.join(HISTORY);
    let segs = list_segments(&hist)?;
    let mut sizes = Vec::with_capacity(segs.len());
    for (_, p) in &segs {
        sizes.push(fs::metadata(p)?.len());
    }
    let mut total: u64 = sizes.iter().sum();
    let mut n = 0;
    for ((_, p), size) in segs.iter().zip(sizes) {
        if total <= cap {
            break;
        }
        fs::remove_file(p)?;
        total -= size;
        n += 1;
    }
    if n > 0 {
        sync_dir(&hist)?;
    }
    Ok(n)
}

/// Copies a torn tail, before it is cut, into a file of its own in the log folder, synced, and gives
/// the file's name: its segment, its offset there and its checksum, so the same bytes are kept once.
/// No read pass takes it for a part of the log, and nothing reads it but a person. One that is not
/// written whole is removed.
pub fn keep_torn(dir: &Path, t: &Torn) -> io::Result<String> {
    let mut bytes = vec![0u8; t.bytes as usize];
    File::open(&t.segment)?.read_exact_at(&mut bytes, t.offset)?;
    let segment = t.segment.file_stem().map(|s| s.to_string_lossy().into_owned()).unwrap_or_default();
    let name = format!("{segment}-{:010}-{:08x}{TORN}", t.offset, crc32c::crc32c(&bytes));
    let path = dir.join(&name);
    let write = || {
        let mut f = File::create(&path)?;
        f.write_all(&bytes)?;
        f.sync_all()?;
        sync_dir(dir)
    };
    write().inspect_err(|_| drop(fs::remove_file(&path)))?;
    Ok(name)
}

/// Removes the oldest of the kept torn tails until the folder holds at most [`TORN_FILES`] and
/// [`TORN_CAP`] bytes of them. `newest` stays.
pub fn prune_torn(dir: &Path, newest: &str) -> io::Result<()> {
    let mut kept = Vec::new();
    for e in fs::read_dir(dir)? {
        let e = e?;
        let name = e.file_name().to_string_lossy().into_owned();
        if name.ends_with(TORN) && name != newest {
            kept.push((name, e.metadata()?.len()));
        }
    }
    // By segment and offset, which is the order they were cut in.
    kept.sort();
    let mut total = kept.iter().map(|(_, n)| n).sum::<u64>() + fs::metadata(dir.join(newest))?.len();
    let mut n = kept.len() + 1;
    for (name, bytes) in kept {
        if n <= TORN_FILES && total <= TORN_CAP {
            break;
        }
        fs::remove_file(dir.join(name))?;
        (n, total) = (n - 1, total - bytes);
    }
    Ok(())
}

/// Cuts a torn tail the read pass found, and syncs.
pub fn cut_torn(t: &Torn) -> io::Result<()> {
    let f = OpenOptions::new().write(true).open(&t.segment)?;
    f.set_len(t.offset)?;
    f.sync_all()
}

/// Removes what a roll or a head write that did not finish left: `.seg.tmp` files and
/// `head.tmp`. Run only after the read pass has accepted the log.
pub fn remove_leftovers(dir: &Path) -> io::Result<u64> {
    let mut n = 0;
    for e in fs::read_dir(dir)? {
        let e = e?;
        let name = e.file_name().to_string_lossy().into_owned();
        if name.ends_with(".seg.tmp") || name == format!("{HEAD}.tmp") {
            fs::remove_file(e.path())?;
            n += 1;
        }
    }
    if n > 0 {
        sync_dir(dir)?;
    }
    Ok(n)
}

/// Appends sealed groups to a segment: one write and one data sync a group.
pub struct Writer {
    file: File,
    len: u64,
    pub seq: u64,
    pub groups: u64,
}

impl Writer {
    /// Opens a segment for appending. `end` is where its last whole group ends.
    pub fn open(seg: &Segment) -> io::Result<Writer> {
        let file = OpenOptions::new().write(true).open(&seg.path)?;
        let len = file.metadata()?.len();
        if len != seg.end {
            return Err(io::Error::other(format!("{} is {len} bytes, the log ends at {}: cut its tail first", seg.path.display(), seg.end)));
        }
        Ok(Writer { file, len, seq: seg.seq, groups: 0 })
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
    pub segments: u64,
    pub groups: u64,
    pub records: u64,
    pub bytes: u64,
    pub first: u64,
    pub last: Option<LogId>,
    pub commit: Option<LogId>,
    pub vote: Option<Vote>,
    pub torn: Option<Torn>,
    pub floor: Option<LogId>,
    /// Segments read from `history/`.
    pub history: u64,
    /// The head's first and last segments.
    pub head: Option<(u64, u64)>,
}

/// Verifies a log folder with its history: the read pass over both, reporting what it found.
/// Writes nothing.
pub fn verify(dir: &Path) -> Result<Option<Summary>, OpenError> {
    Ok(read_with_history(dir)?.map(|l| Summary {
        store: l.store,
        segments: l.segments.len() as u64,
        groups: l.groups,
        records: l.records,
        bytes: l.bytes,
        first: l.first,
        last: l.last(),
        commit: l.commit,
        vote: l.vote,
        torn: l.torn.clone(),
        floor: l.floor.map(|(f, _)| f),
        history: l.history,
        head: l.head.map(|h| (h.first, h.last)),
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

    /// A log being written by a test: the writer, the chain, and each group's offset.
    struct T {
        dir: PathBuf,
        store: StoreId,
        w: Writer,
        prev: Hash,
        next: u64,
        offs: Vec<(u64, u64)>,
        /// The first segment the head names.
        first_seg: u64,
        /// The newest floor written, for the next base.
        floor: Option<(LogId, Hash)>,
    }

    impl T {
        fn new(dir: &Path, store: StoreId) -> T {
            let l = create(dir, &store).unwrap();
            let w = Writer::open(&l.segments[0]).unwrap();
            T { dir: dir.to_path_buf(), store, w, prev: chain_genesis(&store), next: 0, offs: Vec::new(), first_seg: 1, floor: None }
        }

        /// Writes `n` entries, one group each.
        fn entries(&mut self, n: u64) {
            for _ in 0..n {
                let i = self.next;
                let payload = format!("payload {i}").into_bytes();
                let ph = sha256(&payload);
                let c = chain_next(&self.prev, i, 1, EntryKind::Normal, &ph);
                let mut g = new_group();
                put_entry(&mut g, i, 1, EntryKind::Normal, &ph, &c, &payload);
                put_commit(&mut g, Some(LogId { index: i, term: 1 }));
                seal_group(&mut g);
                self.offs.push((self.w.seq, self.w.write_group(&g).unwrap()));
                self.prev = c;
                self.next += 1;
            }
        }

        /// Rolls to the next segment.
        fn roll(&mut self) {
            let base = Base {
                prev: self.next.checked_sub(1).map(|i| LogId { index: i, term: 1 }),
                chain: self.prev,
                vote: None,
                commit: self.next.checked_sub(1).map(|i| LogId { index: i, term: 1 }),
                floor: self.floor,
            };
            let seg = create_segment(&self.dir, &self.store, self.w.seq + 1, &base).unwrap();
            self.head(self.first_seg, seg.seq);
            self.w = Writer::open(&seg).unwrap();
        }

        /// Writes the head, as a roll or a cut does.
        fn head(&mut self, first: u64, last: u64) {
            self.first_seg = first;
            write_head(&self.dir, &Head { store: self.store, first, last }).unwrap();
        }

        fn path(&self, seq: u64) -> PathBuf {
            self.dir.join(segment_name(seq))
        }
    }

    fn expect_damage(dir: &Path) -> Damage {
        match read(dir) {
            Err(OpenError::Damage(d)) => d,
            other => panic!("expected damage, got {other:?}"),
        }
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
    fn base_round_trips() {
        let b = Base {
            prev: Some(LogId { index: 9, term: 2 }),
            chain: [4; 32],
            vote: Some(Vote { term: 2, node: 1, committed: true }),
            commit: None,
            floor: None,
        };
        let mut out = Vec::new();
        put_base(&mut out, &b);
        assert_eq!(out.len(), RECORD_HEADER_LEN + BASE_LEN);
        assert_eq!(read_base(&out[RECORD_HEADER_LEN..]), Some(b));
    }

    #[test]
    fn chain_is_checked_on_read() {
        let d = tmpdir("chain");
        let mut t = T::new(&d, [7u8; 16]);
        t.entries(5);
        let l = read(&d).unwrap().unwrap();
        assert_eq!(l.slots.len(), 5);
        assert_eq!(l.last(), Some(LogId { index: 4, term: 1 }));
        assert_eq!(l.commit, Some(LogId { index: 4, term: 1 }));
        // A group whose checksum is right but whose chain is wrong is damage, not a torn tail.
        let d2 = tmpdir("chain2");
        let mut t2 = T::new(&d2, [7u8; 16]);
        let payload = b"x".to_vec();
        let ph = sha256(&payload);
        let wrong = chain_next(&[0u8; 32], 0, 1, EntryKind::Normal, &ph);
        let mut g = new_group();
        put_entry(&mut g, 0, 1, EntryKind::Normal, &ph, &wrong, &payload);
        seal_group(&mut g);
        t2.w.write_group(&g).unwrap();
        assert!(expect_damage(&d2).why.contains("chain"));
        let _ = fs::remove_dir_all(&d);
        let _ = fs::remove_dir_all(&d2);
    }

    #[test]
    fn torn_tail_is_cut_and_damage_is_refused() {
        let store = [9u8; 16];
        // A last group cut part-way is a torn tail: the four whole groups before it stay.
        let d = tmpdir("torn");
        let mut t = T::new(&d, store);
        t.entries(5);
        let path = t.path(1);
        let full = fs::metadata(&path).unwrap().len();
        OpenOptions::new().write(true).open(&path).unwrap().set_len(full - 3).unwrap();
        let l = read(&d).unwrap().unwrap();
        assert_eq!(l.slots.len(), 4);
        let torn = l.torn.clone().unwrap();
        assert_eq!(torn.offset, t.offs[4].1);
        assert_eq!(l.tail().unwrap().end, t.offs[4].1);
        cut_torn(&torn).unwrap();
        let l = read(&d).unwrap().unwrap();
        assert!(l.torn.is_none());
        assert_eq!(l.slots.len(), 4);

        // A byte flipped in a group with a whole group after it is damage, named by offset.
        let d = tmpdir("damage");
        let mut t = T::new(&d, store);
        t.entries(5);
        let path = t.path(1);
        let mut data = fs::read(&path).unwrap();
        data[t.offs[2].1 as usize + 20] ^= 0xff;
        fs::write(&path, &data).unwrap();
        assert_eq!(expect_damage(&d).offset, t.offs[2].1);

        // Garbage after the last whole group, with no whole group in it, is a torn tail.
        let d = tmpdir("garbage");
        let mut t = T::new(&d, store);
        t.entries(3);
        let mut f = OpenOptions::new().append(true).open(t.path(1)).unwrap();
        f.write_all(&[0xab; 100]).unwrap();
        drop(f);
        let l = read(&d).unwrap().unwrap();
        assert_eq!(l.slots.len(), 3);
        assert_eq!(l.torn.unwrap().bytes, 100);
        for n in ["torn", "damage", "garbage"] {
            let _ = fs::remove_dir_all(tmpdir(n));
        }
    }

    /// What is cut is kept, once, in a file that is no part of the log, and the newest few stay.
    #[test]
    fn a_torn_tail_is_kept_beside_the_log() {
        let d = tmpdir("kept");
        let mut t = T::new(&d, [9u8; 16]);
        t.entries(2);
        for n in 0..=TORN_FILES as u8 {
            OpenOptions::new().append(true).open(t.path(1)).unwrap().write_all(&[n; 100]).unwrap();
            let torn = read(&d).unwrap().unwrap().torn.unwrap();
            let name = keep_torn(&d, &torn).unwrap();
            // Again, as when the start before stopped ahead of the cut.
            assert_eq!(keep_torn(&d, &torn).unwrap(), name);
            prune_torn(&d, &name).unwrap();
            cut_torn(&torn).unwrap();
            assert_eq!(fs::read(d.join(&name)).unwrap(), [n; 100]);
        }
        assert_eq!(remove_leftovers(&d).unwrap(), 0);
        let kept = fs::read_dir(&d).unwrap().filter(|e| e.as_ref().unwrap().file_name().to_string_lossy().ends_with(TORN)).count();
        assert_eq!(kept, TORN_FILES);
        let l = read(&d).unwrap().unwrap();
        assert_eq!((l.slots.len(), l.torn), (2, None));
        let _ = fs::remove_dir_all(&d);
    }

    #[test]
    fn segments_roll_and_the_chain_runs_across() {
        let store = [5u8; 16];
        let d = tmpdir("roll");
        let mut t = T::new(&d, store);
        t.entries(3);
        t.roll();
        t.entries(2);
        t.roll();
        t.entries(2);
        let l = read(&d).unwrap().unwrap();
        assert_eq!(l.segments.len(), 3);
        assert_eq!(l.segments.iter().map(|s| s.first).collect::<Vec<_>>(), vec![0, 3, 5]);
        assert_eq!(l.last(), Some(LogId { index: 6, term: 1 }));
        assert_eq!(l.slots[4].seg, 2);

        // A torn tail in a segment that is not the last is damage.
        let p2 = t.path(2);
        let len2 = fs::metadata(&p2).unwrap().len();
        let keep = fs::read(&p2).unwrap();
        OpenOptions::new().write(true).open(&p2).unwrap().set_len(len2 - 2).unwrap();
        let dmg = expect_damage(&d);
        assert_eq!(dmg.segment, segment_name(2));
        fs::write(&p2, &keep).unwrap();

        // A missing middle segment is damage; so is a missing first one.
        fs::rename(&p2, d.join("aside")).unwrap();
        assert!(expect_damage(&d).why.contains("missing"));
        fs::rename(d.join("aside"), &p2).unwrap();
        fs::rename(t.path(1), d.join("aside")).unwrap();
        assert!(expect_damage(&d).why.contains("missing"));
        fs::rename(d.join("aside"), t.path(1)).unwrap();

        // A roll that stopped before its rename leaves a `.tmp`, which is not a segment.
        fs::write(d.join(format!("{}.tmp", segment_name(4))), b"half a header").unwrap();
        assert_eq!(read(&d).unwrap().unwrap().segments.len(), 3);
        assert_eq!(remove_leftovers(&d).unwrap(), 1);

        // A deleted last segment is named by the head: damage, naming it.
        fs::rename(t.path(3), d.join("aside")).unwrap();
        let dmg = expect_damage(&d);
        assert!(dmg.why.contains("absent") && dmg.segment == segment_name(3), "{dmg}");
        fs::rename(d.join("aside"), t.path(3)).unwrap();
        let _ = fs::remove_dir_all(&d);
    }

    /// The head says which segments the log folder holds.
    #[test]
    fn the_head_names_the_first_and_last_segments() {
        let store = [8u8; 16];
        // A create that stopped before its head: segment 1 holding only its base is read.
        let d = tmpdir("head-create");
        let base = Base { prev: None, chain: chain_genesis(&store), vote: None, commit: None, floor: None };
        create_segment(&d, &store, 1, &base).unwrap();
        let l = read(&d).unwrap().unwrap();
        assert!(l.head.is_none());
        // With an entry in it and no head, it is damage.
        let mut w = Writer::open(&l.segments[0]).unwrap();
        let ph = sha256(b"x");
        let mut g = new_group();
        put_entry(&mut g, 0, 1, EntryKind::Normal, &ph, &chain_next(&chain_genesis(&store), 0, 1, EntryKind::Normal, &ph), b"x");
        seal_group(&mut g);
        w.write_group(&g).unwrap();
        assert!(expect_damage(&d).why.contains("no head"));
        // A head with no segment is damage, not an empty folder.
        let d = tmpdir("head-alone");
        write_head(&d, &Head { store, first: 1, last: 1 }).unwrap();
        assert!(expect_damage(&d).why.contains("holds none"));

        // A roll that stopped before its head: the new segment holds only its base, and is read.
        let d = tmpdir("head-roll");
        let mut t = T::new(&d, store);
        t.entries(2);
        let base = Base { prev: Some(LogId { index: 1, term: 1 }), chain: t.prev, vote: None, commit: Some(LogId { index: 1, term: 1 }), floor: None };
        let seg2 = create_segment(&d, &store, 2, &base).unwrap();
        assert_eq!(read(&d).unwrap().unwrap().segments.len(), 2);
        // Once it holds a group with the head still naming segment 1, it is damage.
        t.w = Writer::open(&seg2).unwrap();
        t.entries(1);
        assert!(expect_damage(&d).why.contains("more than its base"));
        t.head(1, 2);
        assert_eq!(read(&d).unwrap().unwrap().last(), Some(LogId { index: 2, term: 1 }));

        // After a cut, the first live segment removed is damage, named; with it back, the log
        // reads. A cut that stopped after its head and before its move is read too.
        t.roll();
        t.entries(2);
        let chain = read(&d).unwrap().unwrap().slots[2].chain;
        let mut g = new_group();
        put_floor(&mut g, LogId { index: 2, term: 1 }, &chain);
        seal_group(&mut g);
        t.w.write_group(&g).unwrap();
        t.floor = Some((LogId { index: 2, term: 1 }, chain));
        t.head(3, 3);
        assert_eq!(read(&d).unwrap().unwrap().segments.len(), 3, "a cut that stopped before its moves");
        move_to_history(&d, &t.path(1)).unwrap();
        move_to_history(&d, &t.path(2)).unwrap();
        let l = read(&d).unwrap().unwrap();
        assert_eq!((l.first, l.segments.len()), (3, 1));
        // Two live segments, then the first of them removed.
        t.roll();
        t.entries(1);
        fs::rename(t.path(3), d.join("aside")).unwrap();
        let dmg = expect_damage(&d);
        assert!(dmg.why.contains("segments at its start are missing"), "{dmg}");
        fs::rename(d.join("aside"), t.path(3)).unwrap();
        // A head of another store is damage.
        write_head(&d, &Head { store: [1u8; 16], first: 3, last: 4 }).unwrap();
        assert!(expect_damage(&d).why.contains("names store"));
        // A head that fails its checksum is damage.
        write_head(&d, &Head { store, first: 3, last: 4 }).unwrap();
        let text = fs::read_to_string(d.join(HEAD)).unwrap();
        fs::write(d.join(HEAD), text.replace("last=4", "last=3")).unwrap();
        assert!(expect_damage(&d).why.contains("checksum"));
        for n in ["head-create", "head-alone", "head-roll"] {
            let _ = fs::remove_dir_all(tmpdir(n));
        }
    }

    /// A segment leaves the log only behind a synced floor, and a log whose first
    /// segment starts above 0 is read only when a floor at or above the entry before it is there.
    #[test]
    fn a_log_starts_above_zero_only_behind_a_floor() {
        let d = tmpdir("floor");
        let mut t = T::new(&d, [6u8; 16]);
        t.entries(3);
        t.roll();
        t.entries(2);
        // Segment 1 moved with no floor (the head written as a cut writes it): damage. With
        // history read too, the log is whole.
        let seg1 = t.path(1);
        t.head(2, 2);
        let moved = move_to_history(&d, &seg1).unwrap();
        assert!(expect_damage(&d).why.contains("segments before it are missing"));
        let l = read_with_history(&d).unwrap().unwrap();
        assert_eq!((l.first, l.history, l.slots.len()), (0, 1, 5));
        // A floor at entry 2, the last of segment 1, synced in segment 2: the log starts at 3.
        fs::rename(&moved, &seg1).unwrap();
        let chain2 = read(&d).unwrap().unwrap().slots[2].chain;
        let mut g = new_group();
        put_floor(&mut g, LogId { index: 2, term: 1 }, &chain2);
        seal_group(&mut g);
        t.w.write_group(&g).unwrap();
        move_to_history(&d, &seg1).unwrap();
        let l = read(&d).unwrap().unwrap();
        assert_eq!((l.first, l.slots.len(), l.floor.map(|(f, _)| f.index)), (3, 2, Some(2)));
        // A floor that is not the log's entry there is damage.
        let mut g = new_group();
        put_floor(&mut g, LogId { index: 3, term: 1 }, &[0u8; 32]);
        seal_group(&mut g);
        t.w.write_group(&g).unwrap();
        assert!(expect_damage(&d).why.contains("not the log's entry"));
        let _ = fs::remove_dir_all(&d);
    }

    #[test]
    fn cut_back_drops_entries_and_the_chain_resumes() {
        let d = tmpdir("cutback");
        let store = [3u8; 16];
        let mut t = T::new(&d, store);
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
        t.w.write_group(&g).unwrap();
        let l = read(&d).unwrap().unwrap();
        assert_eq!(l.last(), Some(LogId { index: 1, term: 2 }));
        let _ = fs::remove_dir_all(&d);
    }

    /// An install whose snapshot the log does not hold starts the log again in a
    /// new segment whose base names the snapshot's entry as both prev and floor. Read before its
    /// head, after its head, after the old segments moved, and with history; a segment above the
    /// log's end without that base is still damage.
    #[test]
    fn a_reset_starts_the_log_again_behind_its_floor() {
        let d = tmpdir("reset");
        let store = [9u8; 16];
        let mut t = T::new(&d, store);
        t.entries(3);
        t.roll();
        t.entries(2);
        let at = LogId { index: 9, term: 2 };
        let chain = [7u8; 32];
        let base = Base { prev: Some(at), chain, vote: None, commit: Some(at), floor: Some((at, chain)) };
        let seg3 = create_segment(&d, &store, 3, &base).unwrap();
        // Stopped before its head: the old segments are dropped, the log starts at 10.
        let l = read(&d).unwrap().unwrap();
        assert_eq!((l.first, l.segments.len(), l.dropped.len(), l.slots.len()), (10, 1, 2, 0));
        assert_eq!((l.before, l.floor), (Some(at), Some((at, chain))));
        // After its head, with an entry in it.
        t.head(3, 3);
        t.w = Writer::open(&seg3).unwrap();
        let ph = sha256(b"after");
        let c = chain_next(&chain, 10, 2, EntryKind::Normal, &ph);
        let mut g = new_group();
        put_entry(&mut g, 10, 2, EntryKind::Normal, &ph, &c, b"after");
        seal_group(&mut g);
        t.w.write_group(&g).unwrap();
        let l = read(&d).unwrap().unwrap();
        assert_eq!((l.first, l.last(), l.dropped.len()), (10, Some(LogId { index: 10, term: 2 }), 2));
        // After the moves, and with history read too.
        move_to_history(&d, &t.path(1)).unwrap();
        move_to_history(&d, &t.path(2)).unwrap();
        let l = read(&d).unwrap().unwrap();
        assert_eq!((l.first, l.segments.len(), l.dropped.len()), (10, 1, 0));
        let l = read_with_history(&d).unwrap().unwrap();
        assert_eq!((l.first, l.segments.len(), l.dropped.len(), l.history), (10, 1, 2, 0));

        // A segment above the log's end whose base names no floor at its prev is damage.
        let d2 = tmpdir("reset-bad");
        let mut t = T::new(&d2, store);
        t.entries(3);
        let base = Base { prev: Some(at), chain, vote: None, commit: Some(at), floor: None };
        create_segment(&d2, &store, 2, &base).unwrap();
        t.head(1, 2);
        expect_damage(&d2);
        let _ = fs::remove_dir_all(&d);
        let _ = fs::remove_dir_all(&d2);
    }
}
