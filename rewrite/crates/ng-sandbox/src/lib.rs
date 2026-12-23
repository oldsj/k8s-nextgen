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
#![forbid(unsafe_code)]

mod place;
mod spec;

use ng_nodeproto::v1::{ExecId, Exit, Fault, Instance, OutputFrom, Reason, Tool, User, Variable};
use place::{Life, Over, Place};
use rustix::event::{PollFd, PollFlags, Timespec, poll};
use std::fs;
use std::io::Read;
use std::num::NonZeroU32;
use std::os::unix::fs::{DirBuilderExt, PermissionsExt, chown};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::time::{Duration, Instant};

/// How long a start may take before it is given up.
const START_WITHIN: Duration = Duration::from_secs(60);
/// How long what is told to end at once has for it, before the kernel ends it.
const KILL_WITHIN: Duration = Duration::from_secs(5);
/// The part of an execution's own filesystem past its overlay: an eighth, so that the
/// application meets gVisor's limit first.
const BESIDE_OVERLAY: u64 = 8;

/// Where this node keeps things. The same folders in every call.
#[derive(Clone, Debug)]
pub struct Dirs {
    /// Kept over a restart: records, output, overlays.
    pub state: PathBuf,
    /// Gone at a restart: sockets, and files that hold secrets.
    pub run: PathBuf,
    /// The bundle's programs, `runsc` and `ng-super` among them.
    pub programs: PathBuf,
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
    /// The folder inside it starts in.
    pub folder: String,
    /// As the application sees it. Past the range's end only where no mount is a volume or a
    /// secret's file: `start` answers `UserRange` otherwise.
    pub user: User,
    pub range: UserRange,
    pub limits: Limits,
    pub mounts: Vec<Mount>,
    /// The text of its `/etc/hosts`. Every execution has one: with no mount at all that goes
    /// through gVisor's gofer, a start fails (rule 4).
    pub hosts: String,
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
    /// A volume `ng-volume` has mounted. The only one gVisor's kernel opens itself, with the
    /// range's users mapped, so the numbers on the disk are the image's own.
    Volume { from: PathBuf, to: String, read_only: bool },
    /// A declared file or a secret's. It belongs to a user of the range, and no one inside can
    /// write it.
    File { from: PathBuf, to: String },
    /// An empty folder in memory, counted in the instance's: a scratch folder, or `/tmp` where the
    /// image's is empty. It always has a size, since without one a full folder ends the instance.
    Memory { to: String, most: u64, owner: User, mode: u16 },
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
    /// By the node's clock, in milliseconds since 1970, UTC.
    pub ended_at_ms: i64,
    pub ran: Duration,
    pub out_of_memory: bool,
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
    /// Whether [`note_ready`] was called for it.
    pub was_ready: bool,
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

/// Runs a tool to its end. What it said goes with a failure.
fn run(tool: Tool, command: &mut Command) -> Result<(), Fault> {
    let out = command.stdin(Stdio::null()).output().map_err(|e| failed(&format!("{:?}", command.get_program()), &e))?;
    if out.status.success() {
        return Ok(());
    }
    let said = String::from_utf8_lossy(&out.stderr).into_owned() + &String::from_utf8_lossy(&out.stdout);
    Err(tool_failed(tool, out.status.code().unwrap_or(-1), &said))
}

fn tool_failed(tool: Tool, exit: i32, said: &str) -> Fault {
    Fault { reason: Reason::Tool { tool, exit }, detail: Some(ng_nodeproto::bounded::Detail::new(said.trim())) }
}

/// Starts it, or finds it started. A failure leaves nothing: the next try is another execution.
pub fn start(e: &Execution, d: &Dirs) -> Result<Started, Fault> {
    let at = Place::of(e.id, d);
    if at.folder.exists() {
        return match at.life().map_err(|e| failed("finding an execution", &e))? {
            Life::Supervised(started) => Ok(started),
            Life::Over(_) => Err(Fault::internal("this execution was started, and has ended")),
        };
    }
    if e.user.uid.get() >= UserRange::SIZE && e.mounts.iter().any(|m| matches!(m, Mount::Volume { .. })) {
        return Err(Fault { reason: Reason::UserRange { uid: e.user.uid.get() }, detail: None });
    }
    at.make(e).map_err(|e| failed("making an execution's folder", &e))?;
    let started = prepare(e, &at).and_then(|()| supervise(&at));
    if started.is_err() {
        at.clean().and_then(|()| at.remove()).map_err(|e| failed("removing what a start left", &e))?;
    }
    started
}

/// Everything the supervisor finds in place: the execution's own filesystem, its spec, its
/// cgroups with their limits.
fn prepare(e: &Execution, at: &Place) -> Result<(), Fault> {
    let disk = at.folder.join("disk");
    let size = e.limits.overlay + e.limits.overlay / BESIDE_OVERLAY;
    reserve(&disk, size)?;
    run(Tool::MkfsExt4, Command::new("mkfs.ext4").args(["-q", "-F", "-m0", "-O", "^has_journal"]).arg(&disk))?;
    let io = |what: &'static str| move |e: std::io::Error| failed(what, &e);
    fs::create_dir(at.own()).map_err(io("its filesystem's folder"))?;
    run(Tool::Mount, Command::new("mount").args(["-o", "loop,nosuid,nodev"]).arg(&disk).arg(at.own()))?;
    fs::create_dir(at.root()).map_err(io("its root folder"))?;

    fs::write(at.hosts(), &e.hosts).map_err(io("its /etc/hosts"))?;
    let files = e.mounts.iter().filter_map(|m| match m {
        Mount::File { from, .. } => Some(from.clone()),
        Mount::Volume { .. } | Mount::Memory { .. } => None,
    });
    for file in files.chain([at.hosts()]) {
        // It belongs to its own root: one of the node's root would be no one's inside.
        chown(file, Some(e.range.start()), Some(e.range.start())).map_err(io("the owner of a file for it"))?;
    }
    let spec = serde_json::to_vec(&spec::spec(e, at)).map_err(|e| failed("its spec", &e))?;
    fs::write(at.folder.join("config.json"), spec).map_err(io("its spec"))?;
    fs::DirBuilder::new().recursive(true).mode(0o700).create(&at.runsc_root).map_err(io("runsc's folder"))?;
    at.make_cgroups(&e.limits).map_err(io("its cgroup"))
}

/// A file whose blocks are taken now, so that the node's disk cannot run out beneath an instance.
fn reserve(path: &Path, bytes: u64) -> Result<(), Fault> {
    let made = fs::File::create_new(path)
        .and_then(|f| rustix::fs::fallocate(&f, rustix::fs::FallocateFlags::empty(), 0, bytes).map_err(Into::into));
    match made {
        Ok(()) => Ok(()),
        Err(e) if e.kind() == std::io::ErrorKind::StorageFull => {
            let free = path.parent().and_then(|p| rustix::fs::statvfs(p).ok()).map_or(0, |s| s.f_bavail * s.f_frsize);
            Err(Fault { reason: Reason::NoRoom { of: ng_nodeproto::v1::Room::Disk, need: bytes, free }, detail: None })
        }
        Err(e) => Err(failed("reserving its disk", &e)),
    }
}

/// Starts the supervisor and waits until it says that the application runs.
fn supervise(at: &Place) -> Result<Started, Fault> {
    let log = fs::File::create(at.folder.join("super.log")).map_err(|e| failed("the supervisor's log", &e))?;
    let mut child = Command::new(&at.supervisor)
        .arg(&at.folder)
        .arg(&at.name)
        .arg(&at.runsc)
        .arg(&at.runsc_root)
        .arg(&at.cgroup)
        .arg(&at.own_cgroup)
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
        return Ok(Started { supervisor: child.id(), cgroup: at.cgroup.clone() });
    }
    if !ready {
        at.kill_all();
        let _ = child.kill();
    }
    let _ = child.wait();
    match at.over().map_err(|e| failed("reading its end", &e))? {
        // The application may have run, so this is an end and not a start that failed.
        Over::Ended(_) | Over::Lost { ran: true } => Ok(Started { supervisor: child.id(), cgroup: at.cgroup.clone() }),
        Over::NotStarted { exit } => Err(tool_failed(Tool::Runsc, exit, &String::from_utf8_lossy(&at.last_output(4096)))),
        Over::Lost { ran: false } => {
            let said = fs::read_to_string(at.folder.join("super.log")).unwrap_or_default();
            let why = if ready { "ng-super ended before it started anything" } else { "the start took too long" };
            Err(Fault::internal(&format!("{why}: {}", said.trim())))
        }
    }
}

