//! One execution on a node: its OCI spec, `runsc`, its cgroup, its user range, its records and its
//! output (ADR 0013). Plain blocking calls, each safe to repeat; the agent calls them from one
//! worker for each instance.
//!
//! An execution is a folder under `STATE/x`, named by its identity, made whole with its record
//! before anything runs. What can be true of one, whoever was killed when:
//!
//! - its supervisor lives: it holds the folder's lock. It is running, or about to;
//! - no supervisor, and an `end`: it ended so;
//! - no supervisor, no `end`, and `begun`: the supervisor was lost, and the status with it. What it
//!   left running is ended here;
//! - none of the three: nothing of it ever ran, and the folder is removed as if it never was.
//!
//! A record that this release cannot read says of nothing how it may run, so the execution is
//! ended and its folder removed: none is left with nobody watching it.
//!
//! What a gVisor process can write, were it taken, is on the execution's own filesystem, mounted at
//! `f` in its folder: the overlay's file, `runsc`'s log and no more. Only root makes names there. All
//! else in the folder is written and read by root alone. So of what root opens once the application
//! runs, one file is within its reach, `f/hosts`, and that is opened beneath the folder and
//! through no symbolic link.
//!
//! A secret's value is never on a disk. It is in [`Dirs::private`], a filesystem in memory that is
//! never swapped: the spec, which names the variables, for as long as `runsc` reads it; `runsc`'s own
//! state, which repeats the spec; and the files of secrets.
#![forbid(unsafe_code)]

pub mod group;
mod output;
mod place;
mod spec;

use ng_model::Id;
use ng_nodeproto::bounded::{Detail, Secret, UpTo};
use ng_nodeproto::v1::{ExecId, Exit, Fault, Instance, MAX_USER, OutputFrom, Reason, Room, SecretField, Tool, User, Variable};
use place::{Life, Over, Place};
use rustix::event::{PollFd, PollFlags, Timespec, poll};
use std::collections::BTreeSet;
use std::fs::{self, File, OpenOptions};
use std::io::{Read, Write};
use std::num::NonZeroU32;
use std::os::fd::OwnedFd;
use std::os::unix::fs::{DirBuilderExt, FileExt, OpenOptionsExt, PermissionsExt, chown, fchown};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::{Mutex, PoisonError};
use std::time::Duration;

/// How long a start may take before it is given up.
const START_WITHIN: Duration = Duration::from_secs(60);
/// The seconds a tool has. `timeout` ends it then, also when the agent that started it is gone.
const TOOL_WITHIN: &str = "60";
/// How long what is told to end at once has for it, before the kernel ends it.
const KILL_WITHIN: Duration = Duration::from_secs(5);
/// The part of an execution's own filesystem past its overlay: an eighth, so that the
/// application meets gVisor's limit first.
const BESIDE_OVERLAY: u64 = 8;
/// The least such a filesystem has beside the overlay and the declared files: what ext4 keeps for
/// itself on a small one.
const LEAST_BESIDE: u64 = 2 << 20;
/// A block of it: what a small file takes.
const BLOCK: u64 = 4096;
/// One part in so many of the state's disk stays free: neither an image nor an execution takes it. On
/// a full disk no end can be written down, and a server beside the agent halts.
const FLOOR: u64 = 20;
/// The most that all secrets and `runsc`'s states on a node take of its memory: the greater of this
/// and of one part in so many of what the node offers. An instance is charged 104 MiB or more, and at
/// most two executions of it are there at once, each with at most 2 MiB here (ADR 0029), so what a
/// node is given fits.
const PRIVATE_LEAST: u64 = 256 << 20;
const PRIVATE_PART: u64 = 16;
/// Where the files of secrets are inside, and nothing else is.
pub const SECRETS: &str = "/run/secrets";

/// Where this node keeps things. The same folders in every call.
#[derive(Clone, Debug)]
pub struct Dirs {
    /// Kept over a restart: records, output, overlays.
    pub state: PathBuf,
    /// Gone at a restart: sockets, and [`Dirs::private`].
    pub run: PathBuf,
    /// The bundle's programs, for whoever keeps a node.
    pub programs: PathBuf,
    /// `runsc`, its helpers and `ng-super`, for what is started from now on. What runs already has the
    /// folder that its record names.
    pub runtime: PathBuf,
}

