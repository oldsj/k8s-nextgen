//! The Go build's Raft log segments, format 2, as `internal/store/raftlog/raftlog.go` describes:
//!
//!   segment header: "NGRAFTLG", format u32 LE (2), first index u64 LE, CRC-32C of those 20 bytes
//!   record: length u32 LE (type byte + body), CRC-32C over type and body, type u8, body
//!   entry record body: SHA-256 of the entry's data, chain(i), the raftpb.Entry
//!   hard-state record body: the raftpb.HardState
//!   chain(i) = SHA-256(chain(i-1) || index u64 LE || term u64 LE || type u8 || payload hash)
//!
//! Live segments under raft/ are written here, and rolled at a size. Compaction deletes whole
//! segments behind a mark in raft/purged.json, a file of this spike's own: the Go build keeps
//! sealed history and snapshot files instead, so a compacted log here is no longer the Go layout.

use sha2::{Digest, Sha256};
use std::fs::{self, File, OpenOptions};
use std::io::Write;
use std::os::fd::AsRawFd;
use std::path::{Path, PathBuf};

pub const SEG_MAGIC: &[u8; 8] = b"NGRAFTLG";
pub const FORMAT: u32 = 2;
pub const SEG_HEADER: usize = 24;
pub const REC_HEADER: usize = 8;
pub const REC_ENTRY: u8 = 1;
pub const REC_HARD_STATE: u8 = 2;
const MAX_RECORD: u32 = 64 << 20;

pub type Hash = [u8; 32];

pub fn chain_next(prev: &Hash, index: u64, term: u64, typ: u8, payload_hash: &Hash) -> Hash {
    let mut h = Sha256::new();
    h.update(prev);
    h.update(index.to_le_bytes());
    h.update(term.to_le_bytes());
    h.update([typ]);
    h.update(payload_hash);
    h.finalize().into()
}

pub fn sha256(b: &[u8]) -> Hash {
    Sha256::digest(b).into()
}

pub fn seg_header(first: u64) -> Vec<u8> {
    let mut b = Vec::with_capacity(SEG_HEADER);
    b.extend_from_slice(SEG_MAGIC);
    b.extend_from_slice(&FORMAT.to_le_bytes());
    b.extend_from_slice(&first.to_le_bytes());
    let c = crc32c::crc32c(&b);
    b.extend_from_slice(&c.to_le_bytes());
    b
}

pub fn append_record(buf: &mut Vec<u8>, typ: u8, body: &[u8]) {
    let c = crc32c::crc32c_append(crc32c::crc32c(&[typ]), body);
    buf.extend_from_slice(&(1 + body.len() as u32).to_le_bytes());
    buf.extend_from_slice(&c.to_le_bytes());
    buf.push(typ);
    buf.extend_from_slice(body);
}

/// An entry record's body: payload hash, chain, the encoded raftpb.Entry.
pub fn entry_body(payload_hash: &Hash, chain: &Hash, entry_pb: &[u8]) -> Vec<u8> {
    let mut b = Vec::with_capacity(64 + entry_pb.len());
    b.extend_from_slice(payload_hash);
    b.extend_from_slice(chain);
    b.extend_from_slice(entry_pb);
    b
}

/// One record as read: where it starts, its type and body.
pub struct Record {
    pub path: PathBuf,
    pub offset: usize,
    pub typ: u8,
    pub body: Vec<u8>,
}

pub struct Read {
    pub records: Vec<Record>,
    pub segments: Vec<(u64, u64, PathBuf)>, // seq, first index, path
    pub torn: Option<(PathBuf, usize)>,     // the last segment ends in a torn record at this offset
    pub bytes: u64,
}

fn read_record(b: &[u8]) -> Option<(u8, &[u8], usize)> {
    if b.len() < REC_HEADER {
        return None;
    }
    let len = u32::from_le_bytes(b[0..4].try_into().unwrap());
    if len == 0 || len > MAX_RECORD || b.len() < REC_HEADER + len as usize {
        return None;
    }
    let rec = &b[REC_HEADER..REC_HEADER + len as usize];
    if crc32c::crc32c(rec) != u32::from_le_bytes(b[4..8].try_into().unwrap()) {
        return None;
    }
    Some((rec[0], &rec[1..], REC_HEADER + len as usize))
}

