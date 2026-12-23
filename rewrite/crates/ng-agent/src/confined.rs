//! Programs of ours that hold no privilege, `ng-fetch` and `ng-edge`, as the agent starts them: a
//! user of the program's own, one folder to stand in, a cgroup with its limits, nothing of the
//! agent's environment, and no way to gain anything.
//!
//! The agent starts itself with [`WORD`] first; that process gives up what it has and becomes the
//! program. The program's folder may lie below one that only root enters: it stands in it, and can
//! reach what is above by no name.

use ng_sandbox::{Cpu, group};
use rustix::fs::{Mode, OFlags, openat};
use rustix::io::Errno;
use rustix::process::{Gid, Resource, Rlimit, Uid, setrlimit, setsid, umask};
use rustix::thread::{
    CapabilitySet, remove_capability_from_bounding_set, set_no_new_privs, set_thread_groups, set_thread_res_gid, set_thread_res_uid,
};
use std::convert::Infallible;
use std::ffi::OsString;
use std::fs::{self, File};
use std::io::Write;
use std::num::NonZeroU32;
use std::os::unix::fs::{DirBuilderExt, MetadataExt, chown};
use std::os::unix::process::CommandExt;
use std::path::Path;
use std::process::Command;

/// The first argument of an agent that is to become another program.
pub const WORD: &str = "confined";

/// The numbers of these programs' users, just below those of the instances. They have no name on the
/// node, so nothing has to be made for them, and no file of the node is theirs.
const USERS: u32 = ng_sandbox::UserRange::FIRST - 100;

/// The user of the gateway.
pub const EDGE: u32 = USERS;

/// The user of the fetcher at this place: no two run as one, so none can reach another's files.
pub const fn fetcher(slot: u32) -> u32 {
    USERS + 1 + slot
}

/// How one is held.
pub struct Confined<'a> {
    /// Its cgroup's name. It is made new here: whoever starts it ended the one before.
    pub group: &'a str,
    pub user: u32,
    pub folder: &'a Path,
    pub memory: u64,
    pub processes: u32,
    pub weight: NonZeroU32,
    /// Files it may hold open.
    pub files: u32,
    /// Whether the kernel ends it before anything else when the node has no memory left.
    pub ends_first: bool,
    pub network: bool,
}

/// A new folder of that user's, where there was one or not.
pub fn folder(at: &Path, user: u32) -> std::io::Result<()> {
    match fs::remove_dir_all(at) {
        Err(e) if e.kind() != std::io::ErrorKind::NotFound => return Err(e),
        Ok(()) | Err(_) => {}
    }
    fs::DirBuilder::new().mode(0o700).create(at)?;
    chown(at, Some(user), Some(user))
}

impl Confined<'_> {
    /// The command that becomes `program`, one of the bundle's.
    pub fn command(&self, programs: &Path, program: &str, args: &[&str]) -> std::io::Result<Command> {
        group::make(self.group, self.memory, self.processes, Cpu { weight: self.weight, most: None })?;
        let me = std::env::current_exe()?;
        let mut c = if self.network {
            Command::new(me)
        } else {
            let mut c = Command::new("unshare");
            c.arg("--net").arg("--").arg(me);
            c
        };
        let made = fs::metadata(group::path(self.group))?.ino();
        c.arg(WORD).arg(group::path(self.group)).arg(made.to_string()).arg(self.user.to_string()).arg(self.files.to_string());
        c.arg(if self.ends_first { "1000" } else { "0" }).arg(self.folder);
        c.arg(programs.join(program)).args(args);
        // The bundle's programs before the system's: of `mkfs.erofs` the system's is too old.
        c.env_clear().env("PATH", format!("{}:/usr/sbin:/usr/bin:/sbin:/bin", programs.display()));
        Ok(c)
    }
}

/// What the new process does, with the arguments after [`WORD`]. It returns only when it could not.
pub fn enter(args: impl Iterator<Item = OsString>) -> Result<Infallible, String> {
    let args: Vec<OsString> = args.collect();
    let [group, made, user, files, score, folder, program, args @ ..] = args.as_slice() else {
        return Err("confined GROUP NUMBER USER FILES SCORE FOLDER PROGRAM ARGUMENT...".to_owned());
    };
    let number = |text: &OsString| text.to_str().and_then(|t| t.parse::<u32>().ok()).ok_or_else(|| format!("{text:?} is no number"));
    let (user, files) = (number(user)?, number(files)?);
    let not = |what: &'static str| move |e: Errno| format!("{what}: {e}");

    // The cgroup it was started for and no later one of the same name. An agent that starts removes
    // that cgroup, so a process that one before had just started ends here.
    let cgroup = |e: std::io::Error| format!("its cgroup: {e}");
    let group = File::open(group).map_err(cgroup)?;
    if made.to_str() != Some(&group.metadata().map_err(cgroup)?.ino().to_string()) {
        return Err("its cgroup is gone".to_owned());
    }
    let within = openat(&group, "cgroup.procs", OFlags::WRONLY | OFlags::CLOEXEC, Mode::empty()).map_err(not("its cgroup"))?;
    File::from(within).write_all(b"0").map_err(cgroup)?;
    fs::write("/proc/self/oom_score_adj", score.as_encoded_bytes()).map_err(|e| format!("its place when memory runs out: {e}"))?;
    // Nothing that ends the agent's session ends it.
    setsid().map_err(not("a session of its own"))?;
    std::env::set_current_dir(folder).map_err(|e| format!("its folder: {e}"))?;
    umask(Mode::from_raw_mode(0o077));
    setrlimit(Resource::Nofile, Rlimit { current: Some(files.into()), maximum: Some(files.into()) }).map_err(not("its open files"))?;
    // At one byte the kernel starts no program for a core either.
    setrlimit(Resource::Core, Rlimit { current: Some(1), maximum: Some(1) }).map_err(not("its core files"))?;
    for capability in CapabilitySet::all().iter() {
        match remove_capability_from_bounding_set(capability) {
            // This kernel has no such capability.
            Ok(()) | Err(Errno::INVAL) => {}
            Err(e) => return Err(format!("the bounding set: {e}")),
        }
    }
    let (uid, gid) = (Uid::from_raw(user), Gid::from_raw(user));
    set_thread_groups(&[]).map_err(not("its groups"))?;
    set_thread_res_gid(gid, gid, gid).map_err(not("its group"))?;
    // From root to another user, every capability goes with it.
    set_thread_res_uid(uid, uid, uid).map_err(not("its user"))?;
    set_no_new_privs(true).map_err(not("giving up new privileges"))?;
    Err(format!("{}: {}", program.display(), Command::new(program).args(args).exec()))
}