impl Dirs {
    /// The only place for a secret's value: memory that is never swapped, which only root enters.
    /// [`make_folders`] mounts it. The name is short, since the path of `runsc`'s socket below it
    /// has to fit in 107 bytes.
    pub fn private(&self) -> PathBuf {
        self.run.join("s")
    }

    /// The images. Only root enters: one instance's image is nothing to another's fetcher.
    pub fn images(&self) -> PathBuf {
        self.state.join("images")
    }
}

/// The room on a disk.
#[derive(Clone, Copy, Debug)]
pub struct Disk {
    pub free: u64,
    /// What of it stays free ([`FLOOR`]).
    pub floor: u64,
    /// Whether it can hold so few more files that none may be made. Not every filesystem has a limit.
    no_files: bool,
}

impl Disk {
    pub fn of(folder: &Path) -> std::io::Result<Disk> {
        let s = rustix::fs::statvfs(folder)?;
        Ok(Disk { free: s.f_bavail * s.f_frsize, floor: s.f_blocks * s.f_frsize / FLOOR, no_files: s.f_favail < s.f_files / FLOOR })
    }

    /// Whether so much can be taken, and why not.
    pub fn has(self, need: u64) -> Result<(), Fault> {
        if need.saturating_add(self.floor) <= self.free && !self.no_files {
            return Ok(());
        }
        let detail = Detail::new(if self.no_files { "it can hold few more files" } else { "a twentieth of it stays free" });
        Err(Fault { reason: Reason::NoRoom { of: Room::Disk, need, free: self.free.saturating_sub(self.floor) }, detail: Some(detail) })
    }
}

/// Everything one execution is started with. The image's own command, environment and user have
/// been put in where the instance names none.
#[derive(Clone, Debug)]
pub struct Execution {
    pub id: ExecId,
    /// The instance as the node was asked for it. It is in the record, so an agent that starts
    /// knows its address, its ports and its grace before it hears from anyone.
    pub asked: Instance,
    /// The image as one file, and the manifest it is of.
    pub image: PathBuf,
    pub manifest: Option<ng_model::Hash>,
    pub argv: Vec<String>,
    pub env: Vec<Variable>,
    /// Variables whose values are secrets, by the variables' names.
    pub secret_env: Vec<SecretField>,
    /// The folder inside it starts in.
    pub folder: String,
    /// As the application sees it. Past the range's end only where no mount is a volume or a
    /// secret's file: `start` answers `UserRange` otherwise.
    pub user: User,
    /// Other groups it is in.
    pub groups: Vec<UpTo<MAX_USER>>,
    /// The signal that asks it to end.
    pub stop_signal: u8,
    pub range: UserRange,
    pub limits: Limits,
    pub mounts: Vec<Mount>,
    /// The text of its `/etc/hosts`, which [`set_hosts`] changes. Every execution has one: with no
    /// mount at all that goes through gVisor's gofer, a start fails (rule 4).
    pub hosts: String,
    /// The text of its `/etc/resolv.conf`.
    pub resolver: String,
    /// Its network namespace, made by `ng-nodenet`.
    pub netns: PathBuf,
}

/// The 65536 users of the node that an instance's users 0 to 65535 are. No two instances share
/// one, and user 0 inside is no one outside.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct UserRange(u32);

impl UserRange {
    /// The first range starts here, above every user a distribution gives out.
    pub const FIRST: u32 = 1_000_000_000;
    pub const SIZE: u32 = 65_536;

    /// The range at `slot`, counted from 0. `None` when it would pass the last user number that
    /// a signed 32-bit reader takes.
    pub fn at(slot: u32) -> Option<UserRange> {
        let start = slot.checked_mul(UserRange::SIZE)?.checked_add(UserRange::FIRST)?;
        (start <= i32::MAX.cast_unsigned() - UserRange::SIZE).then_some(UserRange(start))
    }

    /// The node's number of the instance's user 0.
    pub fn start(self) -> u32 {
        self.0
    }

    pub fn slot(self) -> u32 {
        (self.0 - UserRange::FIRST) / UserRange::SIZE
    }
}

/// The limits of its own cgroup, all written before anything runs in it, and of its overlay.
#[derive(Clone, Copy, Debug)]
pub struct Limits {
    pub memory: u64,
    pub processes: u32,
    pub cpu: Cpu,
    /// The most bytes it may write outside its volumes.
    pub overlay: u64,
}

#[derive(Clone, Copy, Debug)]
pub struct Cpu {
    /// Its part when others want the CPU too, against theirs: `cpu.weight`, 1 to 10000.
    pub weight: NonZeroU32,
    /// The most it gets when no one else wants it, in thousandths of a CPU. None: all there is.
    pub most: Option<NonZeroU32>,
}