/// Asks it to end, and ends it when `grace` has passed. Returns when nothing of it runs.
pub fn stop(id: ExecId, grace: Duration, d: &Dirs) -> Result<(), Fault> {
    let at = Place::of(id, d);
    let supervisor = match at.life() {
        Ok(Life::Supervised(started)) => started.supervisor,
        Ok(Life::Over(_)) => return Ok(()),
        Err(e) => return Err(failed("finding an execution", &e)),
    };
    let until = Instant::now() + grace;
    // One that is being started cannot be asked yet.
    while !at.signal("TERM") && Instant::now() < until {
        if at.gone_within(supervisor, Duration::from_millis(20)) {
            return Ok(());
        }
    }
    if at.gone_within(supervisor, until.saturating_duration_since(Instant::now())) {
        return Ok(());
    }
    // Through gVisor first: its kernel then ends on its own, with the status of a killed process.
    if at.signal("KILL") && at.gone_within(supervisor, KILL_WITHIN) {
        return Ok(());
    }
    at.kill_all();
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

/// Its cgroup's memory, for a report: used now, the peak, and how many processes were ended for it.
pub fn memory(id: ExecId, d: &Dirs) -> (u64, u64, u32) {
    Place::of(id, d).memory()
}

/// Remembers over a restart of the agent that it was ready once.
pub fn note_ready(id: ExecId, d: &Dirs) -> Result<(), Fault> {
    fs::write(Place::of(id, d).folder.join("ready"), "").map_err(|e| failed("noting that it was ready", &e))
}

/// Says that `count` ends of the instance before this one were removed unsent.
pub fn note_not_kept(id: ExecId, count: u32, d: &Dirs) -> Result<(), Fault> {
    fs::write(Place::of(id, d).folder.join("not-kept"), count.to_string()).map_err(|e| failed("noting lost ends", &e))
}

/// Deletes the record of an execution, once `ng_nodeproto::v1::record_may_go` says so, and its
/// output with it. (B5 keeps the output of an instance's last three ended generations, ADR 0028.)
pub fn forget(id: ExecId, d: &Dirs) -> Result<(), Fault> {
    let at = Place::of(id, d);
    if !at.folder.exists() {
        return Ok(());
    }
    at.remove().map_err(|e| failed("removing a record", &e))
}

/// Puts another text in its `/etc/hosts`, in place, while it runs. Declared, not built.
pub fn set_hosts(_id: ExecId, _text: &str, _d: &Dirs) -> Result<(), Fault> {
    Err(Fault::not_built())
}

/// A part of what an execution wrote.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Output {
    /// The position of the first byte here, counted from the execution's first.
    pub from: u64,
    pub bytes: Vec<u8>,
    /// The execution has ended, and nothing comes after these.
    pub ended: bool,
}

