//! The store's tools that need no running member: rebuild a state database from the log alone
//! (its history included), take a database's digest, verify a log, and open a reader over a
//! database file. Also the replay a start runs for entries at or below the floor.

use crate::{db_path, log_dir};
use ng_seglog::EntryKind;
use ng_sqlstate::{ApplyEntry, Db, Item};
use ng_storeapi::Reader;
use std::collections::BTreeMap;
use std::fs::File;
use std::path::Path;

/// How many entries one transaction of a rebuild applies.
const REBUILD_GROUP: usize = 512;

/// What a rebuild did.
#[derive(Debug)]
pub struct Rebuilt {
    pub store: String,
    /// The last entry applied.
    pub applied: Option<u64>,
    /// The last entry Applied.
    pub change: u64,
    pub entries: u64,
    /// A torn tail the log has; a rebuild reads whole groups only and cuts nothing.
    pub torn: Option<String>,
}

/// Applies the log in `dir`, its history first, to a new state database at `out`, through
/// `through` or the log's last entry, with the same applier a member runs. Reads the log;
/// writes only `out`. The log and its history must reach back to index 0.
pub fn rebuild(dir: &Path, out: &Path, through: Option<u64>) -> Result<Rebuilt, String> {
    if out.exists() {
        return Err(format!("{} exists; a rebuild writes a new database", out.display()));
    }
    let l = ng_seglog::read_with_history(&log_dir(dir)).map_err(|e| e.to_string())?.ok_or_else(|| format!("{} holds no log", dir.display()))?;
    if l.first != 0 {
        return Err(format!("the log and its history start at {}: a rebuild from the log alone needs it from 0", l.first));
    }
    let mut db = Db::open(out, l.store).map_err(|e| e.to_string())?;
    let end = match (l.last(), through) {
        (None, _) => 0,
        (Some(last), None) => last.index + 1,
        (Some(last), Some(t)) => last.index.min(t) + 1,
    };
    let n = replay(&mut db, &l, l.first, end)?;
    let m = db.meta();
    Ok(Rebuilt {
        store: ng_sqlstate::hex(&l.store),
        applied: m.applied.map(|(i, _)| i),
        change: m.change,
        entries: n,
        torn: l.torn.as_ref().map(|t| format!("{} bytes at offset {}", t.bytes, t.offset)),
    })
}

/// Applies the log's entries from `from` to before `end` to `db`, with the same applier a member
/// runs, `REBUILD_GROUP` to a transaction, its checkpointer running beside it as in a member.
/// Returns how many it applied.
pub(crate) fn replay(db: &mut Db, l: &ng_seglog::Loaded, from: u64, end: u64) -> Result<u64, String> {
    if from < l.first || end > l.end() {
        return Err(format!("a replay of {from} to {end}, and the log holds {} to {}", l.first, l.end()));
    }
    let mut files = BTreeMap::new();
    for s in &l.segments {
        files.insert(s.seq, File::open(&s.path).map_err(|e| e.to_string())?);
    }
    let cp = db.start_checkpointer()?;
    let mut n = 0u64;
    let mut index = from;
    while index < end {
        let stop = (index + REBUILD_GROUP as u64).min(end);
        let mut owned = Vec::with_capacity((stop - index) as usize);
        for i in index..stop {
            let s = &l.slots[(i - l.first) as usize];
            let f = files.get(&s.seg).ok_or_else(|| format!("segment {} is not in the log", s.seg))?;
            let p = ng_seglog::read_payload(f, s.off, s.len).map_err(|e| e.to_string())?;
            owned.push((i, s.term, s.kind, p));
        }
        let items: Vec<ApplyEntry<'_>> = owned
            .iter()
            .map(|(i, term, kind, p)| ApplyEntry {
                index: *i,
                term: *term,
                item: match kind {
                    EntryKind::Blank => Item::Blank,
                    EntryKind::Normal => Item::Normal(p),
                    EntryKind::Membership => Item::Membership(p),
                },
            })
            .collect();
        let chain = l.slots[(stop - 1 - l.first) as usize].chain;
        db.apply_group(&items, chain).map_err(|h| format!("halted: {h}"))?;
        db.after_group()?;
        n += items.len() as u64;
        index = stop;
    }
    cp.stop();
    Ok(n)
}

/// The digest of a state database file at its applied index: (index, SHA-256).
pub fn digest(db: &Path) -> Result<(u64, [u8; 32]), String> {
    ng_sqlstate::digest_file(db).map(|(i, h)| (i, h.0))
}

/// The state database of a member folder.
pub fn database_of(dir: &Path) -> std::path::PathBuf {
    db_path(dir)
}

/// A reader over a state database file, at its applied index.
pub fn open_reader(db: &Path) -> Result<impl Reader, String> {
    ng_sqlstate::file_reader(db)
}

/// Verifies the log in a member folder without writing, and says what it found.
pub fn verify(dir: &Path) -> Result<String, String> {
    match ng_seglog::verify(&log_dir(dir)) {
        Ok(None) => Err(format!("{} holds no log", dir.display())),
        Ok(Some(s)) => Ok(format!(
            "store={} segments={} history={} bytes={} groups={} records={} first={} last={} commit={} vote={} floor={} torn={} head={}",
            ng_sqlstate::hex(&s.store),
            s.segments,
            s.history,
            s.bytes,
            s.groups,
            s.records,
            s.first,
            s.last.map(|l| format!("{}/{}", l.index, l.term)).unwrap_or_else(|| "-".into()),
            s.commit.map(|l| format!("{}/{}", l.index, l.term)).unwrap_or_else(|| "-".into()),
            s.vote.map(|v| format!("{}/{}/{}", v.term, v.node, v.committed)).unwrap_or_else(|| "-".into()),
            s.floor.map(|l| format!("{}/{}", l.index, l.term)).unwrap_or_else(|| "-".into()),
            s.torn.map(|t| format!("{}@{}", t.bytes, t.offset)).unwrap_or_else(|| "-".into()),
            s.head.map(|(a, b)| format!("{a}-{b}")).unwrap_or_else(|| "-".into()),
        )),
        Err(e) => Err(e.to_string()),
    }
}

/// The root page of a database's `meta` table and its page size.
pub fn meta_page(db: &Path) -> Result<(u32, u64), String> {
    ng_sqlstate::meta_page(db)
}