/// What is put into an instance over its image. `to` is a path inside it.
#[derive(Clone, Debug)]
pub enum Mount {
    /// A volume `ng-volume` has mounted, with the range's users mapped, so the numbers on the disk
    /// are the image's own.
    Volume { from: PathBuf, to: String, read_only: bool },
    /// A declared file: the execution gets a copy of `from`. No one inside can write it. One whose
    /// owner is past the range belongs to root inside, and what its owner might do, everyone may: it
    /// is no secret.
    File { from: PathBuf, to: String, owner: User, mode: u32 },
    /// The files of secrets, below [`SECRETS`] and kept in memory: one mount, however many there are.
    /// No one inside can write them.
    Secrets(Vec<Sealed>),
    /// An empty folder in memory, counted in the instance's: a scratch folder, or `/tmp` where the
    /// image's is empty. It always has a size, since without one a full folder ends the instance.
    Memory { to: String, most: u64, owner: User, mode: u16 },
}

impl Mount {
    /// Where it is inside.
    pub fn to(&self) -> &str {
        match self {
            Mount::Volume { to, .. } | Mount::File { to, .. } | Mount::Memory { to, .. } => to,
            Mount::Secrets(_) => SECRETS,
        }
    }
}

/// What of a secret is shown at one path below [`SECRETS`].
#[derive(Clone, Debug)]
pub struct Sealed {
    /// Below it: `db/password`.
    pub to: String,
    pub what: What,
    pub owner: User,
    pub mode: u32,
}

#[derive(Clone, Debug)]
pub enum What {
    /// One field, as a file.
    Field(Secret<0, 65536>),
    /// All of them, as a folder with a file for each.
    Whole(Vec<SecretField>),
}

/// An execution whose supervisor runs.
#[derive(Clone, Debug)]
pub struct Started {
    /// The supervisor's process.
    pub supervisor: u32,
    /// Its cgroup, whose files say its memory and its end.
    pub cgroup: PathBuf,
}

/// How an execution ended, as its supervisor wrote it down.
#[derive(Clone, Debug)]
pub struct EndRecord {
    pub exit: Exit,
    /// It ended after [`note_drained`]: the machine was going down, and not the application.
    pub drained: bool,
    /// By the node's clock, in milliseconds since 1970, UTC.
    pub ended_at_ms: i64,
    pub ran: Duration,
    pub out_of_memory: bool,
    /// A process or a thread of it could not start, since it had as many as it may.
    pub process_limit: bool,
    pub memory_peak: u64,
    /// At most 4 KiB.
    pub last_output: Vec<u8>,
    /// How many ends of this instance just before this one were removed unsent, to keep the
    /// newest 20.
    pub not_kept: u32,
}

/// An execution this machine has a record of, whoever started it.
#[derive(Clone, Debug)]
pub struct Found {
    pub id: ExecId,
    pub asked: Instance,
    /// No other instance may get this range while this is found.
    pub range: UserRange,
    /// The hash of the image it was started from, as `start` was given it.
    pub image: Option<ng_model::Hash>,
    /// The signal that asks it to end.
    pub stop_signal: u8,
    /// The folder of the runtime that it was started with.
    pub runtime: PathBuf,
    /// Whether [`note_ready`] was called for it.
    pub was_ready: bool,
    /// Whether [`note_let_go`] was called for it.
    pub let_go: bool,
    /// None: it has ended, and [`ended`] says how.
    pub running: Option<Started>,
}

/// Lowercase hex.
fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

fn failed(what: &str, e: &dyn std::fmt::Display) -> Fault {
    Fault::internal(&format!("{what}: {e}"))
}

/// Runs a tool to its end. What it said goes with a failure. It reads nothing: its input is the lock.
fn run(tool: Tool, name: &str, add: impl FnOnce(&mut Command) -> &mut Command, lock: &File) -> Result<(), Fault> {
    let mut command = Command::new("timeout");
    let command = add(command.args(["-s", "KILL", TOOL_WITHIN, name]));
    let out = lock.try_clone().and_then(|l| command.stdin(l).output()).map_err(|e| failed(name, &e))?;
    if out.status.success() {
        return Ok(());
    }
    let said = String::from_utf8_lossy(&out.stderr).into_owned() + &String::from_utf8_lossy(&out.stdout);
    Err(tool_failed(tool, out.status.code().unwrap_or(-1), &said))
}

