//! A copy of a tree of files that can be put back, byte for byte, and is known to be the same.

use crate::hex;
use ng_crypto::Sha256;
use std::collections::BTreeMap;
use std::fs::{self, DirBuilder, File, OpenOptions};
use std::io::{self, Read, Write};
use std::os::unix::fs::{DirBuilderExt, MetadataExt, OpenOptionsExt, PermissionsExt, chown};
use std::path::{Path, PathBuf};

/// The SHA-256 of each file, by its path in the tree.
pub type Sums = BTreeMap<PathBuf, String>;

/// What `mkfs.ext4` makes at the top of a disk. A store that has a disk of its own has it, and it is
/// the disk's.
const THE_DISKS: &str = "lost+found";

/// The files of a tree and their bytes.
pub fn size(tree: &Path) -> Result<u64, String> {
    let mut bytes = 0;
    each(tree, Path::new(""), &mut |_, at, is_folder| {
        bytes += if is_folder { 4096 } else { fs::metadata(at)?.len().next_multiple_of(4096) };
        Ok(())
    })?;
    Ok(bytes)
}

/// Every file and folder below the tree, a folder before what is in it.
fn each(tree: &Path, below: &Path, f: &mut dyn FnMut(&Path, &Path, bool) -> io::Result<()>) -> Result<(), String> {
    let at = tree.join(below);
    let not = |path: &Path, e: io::Error| format!("{}: {e}", path.display());
    let mut all = fs::read_dir(&at).and_then(|d| d.collect::<Result<Vec<_>, _>>()).map_err(|e| not(&at, e))?;
    all.sort_by_key(|e| e.file_name());
    for entry in all.into_iter().filter(|e| e.file_name() != THE_DISKS) {
        let (path, name) = (entry.path(), below.join(entry.file_name()));
        let is = entry.file_type().map_err(|e| not(&path, e))?;
        if !is.is_dir() && !is.is_file() {
            return Err(format!("{} is no file and no folder", path.display()));
        }
        f(&name, &path, is.is_dir()).map_err(|e| not(&path, e))?;
        if is.is_dir() {
            each(tree, &name, f)?;
        }
    }
    Ok(())
}

fn sum(mut file: File, mut also: impl FnMut(&[u8]) -> io::Result<()>) -> io::Result<String> {
    let (mut sum, mut part) = (Sha256::default(), vec![0; 1 << 20]);
    loop {
        match file.read(&mut part)? {
            0 => return Ok(hex(&sum.finish())),
            n => {
                sum.update(&part[..n]);
                also(&part[..n])?;
            }
        }
    }
}

/// The sums of what is in a tree now.
pub fn sums(tree: &Path) -> Result<Sums, String> {
    let mut all = Sums::new();
    each(tree, Path::new(""), &mut |name, at, is_folder| {
        if !is_folder {
            all.insert(name.to_owned(), sum(File::open(at)?, |_| Ok(()))?);
        }
        Ok(())
    })?;
    Ok(all)
}

/// Copies what is in a tree into a folder that is there and is empty, each file and folder with its
/// owner and its mode, or all of them `owner`'s. When it returns all is on the disk, and the copy was
/// read again and is the same.
pub fn tree(from: &Path, to: &Path, owner: Option<(u32, u32)>) -> Result<Sums, String> {
    let (mut all, mut folders) = (Sums::new(), vec![to.to_owned()]);
    each(from, Path::new(""), &mut |name, at, is_folder| {
        let (new, was) = (to.join(name), fs::metadata(at)?);
        let (uid, gid) = owner.unwrap_or((was.uid(), was.gid()));
        if is_folder {
            DirBuilder::new().mode(0o700).create(&new)?;
            folders.push(new.clone());
        } else {
            let mut f = OpenOptions::new().write(true).create_new(true).mode(0o600).open(&new)?;
            all.insert(name.to_owned(), sum(File::open(at)?, |part| f.write_all(part))?);
            f.sync_all()?;
        }
        chown(&new, Some(uid), Some(gid))?;
        fs::set_permissions(&new, fs::Permissions::from_mode(was.mode() & 0o7777))
    })?;
    // The deepest first: each name is there once its folder is on the disk.
    for folder in folders.iter().rev() {
        File::open(folder).and_then(|f| f.sync_all()).map_err(|e| format!("{}: {e}", folder.display()))?;
    }
    if sums(to)? != all {
        return Err(format!("the copy of {} at {} is not the same: the disk does not keep what it is given", from.display(), to.display()));
    }
    Ok(all)
}

/// Removes what is in a folder, and not the folder, which may be a disk of its own.
pub fn empty(folder: &Path) -> Result<(), String> {
    let not = |e: io::Error| format!("{}: {e}", folder.display());
    for entry in fs::read_dir(folder).map_err(not)? {
        let entry = entry.map_err(not)?;
        if entry.file_name() == THE_DISKS {
            continue;
        }
        let path = entry.path();
        let gone = if entry.file_type().map_err(not)?.is_dir() { fs::remove_dir_all(&path) } else { fs::remove_file(&path) };
        gone.map_err(|e| format!("{}: {e}", path.display()))?;
    }
    File::open(folder).and_then(|f| f.sync_all()).map_err(not)
}
