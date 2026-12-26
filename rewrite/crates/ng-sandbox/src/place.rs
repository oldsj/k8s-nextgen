//! Where one execution is on the machine, and what can be read there.

use crate::group;
use crate::{Aside, Dirs, EndRecord, Execution, Found, Limits, Machine, Started, UserRange, Whose, hex};
use ng_model::{Hash, Id};
use ng_nodeproto::v1::{ExecId, Exit, Instance, OutputFrom};
use rustix::event::{PollFd, PollFlags, Timespec, poll};
use rustix::fs::{CWD, FlockOperation, Mode, OFlags, ResolveFlags, flock, openat2};
use rustix::io::Errno;
use rustix::mount::{MountFlags, UnmountFlags, mount, mount_remount, unmount};
use rustix::process::{Pid, PidfdFlags, WaitId, WaitIdOptions, pidfd_open, waitid};
use serde::{Deserialize, Serialize};
use std::collections::BTreeSet;
use std::fs::{self, DirBuilder, File};
use std::io::{self, ErrorKind, Write};
use std::os::fd::{AsFd, OwnedFd};
use std::os::unix::fs::{DirBuilderExt, MetadataExt};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::thread::sleep;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

/// The folder of all executions, in the node's state.
pub(crate) const EXECUTIONS: &str = "x";
/// The ending of a folder that is not an execution's: not whole yet, or being removed.
const PART: &str = ".part";

/// The form of [`Record`], with the instance in it: another number whenever a record of the release
/// before is read otherwise. A release that changes it reads the form before too, or an upgrade
/// ends what runs. And a form is read one bundle before the first that writes it, or the agent that is
/// put back when a raise fails ends what the newer one has started.
const FORM: u32 = 3;

/// Written and synced before anything runs.
#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Record {
    form: u32,
    asked: Instance,
    slot: u32,
    image: Option<Hash>,
    stop_signal: u8,
    /// The machine's boot. In another one nothing of it runs, whatever the other files say.
    boot: String,
    /// The folder of the `runsc` that started it, and of its `ng-super`. That one is asked to end it, by
    /// whichever agent: another may not know how to speak with its gVisor.
    runtime: PathBuf,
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

    /// Whose execution it is and what it had, from a record of any form that has them as this one does.
    fn whose(text: &[u8]) -> Option<Whose> {
        #[derive(Deserialize)]
        struct Known {
            asked: Asked,
            slot: u32,
        }
        #[derive(Deserialize)]
        struct Asked {
            id: Id,
            generation: u64,
            mounts: Vec<At>,
        }
        #[derive(Deserialize)]
        struct At {
            volume: Id,
        }
        let Known { asked, slot } = serde_json::from_slice(text).ok()?;
        let volumes = asked.mounts.into_iter().map(|m| m.volume).collect();
        Some(Whose { instance: asked.id, generation: asked.generation, range: UserRange::at(slot)?, volumes })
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
    /// `runsc`'s own state, a folder for each execution: it leaves a mount there, which goes with it.
    /// In memory, since the state repeats the spec.
    pub runsc_root: PathBuf,
    /// The folder in memory of its spec and of its secrets' files.
    pub bundle: PathBuf,
}

/// Tries again for a while what fails because a process has not quite gone, or has just made a file
/// where all are being removed.
pub(crate) fn patiently(mut op: impl FnMut() -> io::Result<()>) -> io::Result<()> {
    for _ in 0..200 {
        match op() {
            Err(e) if matches!(e.kind(), ErrorKind::ResourceBusy | ErrorKind::DirectoryNotEmpty) => sleep(Duration::from_millis(10)),
            Err(e) if e.kind() == ErrorKind::NotFound => return Ok(()),
            done => return done,
        }
    }
    op()
}

/// Takes the status of a process that has ended, which the kernel keeps for whoever started it. By
/// its descriptor and not its number, which may be another's by now. For one that an earlier agent
/// started there is nothing to take.
pub(crate) fn reap(process: &OwnedFd) {
    let _ = waitid(WaitId::PidFd(process.as_fd()), WaitIdOptions::EXITED);
}

fn sync(folder: &Path) -> io::Result<()> {
    File::open(folder)?.sync_all()
}

