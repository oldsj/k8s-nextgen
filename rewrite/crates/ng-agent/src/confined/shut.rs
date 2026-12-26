//! A place for `restic`, which reads or writes what an application wrote and talks to the backup target.
//! The files belong to whatever users the application has, so it has capabilities: one to read them
//! ([`READS`]), others to write them ([`WRITES`]). With those it can open every file that it sees. So it
//! sees a root of its own with nothing in it but what it is given: no other volume, no file of the node,
//! no process.
//!
//! **The capability to read opens a file by its handle too**, in every file system of which one mount is
//! seen, and the program and its cache lie on the node's own disk. A filter refuses that call, and the
//! ways around it: a Unix socket, over which another process could hand in a descriptor, and `io_uring`,
//! whose calls no filter sees.

use super::{bound, become_user, join, number};
use ng_confine::{Calls, is};
use ng_sandbox::{Cpu, group};
use rustix::fs::{Mode, chmod};
use rustix::io::Errno;
use rustix::mount::{MountFlags, UnmountFlags, mount, mount_bind, mount_remount, unmount};
use rustix::process::{chdir, pivot_root, setsid};
use rustix::thread::{CapabilitySet, CapabilitySets, configure_capability_in_ambient_set, set_capabilities, set_keep_capabilities, set_no_new_privs};
use std::collections::BTreeMap;
use std::convert::Infallible;
use std::ffi::OsString;
use std::fs;
use std::io::Read;
use std::num::NonZeroU32;
use std::os::unix::fs::{MetadataExt, chown};
use std::os::unix::process::CommandExt;
use std::path::Path;
use std::process::{Command, exit};

/// The first argument after that of the confined.
pub(super) const WORD: &str = "shut";
/// How this program ends if it could not become the other: that one has no such end.
const NOT_STARTED: i32 = 125;

/// For any user, to read whatever it sees.
pub const READS: CapabilitySet = CapabilitySet::DAC_READ_SEARCH;
/// For user 0, to give each file its owner, its mode with the setgid bit, its attributes and its times,
/// and to write into a folder that is somebody's. As another user `restic` passes over what it could not
/// set, and ends well.
pub const WRITES: CapabilitySet =
    CapabilitySet::CHOWN.union(CapabilitySet::FOWNER).union(CapabilitySet::FSETID).union(CapabilitySet::DAC_OVERRIDE).union(CapabilitySet::SETFCAP);

/// What is done with a place in its root. The first is the program's.
const RUNS: &str = "runs";
const WRITTEN: &str = "written";
const READ: &str = "read";

/// How one is held. It has the node's network.
pub struct Shut<'a> {
    /// Its cgroup's name. It is made new here: whoever starts it ended the one before.
    pub group: &'a str,
    pub user: u32,
    /// The capabilities that it has. No others can come to it.
    pub may: CapabilitySet,
    pub memory: u64,
    pub processes: u32,
    pub weight: NonZeroU32,
    pub files: u32,
    /// An empty folder, over which its root is made. Nobody else sees that.
    pub root: &'a Path,
    /// The program, the folders in which it may write, and one that it only reads, with their places in
    /// its root.
    pub program: (&'a Path, &'static str),
    pub writes: &'a [(&'a Path, &'static str)],
    pub reads: Option<(&'a Path, &'static str)>,
}

impl Shut<'_> {
    /// The command that becomes the program. Its input is what [`files`] makes, and those files are
    /// there when it starts: in memory that is never swapped, and in no argument.
    pub fn command(&self, env: &[(&str, &str)], args: &[String]) -> std::io::Result<Command> {
        group::make(self.group, self.memory, self.processes, Cpu { weight: self.weight, most: None })?;
        let made = fs::metadata(group::path(self.group))?.ino();
        let mut c = Command::new("ionice");
        // The last of those that share a disk.
        c.args(["-c", "2", "-n", "7", "unshare", "--mount", "--ipc", "--pid", "--fork", "--propagation", "private", "--"]);
        c.arg(std::env::current_exe()?).arg(super::WORD).arg(WORD);
        c.arg(group::path(self.group)).args([made.to_string(), self.user.to_string(), self.files.to_string(), self.may.bits().to_string()]).arg(self.root);
        let writes = self.writes.iter().map(|w| (*w, WRITTEN));
        for ((from, to), how) in [(self.program, RUNS)].into_iter().chain(writes).chain(self.reads.map(|r| (r, READ))) {
            c.arg(from).args([to, how]);
        }
        c.arg("--").args(args);
        c.env_clear().env("PATH", "/usr/sbin:/usr/bin:/sbin:/bin").envs(env.iter().copied());
        Ok(c)
    }
}

/// The input of such a program: the files of its root by their paths, each with what it holds.
pub fn files(all: &BTreeMap<&str, String>) -> std::io::Result<Vec<u8>> {
    Ok(serde_json::to_vec(all)?)
}

/// What the new process does. It returns never: how it failed is in its exit too.
pub(super) fn enter(args: &[OsString]) -> Result<Infallible, String> {
    let Err(why) = become_it(args);
    eprintln!("ng-agent: {why}");
    exit(NOT_STARTED)
}

