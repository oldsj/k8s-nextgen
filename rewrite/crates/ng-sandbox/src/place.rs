//! Where one execution is on the machine, and what can be read there.

use crate::{Dirs, EndRecord, Execution, Found, Limits, Machine, Started, UserRange, hex};
use ng_model::Hash;
use ng_nodeproto::v1::{ExecId, Exit, Instance};
use rustix::event::{PollFd, PollFlags, Timespec, poll};
use rustix::fs::{FlockOperation, flock};
use rustix::io::Errno;
use rustix::mount::{UnmountFlags, unmount};
use rustix::process::{Pid, PidfdFlags, WaitOptions, pidfd_open, waitpid};
use serde::{Deserialize, Serialize};
use std::fs::{self, DirBuilder, File};
use std::io::{self, ErrorKind, Read, Seek, SeekFrom, Write};
use std::os::unix::fs::DirBuilderExt;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::thread::sleep;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

/// The folder of all executions, in the node's state.
pub(crate) const EXECUTIONS: &str = "x";
const CGROUPS: &str = "/sys/fs/cgroup";
const SLICE: &str = "nextgen.slice";
/// The ending of a folder that is not an execution's: not whole yet, or being removed.
const PART: &str = ".part";

/// The form of [`Record`], with the instance in it: another number whenever a record of the release
/// before is read otherwise. A release that changes it reads the form before too, or an upgrade
/// ends what runs.
const FORM: u32 = 1;

/// Written and synced before anything runs.
#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Record {
    form: u32,
    asked: Instance,
    slot: u32,
    image: Option<Hash>,
    /// The machine's boot. In another one nothing of it runs, whatever the other files say.
    boot: String,
}

impl Record {
    /// The record in this text, or why there is none that this release can act on.
    fn read(text: &[u8]) -> Result<(Record, UserRange), String> {
        #[derive(Deserialize)]
        struct Form {
            form: u32,
        }
        match serde_json::from_slice::<Form>(text) {
            Ok(Form { form: FORM }) => {}
            Ok(Form { form }) => return Err(format!("its form is {form}, and this release reads {FORM}")),
            Err(e) => return Err(format!("it has no form: {e}")),
        }
        let record: Record = serde_json::from_slice(text).map_err(|e| e.to_string())?;
        let range = UserRange::at(record.slot).ok_or("it has no such user range")?;
        Ok((record, range))
    }
}

/// Whether anyone watches over it.
pub(crate) enum Life {
    Supervised(Started),
    /// No one, and no one can begin to while this is held: its lock.
    Over(File),
}

/// What an execution that no one watches over came to.
pub(crate) enum Over {
    Ended(EndRecord),
    /// `runsc` did not start it, and ended with this.
    NotStarted { exit: i32 },
    /// The supervisor is gone and left no end. `ran`: the application was, or may have been, started.
    Lost { ran: bool },
}

pub(crate) struct Place {
    pub name: String,
    pub folder: PathBuf,
    pub cgroup: PathBuf,
    /// The supervisor's.
    pub own_cgroup: PathBuf,
    pub runsc: PathBuf,
    /// `runsc`'s own state, a folder for each execution: it leaves a mount there, which goes with it.
    pub runsc_root: PathBuf,
    pub supervisor: PathBuf,
}

/// Tries again for a while what fails because a process has not quite gone.
fn patiently(mut op: impl FnMut() -> io::Result<()>) -> io::Result<()> {
    for _ in 0..200 {
        match op() {
            Err(e) if e.kind() == ErrorKind::ResourceBusy => sleep(Duration::from_millis(10)),
            Err(e) if e.kind() == ErrorKind::NotFound => return Ok(()),
            done => return done,
        }
    }
    op()
}

fn kill(cgroup: &Path) {
    let _ = fs::write(cgroup.join("cgroup.kill"), "1");
    for _ in 0..200 {
        match fs::read_to_string(cgroup.join("cgroup.events")) {
            Ok(t) if t.contains("populated 1") => sleep(Duration::from_millis(10)),
            Ok(_) | Err(_) => return,
        }
    }
}

fn sync(folder: &Path) -> io::Result<()> {
    File::open(folder)?.sync_all()
}