/// Mounts the filesystem for secrets with this size, or gives it to the one that an agent before this
/// one mounted.
pub(crate) fn mount_private(d: &Dirs, size: u64) -> io::Result<()> {
    let (at, how) = (d.private(), MountFlags::NOSUID | MountFlags::NODEV | MountFlags::NOEXEC);
    if fs::metadata(&at)?.dev() != fs::metadata(&d.run)?.dev() {
        let options = std::ffi::CString::new(format!("size={size}"))?;
        return Ok(mount_remount(&at, how, options.as_c_str())?);
    }
    // A kernel that cannot promise `noswap` refuses this.
    let options = std::ffi::CString::new(format!("noswap,mode=0700,size={size}"))?;
    Ok(mount("nextgen", &at, "tmpfs", how, options.as_c_str())?)
}

fn now_ms() -> u128 {
    SystemTime::now().duration_since(UNIX_EPOCH).map_or(0, |d| d.as_millis())
}

fn boot() -> io::Result<String> {
    Ok(fs::read_to_string("/proc/sys/kernel/random/boot_id")?.trim().to_owned())
}

impl Place {
    pub fn of(id: ExecId, d: &Dirs) -> Place {
        let name = hex(&id.0.0);
        Place {
            folder: d.state.join(EXECUTIONS).join(&name),
            runsc_root: d.private().join("x").join(&name),
            bundle: d.private().join("b").join(&name),
            name,
        }
    }

    /// The mount point of its own filesystem.
    pub fn own(&self) -> PathBuf {
        self.folder.join("f")
    }

    pub fn root(&self) -> PathBuf {
        self.folder.join("f/root")
    }

    pub fn hosts(&self) -> PathBuf {
        self.folder.join("f/hosts")
    }

    pub fn resolver(&self) -> PathBuf {
        self.folder.join("f/resolver")
    }

    pub fn hostname(&self) -> PathBuf {
        self.folder.join("f/hostname")
    }

    /// The folder of the declared files' copies.
    pub fn files(&self) -> PathBuf {
        self.folder.join("f/m")
    }

    /// The copy for the mount with this number.
    pub fn file(&self, mount: usize) -> PathBuf {
        self.folder.join(format!("f/m/{mount}"))
    }

    /// The folder of the files of secrets.
    pub fn secrets(&self) -> PathBuf {
        self.bundle.join("secrets")
    }

    /// Opens its hosts file to write it, while the application runs. On its filesystem a gVisor
    /// process could write, so nothing there is trusted to be what root made.
    pub fn open_hosts(&self) -> io::Result<File> {
        let folder = openat2(CWD, &self.folder, OFlags::PATH | OFlags::DIRECTORY | OFlags::CLOEXEC, Mode::empty(), ResolveFlags::empty())?;
        let how = ResolveFlags::BENEATH | ResolveFlags::NO_SYMLINKS;
        let f = File::from(openat2(&folder, "f/hosts", OFlags::WRONLY | OFlags::NONBLOCK | OFlags::CLOEXEC, Mode::empty(), how)?);
        if f.metadata()?.is_file() { Ok(f) } else { Err(io::Error::other("it is no file")) }
    }

    /// What it is called inside: a part of its own name, so that two executions of one instance
    /// are told apart.
    pub fn host(&self) -> String {
        format!("i-{}", &self.name[20..])
    }

    /// Its cgroup as the OCI spec names it.
    pub fn cgroup_name(&self) -> String {
        format!("/{}/{}", group::SLICE, self.group())
    }

    fn group(&self) -> String {
        format!("i-{}", self.name)
    }

    fn own_group(&self) -> String {
        format!("s-{}", self.name)
    }

    pub fn cgroup(&self) -> PathBuf {
        group::path(&self.group())
    }

    /// The supervisor's.
    pub fn own_cgroup(&self) -> PathBuf {
        group::path(&self.own_group())
    }

    fn part(&self) -> PathBuf {
        self.folder.with_extension(&PART[1..])
    }

    /// Makes the folder with its record and its lock, whole or not at all.
    pub fn make(&self, e: &Execution, runtime: &Path) -> io::Result<()> {
        let part = self.part();
        let record = Record { form: FORM, asked: e.asked.clone(), slot: e.range.slot(), image: e.manifest, stop_signal: e.stop_signal, boot: boot()?, runtime: runtime.to_owned() };
        DirBuilder::new().mode(0o700).create(&part)?;
        File::create(part.join("lock"))?;
        let mut f = File::create(part.join("record"))?;
        f.write_all(&serde_json::to_vec(&record)?)?;
        f.sync_all()?;
        sync(&part)?;
        fs::rename(&part, &self.folder)?;
        self.folder.parent().map_or(Ok(()), sync)
    }