fn tool_failed(tool: Tool, exit: i32, said: &str) -> Fault {
    Fault { reason: Reason::Tool { tool, exit }, detail: Some(Detail::new(said.trim())) }
}

/// Starts it, or finds it started. The next try after a failure is another execution. Something of this
/// one may be left until [`discard`] has succeeded, and it has its user range until then.
///
/// `lock` is the agent's. Every tool that changes the machine holds it as long as it runs, and an
/// agent that starts waits for it: so none of an agent that was killed acts beside the next one.
/// What an execution starts for itself, and `runsc kill`, hold it not: they act on nothing else.
pub fn start(e: &Execution, d: &Dirs, lock: &File) -> Result<Started, Fault> {
    let at = Place::of(e.id, d);
    if at.folder.exists() {
        return match at.life().map_err(|e| failed("finding an execution", &e))? {
            Life::Supervised(started) => Ok(started),
            Life::Over(_) => Err(Fault::internal("this execution was started, and has ended")),
        };
    }
    possible(e.user, &e.mounts, &e.secret_env)?;
    at.make(e, &d.runtime).map_err(|e| failed("making an execution's folder", &e))?;
    let started = prepare(e, &at, lock).and_then(|()| supervise(&at));
    if started.is_err() {
        // The caller hears why it did not start. If this fails, `discard` says so.
        let _ = at.clean().and_then(|()| at.remove());
    }
    started
}

/// Ends all there may be of an execution that did not start or cannot be read, its supervisor too,
/// and removes it with its record. Safe to repeat until it succeeds: then nothing of it is left.
pub fn discard(id: ExecId, d: &Dirs) -> Result<(), Fault> {
    Place::of(id, d).discard().map_err(|e| failed("removing an execution", &e))
}

/// Whether an execution of this user can be started with these at all. `start` asks it too: a caller
/// asks before it takes down what runs.
pub fn possible(user: User, mounts: &[Mount], secret_env: &[SecretField]) -> Result<(), Fault> {
    let owned = |by: User| match [by.uid.get(), by.gid.get()].into_iter().find(|n| *n >= UserRange::SIZE) {
        Some(past) => Err(Fault { reason: Reason::UserRange { uid: past }, detail: None }),
        None => Ok(()),
    };
    let plain = |path: &str| path.split('/').all(|part| !matches!(part, "" | "." | "..")) && !path.contains('\0');
    let no_path = |to: &str| Fault::internal(&format!("{to:?} is no path that something can be put at"));
    for m in mounts {
        match m {
            Mount::Volume { .. } => owned(user)?,
            Mount::Secrets(all) => {
                for s in all {
                    owned(s.owner)?;
                    let of = if let What::Whole(fields) = &s.what { fields.as_slice() } else { &[] };
                    // This crate makes these paths as root.
                    if !plain(&s.to) || of.iter().any(|f| f.name.contains('/') || !plain(&f.name)) {
                        return Err(no_path(&s.to));
                    }
                }
            }
            Mount::File { .. } | Mount::Memory { .. } => {}
        }
        // `runsc` makes these paths as root, below a folder of the execution's own.
        if !m.to().strip_prefix('/').is_some_and(plain) {
            return Err(no_path(m.to()));
        }
    }
    for v in secret_env {
        if v.name.is_empty() || v.name.contains(['=', '\0']) || text(&v.value).is_none() {
            return Err(Fault::internal(&format!("a secret's value cannot be the variable {:?}: it is no text, or has a zero byte", v.name)));
        }
    }
    Ok(())
}

/// A secret's value as a variable can hold it.
fn text<const N: usize>(value: &Secret<0, N>) -> Option<&str> {
    std::str::from_utf8(value.expose()).ok().filter(|t| !t.contains('\0'))
}

/// The room a file takes on the execution's own filesystem.
fn room(file: &Path) -> std::io::Result<u64> {
    Ok((fs::metadata(file)?.len() / BLOCK + 2) * BLOCK)
}

