//! What executions wrote, by position. The files `out-N` are `ng-super`'s: N is the position of the
//! file's first byte, and what lies between the end of one and the next one's name is lost.

use crate::place::Place;
use crate::{Dirs, Output, hex};
use ng_model::Id;
use ng_nodeproto::v1::{ExecId, OutputFrom};
use std::collections::BTreeSet;
use std::fs::{self, File};
use std::io::{self, ErrorKind};
use std::os::unix::fs::FileExt;
use std::path::{Path, PathBuf};

/// The folder of the output that outlives its execution's record: `KEPT/INSTANCE/GENERATION-EXECUTION`.
pub(crate) const KEPT: &str = "o";
/// The ended generations of an instance whose output is kept (ADR 0028).
const GENERATIONS: usize = 3;
const FILE: &str = "out-";

struct Part {
    first: u64,
    length: u64,
    path: PathBuf,
}

/// The files of one execution, in order.
fn parts(folder: &Path) -> io::Result<Vec<Part>> {
    let mut all = Vec::new();
    for entry in fs::read_dir(folder)? {
        let entry = entry?;
        if let Some(first) = entry.file_name().to_str().and_then(|n| n.strip_prefix(FILE)?.parse().ok()) {
            all.push(Part { first, length: entry.metadata()?.len(), path: entry.path() });
        }
    }
    all.sort_by_key(|p| p.first);
    Ok(all)
}

/// At most `most` bytes from there on, the position of the first, and whether they are the last
/// there are.
pub(crate) fn part(folder: &Path, from: OutputFrom, most: u32) -> io::Result<(u64, Vec<u8>, bool)> {
    let most = u64::from(most);
    let parts = parts(folder)?;
    let end = parts.last().map_or(0, |p| p.first + p.length);
    let from = match from {
        OutputFrom::End => {
            // Back from the end, as far as there is no gap.
            let mut start = end;
            for p in parts.iter().rev().take_while(|p| p.length > 0) {
                if p.first + p.length != start {
                    break;
                }
                start = p.first;
            }
            start.max(end.saturating_sub(most))
        }
        OutputFrom::Byte(n) => n,
    };
    let Some(first) = parts.iter().find(|p| p.first + p.length > from) else { return Ok((end, Vec::new(), true)) };
    let from = from.max(first.first);
    let mut bytes = Vec::new();
    for p in &parts {
        let at = from + bytes.len() as u64;
        let left = (p.first + p.length).saturating_sub(at).min(most - bytes.len() as u64);
        if p.first <= at && left > 0 {
            let mut some = vec![0; usize::try_from(left).map_err(io::Error::other)?];
            File::open(&p.path)?.read_exact_at(&mut some, at - p.first)?;
            bytes.append(&mut some);
        }
    }
    let last = from + bytes.len() as u64 == end;
    Ok((from, bytes, last))
}

/// Where the output of an execution without a record is.
fn kept(id: ExecId, d: &Dirs) -> io::Result<Option<PathBuf>> {
    let ending = format!("-{}", hex(&id.0.0));
    for instance in fs::read_dir(d.state.join(KEPT))? {
        for one in fs::read_dir(instance?.path())? {
            let one = one?;
            if one.file_name().to_string_lossy().ends_with(&ending) {
                return Ok(Some(one.path()));
            }
        }
    }
    Ok(None)
}

pub(crate) fn read(id: ExecId, from: OutputFrom, most: u32, d: &Dirs) -> io::Result<Output> {
    let folder = Place::of(id, d).folder;
    // Its files change while they are read: the oldest goes when a new one comes, and all of them
    // move when the record goes.
    for _ in 0..5 {
        let (folder, over) = match kept(id, d)? {
            Some(kept) => (kept, true),
            // Asked first, so that nothing is written after what is read here.
            None => (folder.clone(), folder.join("end").exists()),
        };
        match part(&folder, from, most) {
            Ok((from, bytes, last)) => return Ok(Output { from, bytes, ended: over && last }),
            Err(e) if e.kind() == ErrorKind::NotFound => {}
            Err(e) => return Err(e),
        }
    }
    Err(io::Error::new(ErrorKind::NotFound, "there is none of this execution"))
}

/// Puts the output of an execution where it outlives the record, and lets that of older
/// generations go. It is whole there before the record goes, for one who reads it now. Safe to
/// repeat.
pub(crate) fn keep(at: &Place, instance: Id, generation: u64, d: &Dirs) -> io::Result<()> {
    let mine = d.state.join(KEPT).join(hex(&instance.0));
    let to = mine.join(format!("{generation:020}-{}", at.name));
    if !to.exists() {
        let part = to.with_extension("part");
        fs::create_dir_all(&part)?;
        for p in parts(&at.folder)? {
            match fs::hard_link(&p.path, part.join(p.path.file_name().unwrap_or_default())) {
                Err(e) if e.kind() != ErrorKind::AlreadyExists => return Err(e),
                Ok(()) | Err(_) => {}
            }
        }
        fs::rename(&part, &to)?;
    }
    // Names sort by generation, then by the time an execution began: of each generation its last.
    let mut names: Vec<String> = fs::read_dir(&mine)?.map(|e| Ok(e?.file_name().to_string_lossy().into_owned())).collect::<io::Result<_>>()?;
    names.sort_unstable_by(|a, b| b.cmp(a));
    let mut generations = BTreeSet::new();
    for name in names {
        let new = generations.insert(name.split('-').next().unwrap_or_default().to_owned());
        if !new || generations.len() > GENERATIONS {
            fs::remove_dir_all(mine.join(name))?;
        }
    }
    Ok(())
}

pub(crate) fn keep_of(instances: &BTreeSet<Id>, d: &Dirs) -> io::Result<()> {
    let names: BTreeSet<String> = instances.iter().map(|i| hex(&i.0)).collect();
    for entry in fs::read_dir(d.state.join(KEPT))? {
        let entry = entry?;
        if !names.contains(entry.file_name().to_string_lossy().as_ref()) {
            fs::remove_dir_all(entry.path())?;
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A reader that falls behind is told how much it lost, and is never given one byte for another.
    #[test]
    fn a_gap_is_told_by_the_position() {
        let folder = std::env::temp_dir().join(format!("ng-output-{}", std::process::id()));
        fs::create_dir_all(&folder).expect("a folder");
        for (first, text) in [(100, "abcde"), (105, "fgh"), (120, "xyz")] {
            fs::write(folder.join(format!("{FILE}{first:020}")), text).expect("a file");
        }
        let read = |from, most| {
            let (at, bytes, last) = part(&folder, from, most).expect("reads");
            (at, String::from_utf8(bytes).expect("text"), last)
        };
        for (from, most, want) in [
            (OutputFrom::Byte(0), 4, (100, "abcd", false)),
            (OutputFrom::Byte(103), 4, (103, "defg", false)),
            // Up to a gap, then from after it.
            (OutputFrom::Byte(103), 100, (103, "defgh", false)),
            (OutputFrom::Byte(108), 100, (120, "xyz", true)),
            (OutputFrom::Byte(121), 100, (121, "yz", true)),
            (OutputFrom::Byte(123), 100, (123, "", true)),
            (OutputFrom::End, 2, (121, "yz", true)),
            (OutputFrom::End, 100, (120, "xyz", true)),
        ] {
            assert_eq!(read(from, most), (want.0, want.1.to_owned(), want.2), "{from:?} {most}");
        }
        fs::remove_dir_all(&folder).expect("removed");
    }
}