    /// The folder of the runtime that it was started with.
    pub fn runtime(&self) -> io::Result<PathBuf> {
        let (record, _) = Record::read(&fs::read(self.folder.join("record"))?).map_err(io::Error::other)?;
        Ok(record.runtime)
    }

    /// Removes the folder: from the first step on, it is no execution any more. What cannot be
    /// removed after that goes when an agent starts.
    pub fn remove(&self) -> io::Result<()> {
        fs::rename(&self.folder, self.part())?;
        self.folder.parent().map_or(Ok(()), sync)?;
        let _ = fs::remove_dir_all(self.part());
        Ok(())
    }

    /// Both cgroups, new.
    pub fn make_cgroups(&self, limits: &Limits) -> io::Result<()> {
        group::make_slice()?;
        fs::create_dir(self.own_cgroup())?;
        // `runsc run` is in it, and holds the spec with its secrets.
        fs::write(self.own_cgroup().join("memory.swap.max"), "0")?;
        group::make(&self.group(), limits.memory, limits.processes, limits.cpu)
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
                return Ok(Life::Supervised(Started { supervisor, cgroup: self.cgroup() }));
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
        let at = number("at")?.cast_signed();
        // One that ended by itself just before it would have been asked keeps its own end.
        let drained = fs::read_to_string(self.folder.join("drained")).ok().and_then(|t| t.parse::<i64>().ok()).is_some_and(|since| since <= at);
        Ok(Over::Ended(EndRecord {
            exit,
            drained,
            ended_at_ms: at,
            ran: Duration::from_millis(number("ran")?),
            out_of_memory: number("killed")? > 0,
            // An end of the release before does not say.
            process_limit: word("refused").is_some_and(|n| n != "0"),
            memory_peak: number("peak")?,
            last_output: Vec::new(),
            not_kept: 0,
        }))
    }

    pub fn note_drained(&self) -> io::Result<()> {
        let mut f = File::create(self.folder.join("drained"))?;
        write!(f, "{}", now_ms())?;
        f.sync_all()?;
        sync(&self.folder)
    }

    /// Writes the end of one whose supervisor was lost, once nothing of it runs any more.
    pub fn write_lost(&self) -> io::Result<EndRecord> {
        self.kill_left();
        let (_, peak, killed) = self.memory();
        let at = now_ms();
        let new = self.folder.join("end.new");
        let mut f = File::create(&new)?;
        let refused = self.refused();
        write!(f, "lost 0\nat {at}\nran 0\nkilled {killed}\nrefused {refused}\npeak {peak}\n")?;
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
        group::kill(&self.group());
    }

    /// Ends all of one that nobody watches over. The supervisor's own cgroup goes first: it can
    /// still hold a `runsc run`, which would start the application after this.
    pub fn kill_left(&self) {
        group::kill(&self.own_group());
        self.kill_all();
    }

    /// Ends it, its supervisor too, and removes all there is of it.
    pub fn discard(&self) -> io::Result<()> {
        if let Ok(false) = fs::exists(&self.folder) {
            return Ok(());
        }
        self.clean()?;
        self.remove()
    }

    /// Gives back all it had on the machine but its record and its output, and ends what of it still
    /// runs. Safe to repeat.
    pub fn clean(&self) -> io::Result<()> {
        // In this order, as in `kill_left`.
        group::end(&self.own_group())?;
        group::end(&self.group())?;
        for mount in [self.own(), self.runsc_root.join("null-netns")] {
            patiently(|| match unmount(&mount, UnmountFlags::empty()) {
                // Not a mount, or not any more.
                Ok(()) | Err(Errno::INVAL) => Ok(()),
                Err(e) => Err(e.into()),
            })?;
        }
        patiently(|| fs::remove_dir_all(&self.runsc_root))?;
        patiently(|| fs::remove_dir_all(&self.bundle))?;
        patiently(|| fs::remove_dir_all(self.own()))?;
        patiently(|| fs::remove_file(self.folder.join("disk")))
    }