fn boot() -> io::Result<String> {
    Ok(fs::read_to_string("/proc/sys/kernel/random/boot_id")?.trim().to_owned())
}

impl Place {
    pub fn of(id: ExecId, d: &Dirs) -> Place {
        let name = hex(&id.0.0);
        let slice = Path::new(CGROUPS).join(SLICE);
        Place {
            folder: d.state.join(EXECUTIONS).join(&name),
            cgroup: slice.join(format!("i-{name}")),
            own_cgroup: slice.join(format!("s-{name}")),
            runsc: d.programs.join("runsc"),
            runsc_root: d.run.join("runsc").join(&name),
            supervisor: d.programs.join("ng-super"),
            name,
        }
    }

    /// The mount point of its own filesystem.
    pub fn own(&self) -> PathBuf {
        self.folder.join("f")
    }

    pub fn hosts(&self) -> PathBuf {
        self.folder.join("hosts")
    }

    pub fn root(&self) -> PathBuf {
        self.folder.join("f/root")
    }

    /// Its cgroup as the OCI spec names it.
    pub fn cgroup_name(&self) -> String {
        format!("/{SLICE}/i-{}", self.name)
    }

    fn part(&self) -> PathBuf {
        self.folder.with_extension(&PART[1..])
    }

    /// Makes the folder with its record and its lock, whole or not at all.
    pub fn make(&self, e: &Execution) -> io::Result<()> {
        let part = self.part();
        let record = Record { form: FORM, asked: e.asked.clone(), slot: e.range.slot(), image: e.manifest, boot: boot()? };
        DirBuilder::new().mode(0o700).create(&part)?;
        File::create(part.join("lock"))?;
        let mut f = File::create(part.join("record"))?;
        f.write_all(&serde_json::to_vec(&record)?)?;
        f.sync_all()?;
        sync(&part)?;
        fs::rename(&part, &self.folder)?;
        self.folder.parent().map_or(Ok(()), sync)
    }

    /// Removes the folder: from the first step on, it is no execution any more.
    pub fn remove(&self) -> io::Result<()> {
        fs::rename(&self.folder, self.part())?;
        self.folder.parent().map_or(Ok(()), sync)?;
        fs::remove_dir_all(self.part())
    }

    /// Both cgroups, new, the execution's with every limit written before anything is in it.
    pub fn make_cgroups(&self, limits: &Limits) -> io::Result<()> {
        let (all, slice) = (Path::new(CGROUPS), Path::new(CGROUPS).join(SLICE));
        fs::create_dir_all(&slice)?;
        for folder in [all, &slice] {
            fs::write(folder.join("cgroup.subtree_control"), "+memory +pids +cpu")?;
        }
        fs::create_dir(&self.own_cgroup)?;
        fs::create_dir(&self.cgroup)?;
        let set = |file: &str, value: String| fs::write(self.cgroup.join(file), value);
        set("memory.max", limits.memory.to_string())?;
        set("memory.swap.max", "0".to_owned())?;
        // An application that is out of memory ends whole, and not one process of it.
        set("memory.oom.group", "1".to_owned())?;
        set("pids.max", limits.processes.to_string())?;
        set("cpu.weight", limits.cpu.weight.to_string())?;
        if let Some(most) = limits.cpu.most {
            const PERIOD: u64 = 100_000;
            set("cpu.max", format!("{} {PERIOD}", u64::from(most.get()) * PERIOD / 1000))?;
        }
        Ok(())
    }

    /// Whether its supervisor lives, which is whether someone holds the lock.
    pub fn life(&self) -> io::Result<Life> {
        let lock = File::open(self.folder.join("lock"))?;
        for _ in 0..200 {
            match flock(&lock, FlockOperation::NonBlockingLockExclusive) {
                Ok(()) => return Ok(Life::Over(lock)),
                Err(Errno::WOULDBLOCK) => {}
                Err(e) => return Err(e.into()),
            }
            // It writes this right after it has taken the lock.
            if let Some(supervisor) = fs::read_to_string(self.folder.join("begun")).ok().and_then(|t| t.parse().ok()) {
                return Ok(Life::Supervised(Started { supervisor, cgroup: self.cgroup.clone() }));
            }
            sleep(Duration::from_millis(5));
        }
        Err(io::Error::other("its supervisor holds the lock and does not say who it is"))
    }