/// At most this many bytes of what it wrote, from there on. Declared, not built.
pub fn output(_id: ExecId, _from: OutputFrom, _most: u32, _d: &Dirs) -> Result<Output, Fault> {
    Err(Fault::not_built())
}

/// What [`found`] finds.
#[derive(Clone, Debug, Default)]
pub struct Machine {
    pub executions: Vec<Found>,
    /// Those whose record this release cannot read, with why. They were ended, and are gone.
    pub unread: Vec<(ExecId, String)>,
}

/// Every execution of this machine: what an agent that starts goes on from. What never ran, or was
/// half removed, is not one, and goes here.
pub fn found(d: &Dirs) -> Result<Machine, Fault> {
    place::found(d).map_err(|e| failed("finding this machine's executions", &e))
}

/// Makes the folders that hold secrets and records, which only root enters.
pub fn make_folders(d: &Dirs) -> Result<(), Fault> {
    for folder in [&d.state, &d.run, &d.state.join(place::EXECUTIONS)] {
        fs::DirBuilder::new()
            .recursive(true)
            .mode(0o700)
            .create(folder)
            .and_then(|()| fs::set_permissions(folder, fs::Permissions::from_mode(0o700)))
            .map_err(|e| failed(&folder.display().to_string(), &e))?;
    }
    Ok(())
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