    /// Sends its first process a signal. False: there is none to take it, or gVisor does not answer.
    pub fn signal(&self, signal: u8) -> bool {
        let runsc = |folder: PathBuf| {
            let mut c = Command::new(folder.join("runsc"));
            c.arg("--root").arg(&self.runsc_root).args(["kill", &self.name, &signal.to_string()]);
            c.stdin(Stdio::null()).stdout(Stdio::null()).stderr(Stdio::null()).spawn()
        };
        // It asks gVisor, which would not answer were it taken, or stopped.
        let Ok(mut asks) = self.runtime().and_then(runsc) else { return false };
        let limit = Timespec { tv_sec: crate::KILL_WITHIN.as_secs().cast_signed(), tv_nsec: 0 };
        let done = Pid::from_raw(asks.id().cast_signed())
            .and_then(|pid| pidfd_open(pid, PidfdFlags::empty()).ok())
            .is_some_and(|process| poll(&mut [PollFd::new(&process, PollFlags::IN)], Some(&limit)).is_ok_and(|n| n > 0));
        if !done {
            let _ = asks.kill();
        }
        asks.wait().is_ok_and(|s| s.success())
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
            reap(&process);
        }
        gone
    }

    pub fn memory(&self) -> (u64, u64, u32) {
        let read = |file: &str| fs::read_to_string(self.cgroup().join(file)).unwrap_or_default();
        let number = |file: &str| read(file).trim().parse().unwrap_or(0);
        let killed = read("memory.events").lines().find_map(|l| l.strip_prefix("oom_kill ")?.parse().ok()).unwrap_or(0);
        (number("memory.current"), number("memory.peak"), killed)
    }

    /// How often a process or a thread of it could not start, since it had as many as it may.
    fn refused(&self) -> u64 {
        let events = fs::read_to_string(self.cgroup().join("pids.events")).unwrap_or_default();
        events.lines().find_map(|l| l.strip_prefix("max ")?.parse().ok()).unwrap_or(0)
    }

    /// The last bytes it wrote, at most this many.
    pub fn last_output(&self, most: u32) -> Vec<u8> {
        crate::output::part(&self.folder, OutputFrom::End, most).map(|(_, bytes, _)| bytes).unwrap_or_default()
    }

    pub fn not_kept(&self) -> u32 {
        fs::read_to_string(self.folder.join("not-kept")).ok().and_then(|t| t.parse().ok()).unwrap_or(0)
    }
}

/// What this place holds, for an agent that starts. None: it never ran. An error: nobody could watch
/// over it.
fn look(id: ExecId, at: &Place, text: &[u8], life: &Life, boot: &str) -> Result<Option<Found>, String> {
    let running = if let Life::Supervised(started) = life { Some(started.clone()) } else { None };
    let (mut record, range) = Record::read(text)?;
    if let Some(ms) = fs::read_to_string(at.folder.join("grace")).ok().and_then(|t| t.parse().ok()) {
        record.asked.stop_grace_ms = ms;
    }
    let ran = running.is_some() || record.boot != boot || at.folder.join("begun").exists();
    let started = running.is_some() || !matches!(at.over().map_err(|e| e.to_string())?, Over::NotStarted { .. });
    Ok((ran && started).then(|| Found {
        id,
        asked: record.asked,
        range,
        image: record.image,
        stop_signal: record.stop_signal,
        runtime: record.runtime,
        was_ready: at.folder.join("ready").exists(),
        let_go: at.folder.join("let-go").exists(),
        running,
    }))
}

/// The runtime of every record that has no end yet. An error: one of them cannot be read. With the end
/// written, only a `runsc delete` may still be wanted, and `clean` does without it.
pub(crate) fn runtimes(d: &Dirs) -> io::Result<BTreeSet<PathBuf>> {
    let all = fs::read_dir(d.state.join(EXECUTIONS))?.map(|entry| Ok(entry?.path()));
    // What is being made or removed is not running.
    let is_over = |p: &PathBuf| p.to_string_lossy().ends_with(PART) || p.join("end").exists();
    let whole = all.filter(|p: &io::Result<PathBuf>| !p.as_ref().is_ok_and(is_over));
    whole.map(|folder| Place { name: String::new(), folder: folder?, runsc_root: PathBuf::new(), bundle: PathBuf::new() }.runtime()).collect()
}