fn become_it(args: &[OsString]) -> Result<Infallible, String> {
    let usage = || "shut GROUP NUMBER USER FILES CAPABILITIES ROOT PROGRAM PLACE runs [FOLDER PLACE written|read]... -- ARGUMENT...".to_owned();
    let (own, args) = args.split_at(args.iter().position(|a| a == "--").ok_or_else(usage)?);
    let [group, made, user, open, may, root, places @ ..] = own else { return Err(usage()) };
    let (user, open) = (number(user)?, number(open)?);
    let may = may.to_str().and_then(|n| CapabilitySet::from_bits(n.parse().ok()?)).filter(|may| [READS, WRITES].contains(may)).ok_or_else(usage)?;
    let not = |what: &'static str| move |e: Errno| format!("{what}: {e}");
    join(group, made)?;
    // The kernel ends it before anything of the node's or of an application's.
    fs::write("/proc/self/oom_score_adj", "1000").map_err(|e| format!("its place when memory runs out: {e}"))?;
    setsid().map_err(not("a session of its own"))?;
    let mut given = Vec::new();
    std::io::stdin().read_to_end(&mut given).map_err(|e| format!("its files: {e}"))?;
    let files: BTreeMap<String, String> = serde_json::from_slice(&given).map_err(|e| format!("its files: {e}"))?;

    let program = places.get(1).ok_or_else(usage)?;
    make_root(Path::new(root), places, &files, user)?;
    bound(open, may)?;
    // Without this its last capabilities would go with the user.
    set_keep_capabilities(true).map_err(not("keeping a capability"))?;
    become_user(user)?;
    set_capabilities(None, CapabilitySets { effective: may, permitted: may, inheritable: may }).map_err(not("its capabilities"))?;
    for one in may.iter() {
        configure_capability_in_ambient_set(one, true).map_err(not("handing them on"))?;
    }
    set_no_new_privs(true).map_err(not("giving up new privileges"))?;
    let unix = || [vec![is(0, libc::AF_UNIX)]];
    let calls = Calls::all_but(&[libc::SYS_open_by_handle_at, libc::SYS_io_uring_setup]);
    calls.when(libc::SYS_socket, unix()).when(libc::SYS_socketpair, unix()).keep()?;
    Err(format!("{}: {}", program.display(), Command::new(program).args(&args[1..]).exec()))
}

/// Makes the root and moves this process there. Nothing of the one before is seen after.
fn make_root(root: &Path, places: &[OsString], files: &BTreeMap<String, String>, user: u32) -> Result<(), String> {
    let not = |what: &'static str| move |e: Errno| format!("{what}: {e}");
    let below = |place: &str| root.join(place.trim_start_matches('/'));
    let whole = files.values().map(String::len).sum::<usize>() * 2 + (1 << 20);
    let options = std::ffi::CString::new(format!("noswap,mode=0755,size={whole}")).map_err(|e| e.to_string())?;
    let bare = MountFlags::NOSUID | MountFlags::NODEV;
    mount("nextgen", root, "tmpfs", bare | MountFlags::NOEXEC, options.as_c_str()).map_err(not("its root"))?;
    for (place, holds) in files {
        let (at, words) = (below(place), |e: std::io::Error| format!("{place}: {e}"));
        if let Some(folder) = at.parent() {
            fs::create_dir_all(folder).map_err(words)?;
            open_to_all(folder)?;
        }
        fs::write(&at, holds).and_then(|()| chown(&at, Some(user), Some(user))).map_err(words)?;
        chmod(&at, Mode::from_raw_mode(0o400)).map_err(not("one of its files"))?;
    }
    let (places, _) = places.as_chunks::<3>();
    for [from, to, how] in places {
        let words = |e: std::io::Error| format!("{}: {e}", from.display());
        let at = below(to.to_str().ok_or("a place that is no text")?);
        if fs::metadata(from).map_err(words)?.is_dir() {
            fs::create_dir_all(&at).map_err(words)?;
        } else {
            fs::write(&at, "").map_err(words)?;
        }
        open_to_all(&at)?;
        mount_bind(from, &at).map_err(|e| words(e.into()))?;
        let how = match how.to_str() {
            Some(RUNS) => bare | MountFlags::RDONLY,
            Some(WRITTEN) => bare | MountFlags::NOEXEC,
            _ => bare | MountFlags::NOEXEC | MountFlags::RDONLY,
        };
        mount_remount(&at, MountFlags::BIND | how, "").map_err(|e| words(e.into()))?;
    }
    mount_remount(root, MountFlags::BIND | bare | MountFlags::NOEXEC | MountFlags::RDONLY, "").map_err(not("its root"))?;
    chdir(root).map_err(not("its root"))?;
    // The old root comes to lie on the new one, and is taken off that, with all that is below it.
    pivot_root(".", ".").map_err(not("its root"))?;
    unmount(".", UnmountFlags::DETACH).map_err(not("the root before"))?;
    chdir("/").map_err(not("its root"))
}

/// The umask is the agent's, and the program is another user.
fn open_to_all(at: &Path) -> Result<(), String> {
    chmod(at, Mode::from_raw_mode(0o755)).map_err(|e| format!("{}: {e}", at.display()))
}