    /// Reads what it came to. Only for one whose supervisor is gone.
    pub fn over(&self) -> io::Result<Over> {
        let text = match fs::read_to_string(self.folder.join("end")) {
            Ok(t) => t,
            Err(e) if e.kind() == ErrorKind::NotFound => return Ok(Over::Lost { ran: self.folder.join("pid").exists() }),
            Err(e) => return Err(e),
        };
        let bad = || io::Error::new(ErrorKind::InvalidData, format!("an end that cannot be read: {text:?}"));
        let word = |key: &str| text.lines().find_map(|l| l.split_once(' ').filter(|(k, _)| *k == key).map(|(_, v)| v));
        let number = |key: &str| word(key).and_then(|v| v.parse::<u64>().ok()).ok_or_else(bad);
        if let Some(exit) = word("start") {
            return Ok(Over::NotStarted { exit: exit.parse().map_err(|_| bad())? });
        }
        let small = |key: &str| word(key).map(|v| v.parse::<u8>().map_err(|_| bad())).transpose();
        let exit = match (small("code")?, small("signal")?) {
            (Some(code), _) => Exit::Code(code),
            (None, Some(signal)) => Exit::Signal(signal),
            (None, None) => Exit::Lost,
        };
        Ok(Over::Ended(EndRecord {
            exit,
            ended_at_ms: number("at")?.cast_signed(),
            ran: Duration::from_millis(number("ran")?),
            out_of_memory: number("killed")? > 0,
            memory_peak: number("peak")?,
            last_output: Vec::new(),
            not_kept: 0,
        }))
    }

    /// Writes the end of one whose supervisor was lost, once nothing of it runs any more.
    pub fn write_lost(&self) -> io::Result<EndRecord> {
        self.kill_all();
        let (_, peak, killed) = self.memory();
        let at = SystemTime::now().duration_since(UNIX_EPOCH).map_or(0, |d| d.as_millis());
        let new = self.folder.join("end.new");
        let mut f = File::create(&new)?;
        write!(f, "lost 0\nat {at}\nran 0\nkilled {killed}\npeak {peak}\n")?;
        f.sync_all()?;
        fs::rename(&new, self.folder.join("end"))?;
        sync(&self.folder)?;
        match self.over()? {
            Over::Ended(end) => Ok(end),
            Over::NotStarted { .. } | Over::Lost { .. } => Err(io::Error::other("the end just written is not there")),
        }
    }

    /// The kernel ends every process in its cgroup, and the wait is for them to have gone.
    pub fn kill_all(&self) {
        kill(&self.cgroup);
    }

    /// Ends it with its supervisor, which goes first so that it starts nothing after this, and
    /// removes all there is of it.
    fn end_unread(&self) -> io::Result<()> {
        kill(&self.own_cgroup);
        self.clean()?;
        self.remove()
    }

    /// Gives back all it had on the machine but its record and its output. Safe to repeat.
    pub fn clean(&self) -> io::Result<()> {
        self.kill_all();
        patiently(|| fs::remove_dir(&self.cgroup))?;
        patiently(|| fs::remove_dir(&self.own_cgroup))?;
        for mount in [self.own(), self.runsc_root.join("null-netns")] {
            patiently(|| match unmount(&mount, UnmountFlags::empty()) {
                // Not a mount, or not any more.
                Ok(()) | Err(Errno::INVAL) => Ok(()),
                Err(e) => Err(e.into()),
            })?;
        }
        patiently(|| fs::remove_dir_all(&self.runsc_root))?;
        patiently(|| fs::remove_dir_all(self.own()))?;
        patiently(|| fs::remove_file(self.folder.join("disk")))
    }

    fn runsc(&self) -> Command {
        let mut c = Command::new(&self.runsc);
        c.arg("--root").arg(&self.runsc_root).stdin(Stdio::null()).stdout(Stdio::null()).stderr(Stdio::null());
        c
    }

    /// Sends its first process a signal. False: there is none to take it.
    pub fn signal(&self, signal: &str) -> bool {
        self.runsc().args(["kill", &self.name, signal]).status().is_ok_and(|s| s.success())
    }