pub(crate) fn found(d: &Dirs) -> io::Result<Machine> {
    let boot = boot()?;
    let mut all = Machine::default();
    for entry in fs::read_dir(d.state.join(EXECUTIONS))? {
        let entry = entry?;
        let name = entry.file_name().to_string_lossy().into_owned();
        if name.ends_with(PART) {
            if let Err(e) = fs::remove_dir_all(entry.path()) {
                all.strange.push((name, e.to_string()));
            }
            continue;
        }
        let Ok(id) = serde_json::from_value(serde_json::Value::String(name.clone())).map(ExecId) else {
            all.strange.push((name, "it is not named as an execution is".to_owned()));
            continue;
        };
        let at = Place::of(id, d);
        let text = fs::read(at.folder.join("record")).map_err(|e| format!("its record: {e}"));
        // The supervisor of an agent that was killed may be on its way. It finds the lock held here,
        // or the folder gone, and starts nothing.
        let life = at.life().map_err(|e| format!("its lock: {e}"));
        let why = match (&text, &life) {
            (Ok(text), Ok(life)) => match look(id, &at, text, life, &boot) {
                Ok(Some(found)) => {
                    all.executions.push(found);
                    continue;
                }
                Ok(None) => None,
                Err(why) => Some(why),
            },
            (Err(why), _) | (_, Err(why)) => Some(why.clone()),
        };
        match (at.discard(), why) {
            (Ok(()), None) => {}
            (Ok(()), Some(why)) => all.unread.push((id, why)),
            (Err(e), why) => {
                let why = why.map_or_else(|| e.to_string(), |why| format!("{why}; {e}"));
                all.aside.push(Aside { id, of: text.ok().and_then(|t| Record::whose(&t)), why });
            }
        }
    }
    all.executions.sort_by_key(|f| f.id);
    Ok(all)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::symlink;

    /// What a taken gVisor process might leave on the execution's own filesystem, were it ever able
    /// to: root writes to none of it.
    #[test]
    fn the_hosts_file_is_reached_through_no_link() {
        let folder = std::env::temp_dir().join(format!("ng-hosts-{}", std::process::id()));
        let d = Dirs { state: folder.clone(), run: folder.clone(), programs: folder.clone(), runtime: folder.clone() };
        let at = Place::of(ExecId(ng_model::Id([7; 16])), &d);
        fs::create_dir_all(at.own()).expect("a folder");
        let node = folder.join("node");
        fs::write(&node, "the node's").expect("a file");

        fs::write(at.hosts(), "its own").expect("a file");
        assert!(at.open_hosts().is_ok());
        fs::remove_file(at.hosts()).expect("removed");
        symlink(&node, at.hosts()).expect("a link");
        assert!(at.open_hosts().is_err(), "a link in place of the file");
        fs::remove_dir_all(at.own()).expect("removed");
        fs::create_dir(folder.join("other")).expect("a folder");
        fs::write(folder.join("other/hosts"), "the node's").expect("a file");
        symlink(folder.join("other"), at.own()).expect("a link");
        assert!(at.open_hosts().is_err(), "a link in place of the folder");
        fs::remove_dir_all(&folder).expect("removed");
    }

    /// Else a failure of its own would be told as its machine's, and a job that is done run again.
    #[test]
    fn what_ended_before_its_drain_keeps_its_own_end() {
        let folder = std::env::temp_dir().join(format!("ng-drained-{}", std::process::id()));
        let d = Dirs { state: folder.clone(), run: folder.clone(), programs: folder.clone(), runtime: folder.clone() };
        let at = Place::of(ExecId(ng_model::Id([7; 16])), &d);
        fs::create_dir_all(&at.folder).expect("a folder");
        let drained = |ended: u128| {
            fs::write(at.folder.join("end"), format!("code 0\nat {ended}\nran 5\nkilled 0\nrefused 0\npeak 1\n")).expect("an end");
            let Ok(Over::Ended(end)) = at.over() else { panic!("no end") };
            end.drained
        };
        let before = now_ms();
        assert!(!drained(before), "one with no drain");
        at.note_drained().expect("noted");
        assert!(!drained(before - 1), "one that ended before it");
        assert!(drained(now_ms()), "one that ended after it");
        crate::note_kept(ExecId(ng_model::Id([7; 16])), &d).expect("noted");
        assert!(!drained(now_ms()), "one that outlived it");
        fs::remove_dir_all(&folder).expect("removed");
    }
}
