//! Where everything of ours is on a machine (PLAN.md, section 1), and how a file gets there.

use rustix::fs::fchown;
use rustix::process::{Gid, Uid};
use std::fs::{self, File, OpenOptions};
use std::io::{self, Write};
use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};
use std::path::Path;
use std::process::Command;

pub const COMMAND: &str = "/usr/local/bin/nextgen";
/// Below it, `b/N` is a bundle's programs, by its number, and `r/HASH` a runtime, by what is in it.
pub const PROGRAMS: &str = "/usr/local/lib/nextgen";
pub const BUNDLES: &str = "/usr/local/lib/nextgen/b";
pub const RUNTIMES: &str = "/usr/local/lib/nextgen/r";
/// Links to a bundle. Two, since a raise takes the control plane over first, and then the node.
pub const OF_SERVER: &str = "/usr/local/lib/nextgen/server";
pub const OF_NODE: &str = "/usr/local/lib/nextgen/node";
pub const UNITS: &str = "/etc/systemd/system";
pub const ETC: &str = "/etc/nextgen";
pub const STATE: &str = "/var/lib/nextgen";
pub const NODE: &str = "/var/lib/nextgen/node";
/// Which node of which cluster this machine is, as the agent keeps it.
pub const IDENTITY: &str = "/var/lib/nextgen/node/identity";
/// The volume group's disk, where that is a file.
pub const VOLUMES: &str = "/var/lib/nextgen/node/volumes.img";
pub const RUN: &str = "/run/nextgen";
/// The process ID of an agent that has a session, for as long as it has it.
pub const SESSION: &str = "/run/nextgen/session";
/// There from before an agent holds a volume still for a backup until nothing is held and its timer is
/// gone (`ng_volume::freeze`).
pub const FREEZE: &str = "/run/nextgen/backup/freeze";
pub const SLICE: &str = "/sys/fs/cgroup/nextgen.slice";

/// The control plane's, whose files in `ETC` are its own.
pub const USER: &str = "nextgen";
pub const ROOT_KEY: &str = "/etc/nextgen/root-key";
pub const TOKENS: &str = "/etc/nextgen/tokens";
/// What `nextgen-server` starts with, and whose cluster this is.
pub const CLUSTER: &str = "/etc/nextgen/cluster";
/// What `nextgen-agent` starts with.
pub const AGENT: &str = "/etc/nextgen/agent";
/// The join file, for as long as the node has not joined.
pub const JOIN: &str = "/etc/nextgen/join";
/// The first changeset, once it is applied.
pub const FIRST: &str = "/etc/nextgen/first-changeset.json";
/// The disks of the volume group that a purge is removing, until each is cleared.
pub const CLEARING: &str = "/etc/nextgen/clearing";
pub const STORE: &str = "/var/lib/nextgen/store";
pub const VALUES: &str = "/var/lib/nextgen/store.secrets";
/// The raise that is open.
pub const RAISE: &str = "/var/lib/nextgen/raise.json";
/// What a raise copied of the store and the secrets, to put back.
pub const BEFORE: &str = "/var/lib/nextgen/before";
/// The copy of that copy, which the new control plane judges as its own user.
pub const JUDGED: &str = "/var/lib/nextgen/judged";

/// The volume group of a node that keeps volumes.
pub const GROUP: &str = "nextgen";

pub fn named(path: &Path) -> impl Fn(io::Error) -> String {
    move |e| format!("{}: {e}", path.display())
}

/// Puts a file there, whole or not at all, and on the disk when this returns. `owner`: None is root.
pub fn put(path: impl AsRef<Path>, bytes: &[u8], mode: u32, owner: Option<(u32, u32)>) -> Result<(), String> {
    let path = path.as_ref();
    let folder = path.parent().unwrap_or(Path::new("/"));
    let mut new = path.as_os_str().to_owned();
    new.push(".new");
    let new = Path::new(&new);
    let put = || {
        // One left by a run that was cut off.
        match fs::remove_file(new) {
            Err(e) if e.kind() != io::ErrorKind::NotFound => return Err(e),
            Ok(()) | Err(_) => {}
        }
        let mut f = OpenOptions::new().write(true).create_new(true).mode(0o600).open(new)?;
        f.write_all(bytes)?;
        if let Some((uid, gid)) = owner {
            fchown(&f, Some(Uid::from_raw(uid)), Some(Gid::from_raw(gid)))?;
        }
        f.set_permissions(fs::Permissions::from_mode(mode))?;
        f.sync_all()?;
        fs::rename(new, path)?;
        File::open(folder)?.sync_all()
    };
    put().map_err(named(path))
}

/// Points a link at a file or a folder, at once and on the disk when this returns.
pub fn link(path: &str, to: &str) -> Result<(), String> {
    if fs::read_link(path).is_ok_and(|now| now == Path::new(to)) {
        return Ok(());
    }
    let new = format!("{path}.new");
    let put = || {
        match fs::remove_file(&new) {
            Err(e) if e.kind() != io::ErrorKind::NotFound => return Err(e),
            Ok(()) | Err(_) => {}
        }
        std::os::unix::fs::symlink(to, &new)?;
        fs::rename(&new, path)?;
        File::open(Path::new(path).parent().unwrap_or(Path::new("/")))?.sync_all()
    };
    put().map_err(named(Path::new(path)))
}

/// Makes a folder that everyone may enter, where there is none.
pub fn folder(path: &str) -> Result<(), String> {
    let path = Path::new(path);
    if path.is_dir() {
        return Ok(());
    }
    fs::create_dir_all(path).and_then(|()| fs::set_permissions(path, fs::Permissions::from_mode(0o755))).map_err(named(path))
}

/// The value of a line `NAME=value`.
pub fn setting(file: &str, name: &str) -> Option<String> {
    let text = fs::read_to_string(file).ok()?;
    text.lines().find_map(|l| l.strip_prefix(name)?.strip_prefix('=').map(|v| v.trim().to_owned()))
}

/// Runs a program to its end. What it said goes with a failure. A name is that of the system's own
/// program, whatever the caller's variables say, and it speaks the words that are read here. It has no
/// input: whatever it would ask is not answered.
pub fn run(name: &str, args: &[&str]) -> Result<String, String> {
    let own = [("PATH", "/usr/sbin:/usr/bin:/sbin:/bin"), ("LC_ALL", "C")];
    let out = Command::new(name).args(args).env_clear().envs(own).output().map_err(|e| format!("{name}: {e}"))?;
    if out.status.success() {
        return Ok(String::from_utf8_lossy(&out.stdout).trim().to_owned());
    }
    let said = String::from_utf8_lossy(&out.stderr).into_owned() + &String::from_utf8_lossy(&out.stdout);
    Err(format!("{name} {} ended with {}: {}", args.first().unwrap_or(&""), out.status.code().unwrap_or(-1), said.trim()))
}

/// Whether the group of the control plane's user is there.
pub fn has_group() -> bool {
    fs::read_to_string("/etc/group").is_ok_and(|all| all.lines().any(|l| l.split(':').next() == Some(USER)))
}

/// The user of the control plane, as `/etc/passwd` has them: their number and their group's.
pub fn user() -> Option<(u32, u32)> {
    let all = fs::read_to_string("/etc/passwd").ok()?;
    let line: Vec<&str> = all.lines().map(|l| l.split(':').collect::<Vec<_>>()).find(|f| f.first() == Some(&USER))?;
    Some((line.get(2)?.parse().ok()?, line.get(3)?.parse().ok()?))
}
