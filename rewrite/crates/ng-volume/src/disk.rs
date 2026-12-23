//! The disk that a volume group is made on: a whole one, or a file of the node's own where there is
//! no second disk. Nothing is written to a disk on which anything is found, and what is said of one
//! claims no more than was read.

use crate::lvm::{self, GROUP};
use crate::{end_of, text};
use ng_nodeproto::v1::{Fault, Reason};
use rustix::fs::{CWD, FallocateFlags, FlockOperation, Mode, OFlags, fallocate, flock, openat};
use std::fs::{self, File, OpenOptions};
use std::io::{self, Seek, SeekFrom};
use std::ops::Range;
use std::os::unix::fs::{FileExt, FileTypeExt, OpenOptionsExt};
use std::path::{Path, PathBuf};

const MIB: u64 = 1 << 20;
const GIB: u64 = 1 << 30;
const TIB: u64 = 1 << 40;
/// Read whole at both ends of every disk.
const END: u64 = 64 * MIB;
/// A disk up to here is read whole. A sampled look at a larger one takes about 300 MiB.
const SMALL: u64 = 16 * GIB;
const AT_ONCE: u64 = 4 * MIB;
/// The least a group is made on.
const LEAST: u64 = GIB;

fn said(f: &Fault) -> String {
    f.detail.as_ref().map_or_else(|| format!("{:?}", f.reason), ToString::to_string)
}

/// The file that a group is made on where there is no second disk.
pub fn file(state: &Path) -> PathBuf {
    state.join("volumes.img")
}

/// The lock of all that is done to the file and to a disk that becomes a group. The agent holds
/// another one, for as long as it runs. What this is handed to holds it too.
fn lock_file(state: &Path) -> io::Result<File> {
    OpenOptions::new().read(true).write(true).create(true).truncate(false).mode(0o600).open(state.join("volumes.lock"))
}

fn locked(state: &Path) -> io::Result<File> {
    let f = lock_file(state)?;
    flock(&f, FlockOperation::LockExclusive)?;
    Ok(f)
}

/// Makes the file, whole or not at all, with every block taken: none can run out under a volume.
/// One that is there stays as it is. The error of one that has another size says so.
pub fn reserve(state: &Path, bytes: u64) -> io::Result<()> {
    let _lock = locked(state)?;
    let file = file(state);
    match fs::metadata(&file) {
        Ok(m) if m.len() == bytes => return Ok(()),
        Ok(m) => return Err(io::Error::other(format!("it is there already, with {} bytes and not {bytes}", m.len()))),
        Err(e) if e.kind() != io::ErrorKind::NotFound => return Err(e),
        Err(_) => {}
    }
    let new = file.with_extension("new");
    let f = OpenOptions::new().write(true).create(true).truncate(true).mode(0o600).open(&new)?;
    let done = fallocate(&f, FallocateFlags::empty(), 0, bytes).map_err(io::Error::from).and_then(|()| f.sync_all());
    if let Err(e) = done {
        let _ = fs::remove_file(&new);
        return Err(e);
    }
    fs::rename(&new, &file)?;
    File::open(state)?.sync_all()
}

/// The block device of the file, which is attached if it is not: two of one file would be two disks
/// that say they are the same. None: there is no such file.
pub fn attach(state: &Path) -> Result<Option<PathBuf>, String> {
    let file = file(state);
    if !file.exists() {
        return Ok(None);
    }
    let lock = locked(state).map_err(|e| format!("the lock of the volumes' file: {e}"))?;
    let run = |args: &[&str]| match end_of("losetup", args, &lock) {
        Ok((0, out, _)) => Ok(String::from_utf8_lossy(&out).trim().to_owned()),
        Ok((exit, _, said)) => Err(format!("losetup ended with {exit}: {said}")),
        Err(e) => Err(format!("losetup: {e}")),
    };
    let name = text(&file).map_err(|f| said(&f))?;
    let mut device = run(&["--noheadings", "--output", "NAME", "--associated", name])?;
    if device.lines().count() > 1 {
        return Err(format!("{name} is attached more than once: {}", device.replace('\n', ", ")));
    }
    if device.is_empty() {
        device = run(&["--find", "--show", name])?;
    }
    // Its pages would be in memory twice. Not every file system can do without.
    if let Err(e) = run(&["--direct-io=on", &device]) {
        eprintln!("ng-agent: {name} is read and written through the page cache: {e}");
    }
    // A discard would give back the blocks that were taken.
    let queue = Path::new("/sys/class/block").join(device.trim_start_matches("/dev/")).join("queue/discard_max_bytes");
    fs::write(&queue, "0").map_err(|e| format!("{}: {e}", queue.display()))?;
    Ok(Some(device.into()))
}