/// Reads every live segment under dir/raft in sequence order. A bad record in the last segment
/// with no complete record after it is a torn tail; any other bad record is an error.
pub fn read_dir(dir: &Path) -> Result<Read, String> {
    let raft = dir.join("raft");
    let mut names: Vec<PathBuf> = match fs::read_dir(&raft) {
        Ok(rd) => rd
            .filter_map(|e| e.ok().map(|e| e.path()))
            .filter(|p| p.extension().is_some_and(|x| x == "seg"))
            .collect(),
        Err(_) => Vec::new(),
    };
    names.sort();
    let mut out = Read { records: Vec::new(), segments: Vec::new(), torn: None, bytes: 0 };
    for (k, path) in names.iter().enumerate() {
        let b = fs::read(path).map_err(|e| format!("{}: {e}", path.display()))?;
        out.bytes += b.len() as u64;
        if b.len() < SEG_HEADER || &b[0..8] != SEG_MAGIC {
            return Err(format!("{}: not a raft log segment", path.display()));
        }
        if crc32c::crc32c(&b[0..20]) != u32::from_le_bytes(b[20..24].try_into().unwrap()) {
            return Err(format!("{}: segment header checksum mismatch", path.display()));
        }
        let v = u32::from_le_bytes(b[8..12].try_into().unwrap());
        if v != FORMAT {
            return Err(format!("{}: format {v}, not {FORMAT}", path.display()));
        }
        let first = u64::from_le_bytes(b[12..20].try_into().unwrap());
        let seq = u64::from_str_radix(path.file_stem().unwrap().to_str().unwrap(), 16)
            .map_err(|_| format!("{}: not a segment name", path.display()))?;
        out.segments.push((seq, first, path.clone()));
        let mut off = SEG_HEADER;
        while off < b.len() {
            match read_record(&b[off..]) {
                Some((typ, body, n)) => {
                    out.records.push(Record { path: path.clone(), offset: off, typ, body: body.to_vec() });
                    off += n;
                }
                None => {
                    if k != names.len() - 1 {
                        return Err(format!("{}: damaged record at offset {off}, not in the last segment", path.display()));
                    }
                    if (off + 1..b.len()).any(|at| read_record(&b[at..]).is_some_and(|(t, _, _)| t == REC_ENTRY || t == REC_HARD_STATE)) {
                        return Err(format!("{}: damaged record at offset {off}, and a complete record follows", path.display()));
                    }
                    out.torn = Some((path.clone(), off));
                    break;
                }
            }
        }
    }
    Ok(out)
}

/// F_FULLFSYNC on macOS, as Go's File.Sync makes there; fsync elsewhere.
pub fn full_sync(f: &File) -> std::io::Result<()> {
    #[cfg(target_vendor = "apple")]
    {
        let r = unsafe { libc::fcntl(f.as_raw_fd(), libc::F_FULLFSYNC) };
        if r == -1 {
            return Err(std::io::Error::last_os_error());
        }
        Ok(())
    }
    #[cfg(not(target_vendor = "apple"))]
    {
        f.sync_all()
    }
}

pub fn sync_dir(dir: &Path) -> std::io::Result<()> {
    full_sync(&File::open(dir)?)
}

/// The live segments, the last one open for appending.
pub struct Writer {
    pub dir: PathBuf,
    pub file: File,
    pub segs: Vec<(u64, u64, PathBuf)>, // seq, first index, path; the last is open
    pub seg_bytes: u64,
    pub last_hs: Vec<u8>, // the newest hard-state record, written first in a new segment
}

fn create_segment(raft: &Path, seq: u64, first: u64, hs: &[u8]) -> std::io::Result<PathBuf> {
    let path = raft.join(format!("{:016x}.seg", seq));
    let tmp = path.with_extension("seg.tmp");
    let mut f = File::create(&tmp)?;
    f.write_all(&seg_header(first))?;
    f.write_all(hs)?;
    full_sync(&f)?;
    fs::rename(&tmp, &path)?;
    sync_dir(raft)?;
    Ok(path)
}