    /// Whether the supervisor has gone within this time.
    pub fn gone_within(&self, supervisor: u32, time: Duration) -> bool {
        let Some(pid) = Pid::from_raw(supervisor.cast_signed()) else { return true };
        let Ok(process) = pidfd_open(pid, PidfdFlags::empty()) else { return true };
        // The number may be another process's by now, but then the lock is free.
        if !matches!(self.life(), Ok(Life::Supervised(_))) {
            return true;
        }
        let limit = Timespec { tv_sec: time.as_secs().cast_signed(), tv_nsec: time.subsec_nanos().into() };
        let gone = poll(&mut [PollFd::new(&process, PollFlags::IN)], Some(&limit)).is_ok_and(|n| n > 0);
        if gone {
            // This agent's own child, unless an earlier one started it.
            let _ = waitpid(Some(pid), WaitOptions::NOHANG);
        }
        gone
    }

    pub fn memory(&self) -> (u64, u64, u32) {
        let read = |file: &str| fs::read_to_string(self.cgroup.join(file)).unwrap_or_default();
        let number = |file: &str| read(file).trim().parse().unwrap_or(0);
        let killed = read("memory.events").lines().find_map(|l| l.strip_prefix("oom_kill ")?.parse().ok()).unwrap_or(0);
        (number("memory.current"), number("memory.peak"), killed)
    }

    /// The last bytes it wrote, at most this many.
    pub fn last_output(&self, most: u64) -> Vec<u8> {
        let mut files: Vec<PathBuf> = fs::read_dir(&self.folder)
            .map(|all| all.flatten().map(|f| f.path()).filter(|p| p.file_name().is_some_and(|n| n.as_encoded_bytes().starts_with(b"out-"))).collect())
            .unwrap_or_default();
        files.sort();
        let mut out = Vec::new();
        for path in files.iter().rev() {
            let want = most - out.len() as u64;
            let tail = File::open(path).and_then(|mut f| {
                let length = f.metadata()?.len();
                f.seek(SeekFrom::Start(length.saturating_sub(want)))?;
                let mut tail = Vec::new();
                f.take(want).read_to_end(&mut tail)?;
                Ok(tail)
            });
            out.splice(0..0, tail.unwrap_or_default());
            if out.len() as u64 >= most {
                break;
            }
        }
        out
    }

    pub fn not_kept(&self) -> u32 {
        fs::read_to_string(self.folder.join("not-kept")).ok().and_then(|t| t.parse().ok()).unwrap_or(0)
    }
}

pub(crate) fn found(d: &Dirs) -> io::Result<Machine> {
    let boot = boot()?;
    let mut all = Machine::default();
    for entry in fs::read_dir(d.state.join(EXECUTIONS))? {
        let entry = entry?;
        let name = entry.file_name().to_string_lossy().into_owned();
        if name.ends_with(PART) {
            fs::remove_dir_all(entry.path())?;
            continue;
        }
        let id = ExecId(serde_json::from_value(serde_json::Value::String(name))?);
        let at = Place::of(id, d);
        let text = fs::read(at.folder.join("record"))?;
        // The supervisor of an agent that was killed may be on its way. It finds the lock held here,
        // or the folder gone, and starts nothing.
        let (running, _held) = match at.life()? {
            Life::Supervised(started) => (Some(started), None),
            Life::Over(lock) => (None, Some(lock)),
        };
        let (record, range) = match Record::read(&text) {
            Ok(read) => read,
            Err(why) => {
                at.end_unread()?;
                all.unread.push((id, why));
                continue;
            }
        };
        let ran = running.is_some() || record.boot != boot || at.folder.join("begun").exists();
        let started = running.is_some() || !matches!(at.over()?, Over::NotStarted { .. });
        if !ran || !started {
            at.clean()?;
            at.remove()?;
            continue;
        }
        all.executions.push(Found {
            id,
            asked: record.asked,
            range,
            image: record.image,
            was_ready: at.folder.join("ready").exists(),
            running,
        });
    }
    all.executions.sort_by_key(|f| f.id);
    Ok(all)
}