/// Writes the files of secrets into a folder of their own, which is one mount inside. Each has its own
/// owner and mode, and the folders above them are root's inside, which everyone may enter.
fn put_secrets(folder: &Path, all: &[Sealed], root: u32) -> std::io::Result<()> {
    let make = |at: &Path, (uid, gid): (u32, u32), mode: u32| {
        fs::create_dir(at)?;
        chown(at, Some(uid), Some(gid))?;
        fs::set_permissions(at, fs::Permissions::from_mode(mode))
    };
    make(folder, (root, root), 0o755)?;
    for Sealed { to, what, owner, mode } in all {
        let owner = (root + owner.uid.get(), root + owner.gid.get());
        let mut at = folder.to_owned();
        let (above, name) = to.rsplit_once('/').unwrap_or(("", to));
        for part in above.split('/').filter(|p| !p.is_empty()) {
            at.push(part);
            if !at.exists() {
                make(&at, (root, root), 0o755)?;
            }
        }
        at.push(name);
        match what {
            What::Field(value) => put(&at, value.expose(), owner, *mode)?,
            What::Whole(fields) => {
                // Who may read a file in it may enter it.
                make(&at, owner, mode | (mode & 0o444) >> 2)?;
                for f in fields {
                    put(&at.join(&f.name), f.value.expose(), owner, *mode)?;
                }
            }
        }
    }
    Ok(())
}

/// Everything the supervisor finds in place: the execution's own filesystem, its files, its spec,
/// its cgroups with their limits.
fn prepare(e: &Execution, at: &Place, lock: &File) -> Result<(), Fault> {
    let io = |what: &'static str| move |e: std::io::Error| failed(what, &e);
    let disk = at.folder.join("disk");
    let files = e.mounts.iter().filter_map(|m| if let Mount::File { from, .. } = m { Some(room(from)) } else { None });
    let files: u64 = files.sum::<std::io::Result<_>>().map_err(io("a declared file"))?;
    let beside = (e.limits.overlay / BESIDE_OVERLAY).max(LEAST_BESIDE);
    reserve(&disk, e.limits.overlay + beside + files)?;
    // `nodiscard`: it would give the blocks just taken back to the node's disk.
    run(Tool::MkfsExt4, "mkfs.ext4", |c| c.args(["-q", "-F", "-m0", "-E", "nodiscard", "-O", "^has_journal"]).arg(&disk), lock)?;
    fs::create_dir(at.own()).map_err(io("its filesystem's folder"))?;
    run(Tool::Mount, "mount", |c| c.args(["-o", "loop,nosuid,nodev"]).arg(&disk).arg(at.own()), lock)?;
    fs::create_dir(at.root()).and_then(|()| fs::create_dir(at.files())).map_err(io("its folders"))?;
    fs::DirBuilder::new().recursive(true).mode(0o700).create(&at.bundle).map_err(io("its folder in memory"))?;

    let root = e.range.start();
    // Each belongs to a number of the range (rule 9): one of the node's root is no one's inside.
    for (to, text) in [(at.hosts(), &e.hosts), (at.resolver(), &e.resolver), (at.hostname(), &format!("{}\n", at.host()))] {
        put(&to, text.as_bytes(), (root, root), 0o644).map_err(io("a file of its network"))?;
    }
    let mine = |owner: User| (root + owner.uid.get(), root + owner.gid.get());
    for (n, m) in e.mounts.iter().enumerate() {
        match m {
            Mount::Volume { .. } | Mount::Memory { .. } => {}
            Mount::File { from, owner, mode, .. } => {
                let past = owner.uid.get() >= UserRange::SIZE || owner.gid.get() >= UserRange::SIZE;
                let (owner, mode) = if past { ((root, root), mode | mode >> 6) } else { (mine(*owner), *mode) };
                fs::read(from).and_then(|bytes| put(&at.file(n), &bytes, owner, mode)).map_err(io("a declared file"))?;
            }
            Mount::Secrets(all) => put_secrets(&at.secrets(), all, root).map_err(io("the files of secrets"))?,
        }
    }
    let spec = serde_json::to_vec(&spec::spec(e, at)).map_err(|e| failed("its spec", &e))?;
    put(&at.bundle.join("config.json"), &spec, (0, 0), 0o400).map_err(io("its spec"))?;
    fs::DirBuilder::new().recursive(true).mode(0o700).create(&at.runsc_root).map_err(io("runsc's folder"))?;
    at.make_cgroups(&e.limits).map_err(io("its cgroup"))
}

/// Makes a file whole, and then its owner's.
fn put(to: &Path, bytes: &[u8], (uid, gid): (u32, u32), mode: u32) -> std::io::Result<()> {
    let mut f = OpenOptions::new().write(true).create_new(true).mode(0o600).open(to)?;
    f.write_all(bytes)?;
    fchown(&f, Some(uid), Some(gid))?;
    f.set_permissions(fs::Permissions::from_mode(mode & 0o777))
}