/// Makes the group on a disk where nothing is found, and says what was read of it. Again: it finds
/// the group there. An error says why nothing was written. `whole`: every byte is read first,
/// whatever the size.
pub fn make_group(name: &str, given: &Path, whole: bool, state: &Path) -> Result<String, String> {
    let lock = lock_file(state).map_err(|e| format!("the lock of the volumes' file: {e}"))?;
    let (disk, first) = match free(name, given, whole, &lock)? {
        Free::Has(said) => return Ok(said),
        Free::Empty(disk, first) => (disk, first),
    };
    // Once more just before the one write, for what was made there meanwhile. That can be hours.
    flock(&lock, FlockOperation::LockExclusive).map_err(|e| format!("the lock of the volumes' file: {e}"))?;
    look(&disk, false, &lock).map_err(|why| refused(given, &why))?;
    let device = text(&disk).map_err(|f| said(&f))?;
    match end_of("vgcreate", &["-q", "--addtag", GROUP, name, device], &lock) {
        Ok((0, ..)) => Ok(format!("the volume group {name} is on {}, on which nothing was found: {first}", given.display())),
        Ok((exit, _, said)) => Err(format!("vgcreate ended with {exit}: {said}")),
        Err(e) => Err(format!("vgcreate: {e}")),
    }
}

/// Whether [`make_group`] would do it, in the same words. Nothing is made, a lock neither.
pub fn try_group(name: &str, disk: &Path, whole: bool) -> Result<String, String> {
    let none = File::open("/dev/null").map_err(|e| format!("/dev/null: {e}"))?;
    Ok(match free(name, disk, whole, &none)? {
        Free::Has(said) => said,
        Free::Empty(_, first) => format!("nothing was found on {}: {first}", disk.display()),
    })
}

enum Free {
    /// The group is there.
    Has(String),
    /// The disk by its own name, and what was read of it.
    Empty(PathBuf, String),
}

fn refused(disk: &Path, why: &[String]) -> String {
    format!("{} is not used, and nothing was written to it: {}", disk.display(), why.join("; "))
}

fn free(name: &str, given: &Path, whole: bool, lock: &File) -> Result<Free, String> {
    let disk = fs::canonicalize(given).map_err(|e| format!("{}: {e}", given.display()))?;
    let on = match lvm::disks(name, lock) {
        // A machine without LVM has no group.
        Err(Fault { reason: Reason::Tool { exit: 127, .. }, .. }) => Vec::new(),
        on => on.map_err(|f| said(&f))?,
    };
    if on == [(disk.clone(), true)] {
        return Ok(Free::Has(format!("the volume group {name} is on {} already", given.display())));
    }
    if !on.is_empty() {
        let on: Vec<String> = on.iter().map(|(d, _)| d.display().to_string()).collect();
        return Err(format!("a volume group called {name} is on {} already; if it is meant for this node, `vgchange --addtag {GROUP} {name}` gives it", on.join(", ")));
    }
    let first = look(&disk, whole, lock).map_err(|why| refused(given, &why))?;
    Ok(Free::Empty(disk, first))
}

/// What was read of a disk that seems empty, or everything that says it is not.
fn look(disk: &Path, whole: bool, lock: &File) -> Result<String, Vec<String>> {
    if !fs::metadata(disk).is_ok_and(|m| m.file_type().is_block_device()) {
        return Err(vec!["it is no block device".to_owned()]);
    }
    let mut why = Vec::new();
    let sys = Path::new("/sys/class/block").join(disk.file_name().unwrap_or_default());
    let names = |folder: &Path| -> Vec<String> {
        fs::read_dir(folder).into_iter().flatten().flatten().map(|e| e.file_name().to_string_lossy().into_owned()).collect()
    };
    let parts: Vec<String> = names(&sys).into_iter().filter(|n| sys.join(n).join("partition").exists()).collect();
    if !parts.is_empty() {
        why.push(format!("it has partitions ({})", parts.join(", ")));
    }
    let holders = names(&sys.join("holders"));
    if !holders.is_empty() {
        why.push(format!("it is part of {}", holders.join(", ")));
    }
    // The kernel refuses this for one that is mounted, or swap, or part of another device.
    if let Err(e) = openat(CWD, disk, OFlags::RDONLY | OFlags::EXCL | OFlags::CLOEXEC, Mode::empty()) {
        why.push(format!("it is in use ({e})"));
    }
    match text(disk).map_err(|f| said(&f)).and_then(|d| end_of("blkid", &["-p", "-o", "export", d], lock).map_err(|e| e.to_string())) {
        // It has found nothing.
        Ok((2, out, _)) if out.is_empty() => {}
        Ok((0, out, _)) => {
            let out = String::from_utf8_lossy(&out).into_owned();
            let types: Vec<&str> = out.lines().filter(|l| l.starts_with("TYPE=") || l.starts_with("PTTYPE=")).collect();
            why.push(format!("it holds a file system, a partition table or another signature ({})", types.join(", ")));
        }
        Ok((exit, _, said)) => why.push(format!("it cannot be told what it holds: blkid ended with {exit}: {said}")),
        Err(e) => why.push(format!("it cannot be told what it holds: blkid: {e}")),
    }
    match read(disk, whole) {
        Ok(Read { size, .. }) if size < LEAST => why.push(format!("it has {}, and a volume group is made on 1 GiB or more", bytes(size))),
        Ok(Read { found: Some(at), .. }) => why.push(format!("it holds data: the byte at {at} ({}) is not zero", bytes(at))),
        Ok(r) if why.is_empty() => {
            let all = format!("no partition, no signature, in no use, and every one of its {} bytes is zero", r.size);
            let part = format!("no partition, no signature, in no use, and zeros in the {} of its {} that were read; the rest was not read, which --read-whole does", bytes(r.read), bytes(r.size));
            return Ok(if r.read == r.size { all } else { part });
        }
        Ok(_) => {}
        Err(e) => why.push(format!("it cannot be read: {e}")),
    }
    Err(why)
}