impl Writer {
    /// Opens the last live segment for appending, or creates segment 1 starting at `first`, written
    /// whole under a temporary name and renamed, as raftlog.roll does.
    pub fn open(dir: &Path, segs: Vec<(u64, u64, PathBuf)>, first: u64, last_hs: Vec<u8>, seg_bytes: u64) -> std::io::Result<Writer> {
        let raft = dir.join("raft");
        fs::create_dir_all(raft.join("history"))?;
        fs::create_dir_all(dir.join("snap"))?;
        let mut segs = segs;
        if segs.is_empty() {
            segs.push((1, first, create_segment(&raft, 1, first, &[])?));
        }
        let file = OpenOptions::new().append(true).open(&segs.last().unwrap().2)?;
        // What a killed process wrote is readable but may not be synced.
        full_sync(&file)?;
        Ok(Writer { dir: dir.to_path_buf(), file, segs, seg_bytes, last_hs })
    }

    /// Starts a new segment for entries from `next` once the open one passes the size.
    pub fn maybe_roll(&mut self, next: u64) -> std::io::Result<()> {
        if self.file.metadata()?.len() < self.seg_bytes {
            return Ok(());
        }
        full_sync(&self.file)?;
        let seq = self.segs.last().unwrap().0 + 1;
        let path = create_segment(&self.dir.join("raft"), seq, next, &self.last_hs)?;
        self.file = OpenOptions::new().append(true).open(&path)?;
        self.segs.push((seq, next, path));
        Ok(())
    }

    /// Prepares for entries from `from` to be written again. Within the open segment nothing is
    /// done: a later record at an index replaces every earlier one. Segments that start at or
    /// after `from` are removed, and a new one is opened, so the new records still read last.
    pub fn truncate_from(&mut self, from: u64) -> std::io::Result<()> {
        if from >= self.segs.last().unwrap().1 {
            return Ok(());
        }
        full_sync(&self.file)?;
        let raft = self.dir.join("raft");
        while self.segs.len() > 0 && self.segs.last().unwrap().1 >= from {
            let (_, _, p) = self.segs.pop().unwrap();
            fs::remove_file(&p)?;
        }
        sync_dir(&raft)?;
        let seq = self.segs.last().map(|s| s.0 + 1).unwrap_or(1);
        let path = create_segment(&raft, seq, from, &self.last_hs)?;
        self.file = OpenOptions::new().append(true).open(&path)?;
        self.segs.push((seq, from, path));
        Ok(())
    }

    /// Compaction: records the mark durably, then removes every segment whose entries all lie at
    /// or below it. The open segment stays.
    pub fn purge(&mut self, upto: u64, term: u64) -> std::io::Result<()> {
        let raft = self.dir.join("raft");
        let tmp = raft.join("purged.json.tmp");
        let mut f = File::create(&tmp)?;
        f.write_all(format!("{{\"index\":{upto},\"term\":{term}}}").as_bytes())?;
        full_sync(&f)?;
        fs::rename(&tmp, raft.join("purged.json"))?;
        sync_dir(&raft)?;
        let mut removed = false;
        while self.segs.len() > 1 && self.segs[1].1 <= upto + 1 {
            let (_, _, p) = self.segs.remove(0);
            fs::remove_file(&p)?;
            removed = true;
        }
        if removed {
            sync_dir(&raft)?;
        }
        Ok(())
    }
}

/// The compaction mark: every entry at or below this index and term was removed.
pub fn read_purged(dir: &Path) -> Option<(u64, u64)> {
    let b = fs::read(dir.join("raft").join("purged.json")).ok()?;
    let v: serde_json::Value = serde_json::from_slice(&b).ok()?;
    Some((v["term"].as_u64()?, v["index"].as_u64()?))
}

pub fn truncate_synced(path: &Path, size: usize) -> std::io::Result<()> {
    let f = OpenOptions::new().write(true).open(path)?;
    f.set_len(size as u64)?;
    full_sync(&f)
}