/// A file whose blocks are taken now, so that the node's disk cannot run out beneath an instance.
fn reserve(path: &Path, bytes: u64) -> Result<(), Fault> {
    // One at a time: two that look at once would both find room for one.
    static ONE: Mutex<()> = Mutex::new(());
    let _one = ONE.lock().unwrap_or_else(PoisonError::into_inner);
    let io = |e: std::io::Error| failed("reserving its disk", &e);
    let folder = path.parent().ok_or_else(|| Fault::internal("a disk in no folder"))?;
    let disk = Disk::of(folder).map_err(io)?;
    disk.has(bytes)?;
    let file = File::create_new(path).map_err(io)?;
    match rustix::fs::fallocate(&file, rustix::fs::FallocateFlags::empty(), 0, bytes) {
        // Something else has taken the room meanwhile.
        Err(rustix::io::Errno::NOSPC) => Disk { free: 0, ..disk }.has(bytes),
        done => done.map_err(|e| io(e.into())),
    }
}

/// Starts the supervisor and waits until it says that the application runs.
fn supervise(at: &Place) -> Result<Started, Fault> {
    let log = File::create(at.folder.join("super.log")).map_err(|e| failed("the supervisor's log", &e))?;
    let runtime = at.runtime().map_err(|e| failed("its record", &e))?;
    let mut child = Command::new(runtime.join("ng-super"))
        .arg(&at.folder)
        .arg(&at.name)
        .arg(runtime.join("runsc"))
        .arg(&at.runsc_root)
        .arg(&at.bundle)
        .arg(at.cgroup())
        .arg(at.own_cgroup())
        // Nothing of the agent's environment, but where programs are.
        .env_clear()
        .env("PATH", "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin")
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(log)
        .spawn()
        .map_err(|e| failed("starting ng-super", &e))?;
    let mut says = child.stdout.take().ok_or_else(|| Fault::internal("ng-super with no output"))?;
    let ready = {
        let limit = Timespec { tv_sec: START_WITHIN.as_secs().cast_signed(), tv_nsec: 0 };
        let mut fds = [PollFd::new(&says, PollFlags::IN)];
        poll(&mut fds, Some(&limit)).map_err(|e| failed("waiting for ng-super", &e))? > 0
    };
    let mut byte = [0; 1];
    if ready && matches!(says.read(&mut byte), Ok(1)) {
        return Ok(Started { supervisor: child.id(), cgroup: at.cgroup() });
    }
    if !ready {
        let _ = child.kill();
    }
    let _ = child.wait();
    // Before it is judged whether the application ran: were the supervisor killed, its `runsc run`
    // could go on and start it after that.
    at.kill_left();
    match at.over().map_err(|e| failed("reading its end", &e))? {
        // The application may have run, so this is an end and not a start that failed.
        Over::Ended(_) | Over::Lost { ran: true } => Ok(Started { supervisor: child.id(), cgroup: at.cgroup() }),
        Over::NotStarted { exit } => Err(tool_failed(Tool::Runsc, exit, &String::from_utf8_lossy(&at.last_output(4096)))),
        Over::Lost { ran: false } => {
            let said = fs::read_to_string(at.folder.join("super.log")).unwrap_or_default();
            let why = if ready { "ng-super ended before it started anything" } else { "the start took too long" };
            Err(Fault::internal(&format!("{why}: {}", said.trim())))
        }
    }
}

/// Asks it to end, by the signal of its image. False: there is nothing yet, or no longer, that can
/// be asked.
pub fn ask(id: ExecId, signal: u8, d: &Dirs) -> bool {
    Place::of(id, d).signal(signal)
}

/// Ends it now. Returns when nothing of it runs.
pub fn kill(id: ExecId, d: &Dirs) -> Result<(), Fault> {
    const KILL: u8 = 9;
    let at = Place::of(id, d);
    let supervisor = match at.life() {
        Ok(Life::Supervised(started)) => started.supervisor,
        Ok(Life::Over(_)) => return Ok(()),
        Err(e) => return Err(failed("finding an execution", &e)),
    };
    // Through gVisor first: its kernel then ends on its own, with the status of a killed process.
    if at.signal(KILL) && at.gone_within(supervisor, KILL_WITHIN) {
        return Ok(());
    }
    at.kill_all();
    if at.gone_within(supervisor, KILL_WITHIN) {
        return Ok(());
    }
    // The supervisor itself does not get to its end: it may wait for a `runsc delete`.
    at.kill_left();
    if at.gone_within(supervisor, KILL_WITHIN) { Ok(()) } else { Err(Fault::internal("its supervisor does not end")) }
}