fn bytes(n: u64) -> String {
    let of = |unit: u64, name: &str| format!("{}.{} {name}", n / unit, n % unit * 10 / unit);
    if n >= GIB { of(GIB, "GiB") } else { of(MIB, "MiB") }
}

struct Read {
    size: u64,
    read: u64,
    /// The first byte that is not zero.
    found: Option<u64>,
}

fn read(disk: &Path, whole: bool) -> io::Result<Read> {
    let mut f = File::open(disk)?;
    let size = f.seek(SeekFrom::End(0))?;
    let places = if whole || size <= SMALL { std::iter::once(0..size).collect() } else { places(size) };
    let read = places.iter().map(|p| p.end - p.start).sum();
    let mut buffer = vec![0; usize::try_from(AT_ONCE).unwrap_or(1 << 22)];
    for place in places {
        let mut at = place.start;
        while at < place.end {
            let n = usize::try_from(place.end - at).unwrap_or(usize::MAX).min(buffer.len());
            f.read_exact_at(&mut buffer[..n], at)?;
            if let Some(byte) = buffer[..n].iter().position(|b| *b != 0) {
                return Ok(Read { size, read, found: Some(at + byte as u64) });
            }
            at += n as u64;
        }
    }
    Ok(Read { size, read, found: None })
}

/// Where a disk is read that is not read whole: both its ends; a window at each place where ext4, xfs
/// and btrfs keep copies of what describes them, far from their start, for one that begins in the
/// disk's first 4 MiB (the partition table in front of it may be gone); and 512 places evenly
/// across. In order, and none twice.
fn places(size: u64) -> Vec<Range<u64>> {
    // btrfs: the copies of its superblock.
    let mut starts = vec![64 * MIB, 256 * GIB];
    // ext4 with blocks of 4 KiB: a copy of the superblock at groups 1 and the powers of 3, 5 and 7,
    // of 128 MiB each, and the bitmaps of each 16 groups.
    for base in [3, 5, 7] {
        starts.extend(std::iter::successors(Some(1u64), |g| g.checked_mul(base)).map(|g| g.saturating_mul(128 * MIB)).take_while(|at| *at < size));
    }
    starts.extend((1..=16).map(|n| n * 2 * GIB));
    let window = |at: u64| at..at + AT_ONCE;
    let mut all: Vec<Range<u64>> = starts.into_iter().map(window).collect();
    if size >= 4 * TIB {
        // xfs: each of its allocation groups begins with a copy of the superblock: every TiB, or, on a
        // smaller disk, every quarter of the file system.
        all.extend((1..=size / TIB).map(|n| window(n * TIB)));
    } else {
        all.extend((1..=3).map(|n| n * size / 4 / MIB * MIB).map(|at| at - AT_ONCE..at + AT_ONCE));
    }
    let step = size / 513;
    all.extend((1..=512).map(|n| n * step..n * step + (64 << 10)));
    all.extend([0..END, size - END..size]);
    all.sort_by_key(|r| r.start);
    let mut places: Vec<Range<u64>> = Vec::new();
    for r in all {
        let r = r.start.min(size)..r.end.min(size);
        match places.last_mut() {
            Some(last) if r.start <= last.end => last.end = last.end.max(r.end),
            _ if r.is_empty() => {}
            _ => places.push(r),
        }
    }
    places
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_large_disk_is_read_at_its_ends_and_where_file_systems_keep_their_copies() {
        for size in [17 * GIB, 500 * GIB + 512, 8 * TIB] {
            let places = places(size);
            let read: u64 = places.iter().map(|r| r.end - r.start).sum();
            let has = |at: u64| places.iter().any(|r| r.contains(&at));
            assert!(places.windows(2).all(|w| w[0].end < w[1].start), "in order, and apart");
            assert!(places.iter().all(|r| r.start < r.end && r.end <= size));
            // The second superblock of an ext4 that began at 1 MiB.
            assert!(has(0) && has(END - 1) && has(size - 1) && has(129 * MIB) && has(size / 4) && read < GIB, "{size}: {read}");
        }
    }
}
