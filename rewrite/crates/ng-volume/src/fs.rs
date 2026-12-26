//! The file system on a volume: its superblock, its mount, and the folder in it that an instance
//! gets.

use rustix::fs::{StatVfsMountFlags, statvfs, syncfs};
use rustix::io::Errno;
use rustix::mount::{UnmountFlags, unmount as take_off};
use std::fs::{self, DirBuilder, File};
use std::io::{self, ErrorKind};
use std::os::unix::fs::{DirBuilderExt, FileExt, MetadataExt, chown};
use std::path::{Path, PathBuf};
use std::thread::sleep;
use std::time::Duration;

/// ADR 0006. What the application has synced is on the disk after a power cut, and a file system
/// that finds an error writes nothing more.
pub const OPTIONS: &str = "rw,nosuid,nodev,noatime,data=ordered,barrier=1,errors=remount-ro";
/// A snapshot, which only a backup reads.
pub const READ_ONLY: &str = "ro,nosuid,nodev,noexec,noatime";
/// The folder in the file system that an instance gets. Beside it is `lost+found`, which would keep
/// a program from taking the folder for an empty one.
const DATA: &str = "data";

/// What a superblock says.
pub struct On {
    pub uuid: String,
    /// The kernel has found an error in it, and nobody has repaired it since.
    pub failed: bool,
}

/// The ext4 file system on a device, by its superblock. None: there is none.
pub fn look(device: &Path) -> io::Result<Option<On>> {
    let mut s = [0; 1024];
    File::open(device)?.read_exact_at(&mut s, 1024)?;
    let u16 = |at: usize| u16::from_le_bytes([s[at], s[at + 1]]);
    if u16(0x38) != 0xef53 {
        return Ok(None);
    }
    let hex: String = s[0x68..0x78].iter().map(|b| format!("{b:02x}")).collect();
    let uuid = [&hex[..8], &hex[8..12], &hex[12..16], &hex[16..20], &hex[20..]].join("-");
    // `s_state`, where 2 is "errors detected", and `s_error_count`.
    Ok(Some(On { uuid, failed: u16(0x3a) & 2 != 0 || s[0x194..0x198] != [0; 4] }))
}

/// Tries again for a while what fails since something has not quite gone.
fn patiently(mut op: impl FnMut() -> io::Result<()>) -> io::Result<()> {
    for _ in 0..200 {
        match op() {
            Err(e) if e.kind() == ErrorKind::ResourceBusy => sleep(Duration::from_millis(10)),
            done => return done,
        }
    }
    op()
}

pub fn make_point(at: &Path) -> io::Result<()> {
    DirBuilder::new().recursive(true).mode(0o700).create(at)
}

pub fn is_mounted(at: &Path) -> bool {
    let of = |p: &Path| fs::symlink_metadata(p).map(|m| m.dev()).ok();
    at.parent().is_some_and(|above| of(at).is_some() && of(at) != of(above))
}

/// Takes the mount off, if there is one, and its folder.
pub fn unmount(at: &Path) -> io::Result<()> {
    patiently(|| match take_off(at, UnmountFlags::empty()) {
        // Not a mount, or not any more.
        Ok(()) | Err(Errno::INVAL | Errno::NOENT) => Ok(()),
        Err(e) => Err(e.into()),
    })?;
    match fs::remove_dir(at) {
        Err(e) if e.kind() != ErrorKind::NotFound => Err(e),
        Ok(()) | Err(_) => Ok(()),
    }
}

/// Makes the folder of the data in a new file system. It is on the disk once this returns.
pub fn make_data(at: &Path) -> io::Result<()> {
    DirBuilder::new().mode(0o755).create(at.join(DATA))?;
    flush(at)
}

/// The folder of the data. As long as it is empty it belongs to whoever starts with it; the owner of
/// one that holds something is never changed.
pub fn give_data(at: &Path, uid: u32, gid: u32) -> io::Result<PathBuf> {
    let data = data(at)?;
    if fs::read_dir(&data)?.next().is_none() {
        chown(&data, Some(uid), Some(gid))?;
    }
    Ok(data)
}

/// The folder of the data, which is one.
pub fn data(at: &Path) -> io::Result<PathBuf> {
    let data = at.join(DATA);
    // What was put back onto the device by hand may be anything, and this is a path that root opens.
    if !fs::symlink_metadata(&data)?.is_dir() {
        return Err(io::Error::other(format!("{DATA} is no folder")));
    }
    Ok(data)
}

/// Writes all that the file system mounted here has not written yet.
pub fn flush(at: &Path) -> io::Result<()> {
    Ok(syncfs(File::open(at)?)?)
}

/// Why the file system mounted here is not to be trusted any more. By the kernel's count of errors:
/// one that writes nothing more may still be called writable.
pub fn failing(at: &Path) -> Option<String> {
    let look = || -> io::Result<Option<String>> {
        let device = fs::symlink_metadata(at)?.dev();
        let device = format!("/sys/dev/block/{}:{}", rustix::fs::major(device), rustix::fs::minor(device));
        let name = fs::canonicalize(device)?.file_name().map(PathBuf::from).unwrap_or_default();
        let errors = fs::read_to_string(Path::new("/sys/fs/ext4").join(name).join("errors_count"))?;
        if errors.trim() != "0" {
            return Ok(Some(format!("its file system has recorded {} errors", errors.trim())));
        }
        let read_only = statvfs(at)?.f_flag.contains(StatVfsMountFlags::RDONLY);
        Ok(read_only.then(|| "its file system went read-only".to_owned()))
    };
    look().unwrap_or_else(|e| Some(format!("its file system cannot be asked: {e}")))
}