/// How it ended, with all it had on the machine but its record and its output given back. None: it
/// runs. An error: it never started, and nothing of it is left.
pub fn ended(id: ExecId, d: &Dirs) -> Result<Option<EndRecord>, Fault> {
    let at = Place::of(id, d);
    let _held = match at.life().map_err(|e| failed("finding an execution", &e))? {
        Life::Supervised(_) => return Ok(None),
        Life::Over(lock) => lock,
    };
    let io = |what: &'static str| move |e: std::io::Error| failed(what, &e);
    let over = at.over().map_err(io("reading its end"))?;
    if let Over::NotStarted { exit } = over {
        let said = at.last_output(4096);
        at.clean().and_then(|()| at.remove()).map_err(io("removing what a start left"))?;
        return Err(tool_failed(Tool::Runsc, exit, &String::from_utf8_lossy(&said)));
    }
    let end = match over {
        Over::Ended(end) => end,
        Over::Lost { .. } | Over::NotStarted { .. } => at.write_lost().map_err(io("writing its end"))?,
    };
    at.clean().map_err(io("giving back what it had"))?;
    Ok(Some(EndRecord { last_output: at.last_output(4096), not_kept: at.not_kept(), ..end }))
}

/// Takes the status of a supervisor that has ended, by the descriptor of its process: until then the
/// kernel keeps the process.
pub fn reap(supervisor: &OwnedFd) {
    place::reap(supervisor);
}

/// Its cgroup's memory, for a report: used now, the peak, and how many processes were ended for it.
pub fn memory(id: ExecId, d: &Dirs) -> (u64, u64, u32) {
    Place::of(id, d).memory()
}

/// Remembers over a restart of the agent that it was ready once.
pub fn note_ready(id: ExecId, d: &Dirs) -> Result<(), Fault> {
    fs::write(Place::of(id, d).folder.join("ready"), "").map_err(|e| failed("noting that it was ready", &e))
}

/// Notes the stop grace that was declared after it started. Every reader of its record has this one,
/// the drain of a shutdown among them.
pub fn note_grace(id: ExecId, ms: u32, d: &Dirs) -> Result<(), Fault> {
    let at = Place::of(id, d).folder;
    let new = at.join("grace.new");
    fs::write(&new, ms.to_string()).and_then(|()| fs::rename(&new, at.join("grace"))).map_err(|e| failed("noting its stop grace", &e))
}

/// Says that `count` ends of the instance before this one were removed unsent.
pub fn note_not_kept(id: ExecId, count: u32, d: &Dirs) -> Result<(), Fault> {
    fs::write(Place::of(id, d).folder.join("not-kept"), count.to_string()).map_err(|e| failed("noting lost ends", &e))
}

/// Notes that the control plane asks no longer for this generation of its instance, before it is
/// stopped for that. An agent that starts with no control plane then does not start it again.
pub fn note_let_go(id: ExecId, d: &Dirs) -> Result<(), Fault> {
    fs::write(Place::of(id, d).folder.join("let-go"), "").map_err(|e| failed("noting that it is not asked for", &e))
}

/// Notes that this execution is ended from now on for its machine's sake, before it is asked to end.
/// It is on the disk when this returns: the agent that reads it starts after the machine has.
pub fn note_drained(id: ExecId, d: &Dirs) -> Result<(), Fault> {
    Place::of(id, d).note_drained().map_err(|e| failed("noting that it is drained", &e))
}

/// Takes that back, for one that outlived its drain: what it comes to is its own again.
pub fn note_kept(id: ExecId, d: &Dirs) -> Result<(), Fault> {
    match fs::remove_file(Place::of(id, d).folder.join("drained")) {
        Err(e) if e.kind() != std::io::ErrorKind::NotFound => Err(failed("noting that it is not drained", &e)),
        Ok(()) | Err(_) => Ok(()),
    }
}

/// Deletes the record of an execution of this instance, once `ng_nodeproto::v1::record_may_go`
/// says so. Its output stays, as that of one of the instance's last three ended generations
/// (ADR 0028).
pub fn forget(id: ExecId, instance: Id, generation: u64, d: &Dirs) -> Result<(), Fault> {
    let at = Place::of(id, d);
    if !at.folder.exists() {
        return Ok(());
    }
    output::keep(&at, instance, generation, d).and_then(|()| at.remove()).map_err(|e| failed("removing a record", &e))
}

/// Removes the output kept of every instance but these.
pub fn keep_output_of(instances: &BTreeSet<Id>, d: &Dirs) -> Result<(), Fault> {
    output::keep_of(instances, d).map_err(|e| failed("removing output", &e))
}

/// Puts another text in its `/etc/hosts` while it runs, in the same file: the application's is
/// that file. For a moment a reader may find the end of the text before after the new one.
pub fn set_hosts(id: ExecId, text: &str, d: &Dirs) -> Result<(), Fault> {
    let write = || {
        let f = Place::of(id, d).open_hosts()?;
        f.write_all_at(text.as_bytes(), 0)?;
        f.set_len(text.len() as u64)
    };
    write().map_err(|e| failed("its /etc/hosts", &e))
}

/// A part of what an execution wrote.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Output {
    /// The position of the first byte here, counted from the execution's first. One after the
    /// position asked for: the bytes between are lost.
    pub from: u64,
    pub bytes: Vec<u8>,
    /// The execution has ended, and nothing comes after these.
    pub ended: bool,
}

/// At most this many bytes of what it wrote, from there on: fewer where bytes were lost, or where
/// there are no more yet.
pub fn output(id: ExecId, from: OutputFrom, most: u32, d: &Dirs) -> Result<Output, Fault> {
    output::read(id, from, most, d).map_err(|e| failed("its output", &e))
}

/// What [`found`] finds.
#[derive(Clone, Debug, Default)]
pub struct Machine {
    pub executions: Vec<Found>,
    /// Those whose record this release cannot read, with why. They were ended, and are gone.
    pub unread: Vec<(ExecId, String)>,
    pub aside: Vec<Aside>,
    /// Names in the folder of executions that are none, with why they are still there.
    pub strange: Vec<(String, String)>,
}

/// An execution that can be neither gone on with nor removed yet: something of it may still run.
/// [`discard`] removes it once that is possible.
#[derive(Clone, Debug)]
pub struct Aside {
    pub id: ExecId,
    /// None: its record does not say, so it may be any instance's, with any range and any volume.
    pub of: Option<Whose>,
    pub why: String,
}

/// What a record that this release cannot act on still says.
#[derive(Clone, Debug)]
pub struct Whose {
    pub instance: Id,
    pub generation: u64,
    pub range: UserRange,
    /// The volumes that it had mounted.
    pub volumes: BTreeSet<Id>,
}

/// Every execution of this machine: what an agent that starts goes on from. What never ran, or was
/// half removed, is not one, and goes here. One that fails keeps none of the others from being found.
pub fn found(d: &Dirs) -> Result<Machine, Fault> {
    place::found(d).map_err(|e| failed("finding this machine's executions", &e))
}

/// The folder of every runtime that something runs in. An error: a record cannot be read, and may name any.
pub fn runtimes(d: &Dirs) -> Result<BTreeSet<PathBuf>, Fault> {
    place::runtimes(d).map_err(|e| failed("the runtimes of what runs", &e))
}

/// Makes the folders that hold secrets and records, which only root enters, and mounts the one in
/// memory, on a node that offers so much of it.
pub fn make_folders(d: &Dirs, offered: u64) -> Result<(), Fault> {
    for folder in [&d.state, &d.run, &d.private(), &d.images(), &d.state.join(place::EXECUTIONS), &d.state.join(output::KEPT)] {
        fs::DirBuilder::new()
            .recursive(true)
            .mode(0o700)
            .create(folder)
            .and_then(|()| fs::set_permissions(folder, fs::Permissions::from_mode(0o700)))
            .map_err(|e| failed(&folder.display().to_string(), &e))?;
    }
    place::mount_private(d, PRIVATE_LEAST.max(offered / PRIVATE_PART)).map_err(|e| failed("the filesystem for secrets", &e))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ranges_do_not_meet() {
        let (a, b) = (UserRange::at(0).expect("the first"), UserRange::at(1).expect("the second"));
        assert_eq!(a.start() + UserRange::SIZE, b.start());
        let last = (0..).take_while(|n| UserRange::at(*n).is_some()).last().expect("some");
        assert!(UserRange::at(last).expect("the last").start() + UserRange::SIZE <= i32::MAX.cast_unsigned());
        assert!(last > 10_000, "{last}");
        assert!(UserRange::at(u32::MAX).is_none());
    }
}
