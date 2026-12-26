//! Volumes in use that are held still, or suspended for a moment, and let go again whoever of our
//! programs is killed or stopped (ADR 0006). What is done to them, and the order in which it is undone,
//! were tried in `experiments/x9-frozen-set`.
//!
//! LVM suspends a volume while it makes, extends or removes a snapshot of it, and a freeze stops the
//! writes to a file system until it is thawed. Both outlive the process that asked for them. So nothing
//! does either to a volume in use but through a [`Window`]:
//!
//! 1. The agent writes down what is to be done, in memory, and has systemd start a timer. **No timer, no
//!    freeze.**
//! 2. A process of its own, the freezer, does it all and undoes it. It gives up after [`FREEZER_ENDS`].
//! 3. The agent undoes it at [`AGENT_ENDS`], and at [`TIMER_ENDS`] what systemd starts does, which needs
//!    neither of the two. Whoever undoes it first ends every process of the freezer's session, stopped
//!    ones too.
//!
//! All times count from just before the timer was started. What stays outside: a disk that does not
//! answer holds up the thaw as it holds up the writes.

use crate::fs::is_mounted;
use ng_nodeproto::v1::{Fault, Reason};
use rustix::fs::{MemfdFlags, memfd_create};
use rustix::process::{Pid, Signal, kill_process, setsid};
use rustix::time::{ClockId, clock_gettime};
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;
use std::fs::{self, File, OpenOptions};
use std::io::{ErrorKind, Read, Seek, SeekFrom, Write};
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::{DirBuilderExt, OpenOptionsExt};
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::thread::sleep;
use std::time::{Duration, Instant};

/// When the freezer kills the tool that it waits for, and undoes what was done.
const FREEZER_ENDS: Duration = Duration::from_millis(8000);
/// When the agent does.
const AGENT_ENDS: Duration = Duration::from_millis(9000);
/// When systemd starts what does. An application waits for no more than 10 s.
const TIMER_ENDS: Duration = Duration::from_millis(9500);
/// How long an undo waits for what it killed before it goes on: such a process may wait itself for what
/// the undo is about to let go.
const GONE_WITHIN: Duration = Duration::from_millis(200);
/// How long each tool of an undo has.
const UNDO_TOOL: Duration = Duration::from_secs(2);
/// How long a call of the job tries again while another command has the group's lock. systemd starts one
/// of its own (`vgchange -aay --autoactivation event`) each time that LVM has written something down, so
/// also after each snapshot of a set. One that has not got the lock has done nothing.
const LOCKED_FOR: Duration = Duration::from_secs(1);
/// How long the agent goes on undoing before it says that it cannot, and tries again later.
const UNDO_WITHIN: Duration = Duration::from_secs(60);
/// Between two tries of an undo.
const UNDO_EACH: Duration = Duration::from_millis(50);
const LOOK_EACH: Duration = Duration::from_millis(2);
const LOCK_EACH: Duration = Duration::from_millis(10);

/// The words of the program that this is part of: what does a job, and what undoes one.
const FREEZE: &str = "freeze";
const THAW: &str = "thaw";

/// One volume that a job holds still.
#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Member {
    /// Its logical volume, and that of its snapshot.
    pub origin: String,
    pub snapshot: String,
    pub at: PathBuf,
}

/// What is done in one window.
#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Job {
    pub group: String,
    pub members: Vec<Member>,
    /// Each file system is frozen before the first call and thawed after the last. Without it only the
    /// calls themselves hold anything still.
    pub freezes: bool,
    /// Commands, one after another. The first that fails ends the job.
    pub calls: Vec<Vec<String>>,
}

/// How a job ended. By then nothing is frozen or suspended.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Over {
    /// Why it was undone. None: all was done, and each file system was still frozen after the last call.
    pub why: Option<String>,
    /// Just before the first volume was held still, by [`now_ms`].
    pub from_ms: u64,
    pub held_ms: u64,
}

/// A line of the file. Each writer adds its own and takes nothing away.
#[derive(Debug, Serialize, Deserialize)]
enum Line {
    Job { job: Job, armed_ms: u64, unit: String },
    /// The freezer, before it does anything: its process, whose session is all of it, and when that
    /// started, since a number is used again.
    Begins { pid: u32, started: u64 },
    /// Whoever undoes the job begins to. A freezer that has not frozen anything by then does not.
    Undoes,
    Over(Over),
}

/// What a file says.
struct Told {
    job: Job,
    armed_ms: u64,
    unit: String,
    begins: Option<(u32, u64)>,
    undoes: bool,
    over: Option<Over>,
}

/// The clock that counts since the machine's boot, which nobody sets, in milliseconds.
pub fn now_ms() -> u64 {
    ms_of(ClockId::Boottime)
}

fn ms_of(clock: ClockId) -> u64 {
    let t = clock_gettime(clock);
    t.tv_sec.unsigned_abs() * 1000 + t.tv_nsec.unsigned_abs() / 1_000_000
}

fn not_frozen(why: &str) -> Fault {
    crate::no(Reason::NotFrozen, why)
}

/// What an earlier agent or this one does to volumes in use. One job at a time: the agent holds its
/// state's lock, and calls this from one place.
#[derive(Clone, Debug)]
pub struct Window {
    /// The program that has the words `freeze FILE` and `thaw FILE`.
    pub program: PathBuf,
    /// In memory: a restart of the machine ends every freeze.
    pub file: PathBuf,
}

impl Window {
    /// Does the job, or undoes what was done of it. Nothing is frozen or suspended when this returns
    /// with `Ok`.
    pub fn through(&self, job: Job, lock: &File) -> Result<Over, Fault> {
        self.settle(lock)?;
        let armed_ms = now_ms();
        let unit = format!("nextgen-thaw-{armed_ms}");
        self.write(&Line::Job { job, armed_ms, unit: unit.clone() }).map_err(|e| crate::failed("the freezer's file", &e))?;
        let done = self.arm(&unit).and_then(|()| self.freezer(armed_ms, lock));
        // Whatever came of it: what is not over is undone here.
        let over = self.settle(lock)?;
        done?;
        over.ok_or_else(|| Fault::internal("the freezer's file is gone"))
    }

    fn write(&self, job: &Line) -> std::io::Result<()> {
        if let Some(folder) = self.file.parent() {
            fs::DirBuilder::new().recursive(true).mode(0o700).create(folder)?;
        }
        let new = self.file.with_extension("new");
        match fs::remove_file(&new) {
            Err(e) if e.kind() != ErrorKind::NotFound => return Err(e),
            Ok(()) | Err(_) => {}
        }
        let mut f = OpenOptions::new().write(true).create_new(true).mode(0o600).open(&new)?;
        f.write_all(&line(job)?)?;
        fs::rename(&new, &self.file)
    }

    /// Has systemd undo the job at its time, with nobody of ours awake.
    fn arm(&self, unit: &str) -> Result<(), Fault> {
        let (program, file) = (crate::text(&self.program)?, crate::text(&self.file)?);
        let path = std::env::var("PATH").unwrap_or_default();
        // A time, and not a span from now: that begins anew whenever systemd reads its units again, which a
        // raise has it do, and many a package. This is the clock that it takes a time since the boot by.
        let at = ms_of(ClockId::Monotonic) + millis(TIMER_ENDS);
        let mut command = Command::new("timeout");
        command.args(["-s", "KILL", "5", "systemd-run", "--quiet", "--collect", "--timer-property=AccuracySec=50ms"]);
        command.args([format!("--unit={unit}"), format!("--on-boot={at}ms"), format!("--setenv=PATH={path}")]);
        let out = command.args([program, THAW, file]).stdin(Stdio::null()).output().map_err(|e| crate::failed("systemd-run", &e))?;
        if out.status.success() {
            return Ok(());
        }
        Err(not_frozen(&format!("no timer of systemd undoes it, so nothing was frozen: {}: {}", out.status, String::from_utf8_lossy(&out.stderr).trim())))
    }

    /// Starts the freezer, and waits for it no longer than the agent may.
    fn freezer(&self, armed_ms: u64, lock: &File) -> Result<(), Fault> {
        let words = |e: std::io::Error| crate::failed("the freezer", &e);
        let mut command = Command::new(&self.program);
        // Its words go into the file: a pipe that nobody reads could stop it before the thaw.
        command.arg(FREEZE).arg(&self.file).stdin(lock.try_clone().map_err(words)?).stdout(Stdio::null()).stderr(Stdio::null());
        let mut child = command.spawn().map_err(words)?;
        while now_ms() < armed_ms + millis(AGENT_ENDS) {
            if child.try_wait().map_err(words)?.is_some() {
                return Ok(());
            }
            sleep(LOOK_EACH);
        }
        let undone = self.settle_of(lock);
        // It has gone by now, or is in the kernel, where nobody can wait for it.
        let _ = child.kill().and_then(|()| child.try_wait());
        undone
    }

    /// Undoes what is left of a job, whoever began it, and has its timer do nothing more. How it ended.
    /// None: there was none.
    pub fn settle(&self, lock: &File) -> Result<Option<Over>, Fault> {
        self.settle_of(lock)?;
        let Some(told) = read(&self.file)? else { return Ok(None) };
        // No other job begins while this one's could still be undone: it would be that one that is.
        for kind in ["timer", "service"] {
            let unit = format!("{}.{kind}", told.unit);
            let (exit, _, said) = crate::end_of("systemctl", &["stop", &unit], lock).map_err(|e| crate::failed("systemctl", &e))?;
            // 5: it is not there, as after it ran.
            if exit != 0 && exit != 5 {
                return Err(Fault::internal(&format!("systemctl stop {unit}: exit {exit}: {said}")));
            }
        }
        fs::remove_file(&self.file).map_err(|e| crate::failed("the freezer's file", &e))?;
        Ok(told.over)
    }

    fn settle_of(&self, lock: &File) -> Result<(), Fault> {
        undo(&self.file, Some(lock), Some(UNDO_WITHIN)).map_err(|e| Fault::internal(&format!("a volume may still be held: {e}")))
    }
}

fn millis(d: Duration) -> u64 {
    u64::try_from(d.as_millis()).unwrap_or(u64::MAX)
}

fn line(what: &Line) -> std::io::Result<Vec<u8>> {
    let mut text = serde_json::to_vec(what)?;
    text.push(b'\n');
    Ok(text)
}

/// Adds a line, in one write.
fn say(file: &Path, what: &Line) -> Result<(), String> {
    let words = |e: std::io::Error| format!("{}: {e}", file.display());
    OpenOptions::new().append(true).open(file).and_then(|mut f| f.write_all(&line(what)?)).map_err(words)
}

/// None: there is no file.
fn read(file: &Path) -> Result<Option<Told>, Fault> {
    let text = match fs::read_to_string(file) {
        Err(e) if e.kind() == ErrorKind::NotFound => return Ok(None),
        text => text.map_err(|e| crate::failed("the freezer's file", &e))?,
    };
    told(&text).map(Some).map_err(|e| Fault::internal(&format!("{}: {e}", file.display())))
}

fn told(text: &str) -> Result<Told, String> {
    let mut lines = text.lines().map(|l| serde_json::from_str::<Line>(l).map_err(|e| e.to_string()));
    let Some(Line::Job { job, armed_ms, unit }) = lines.next().transpose()? else { return Err("it does not begin with a job".to_owned()) };
    let mut told = Told { job, armed_ms, unit, begins: None, undoes: false, over: None };
    for line in lines {
        match line? {
            Line::Job { .. } => return Err("it has two jobs".to_owned()),
            Line::Begins { pid, started } => told.begins = Some((pid, started)),
            Line::Undoes => told.undoes = true,
            // The first says how it was. A second only undid it once more.
            Line::Over(over) => _ = told.over.get_or_insert(over),
        }
    }
    Ok(told)
}

// ---- The tools. ----

/// A tool that was killed and has not gone yet: it is in the kernel.
type Stuck = Vec<Child>;

/// Runs a tool until then at most, with this input or our own. The error is why it did not do it, and
/// whether it ended by itself.
fn tool(words: &[&str], until: Instant, input: Option<&File>, stuck: &mut Stuck) -> Result<String, String> {
    let name = words.join(" ");
    let mut run = || -> std::io::Result<(Option<i32>, String)> {
        // Not a pipe: one that is stuck would keep its end open, and the read would wait for it.
        let mut said = File::from(memfd_create("said", MemfdFlags::CLOEXEC)?);
        let (first, rest) = words.split_first().ok_or_else(|| std::io::Error::other("no command"))?;
        let mut command = Command::new(first);
        command.args(rest).env("LC_ALL", "C").stdout(said.try_clone()?).stderr(said.try_clone()?);
        if let Some(input) = input {
            command.stdin(input.try_clone()?);
        }
        let mut child = command.spawn()?;
        let mut limit = until;
        let mut killed = false;
        let ended = loop {
            if let Some(status) = child.try_wait()? {
                break if killed { None } else { Some(status.code().unwrap_or(-1)) };
            }
            if limit <= Instant::now() {
                if killed {
                    stuck.push(child);
                    break None;
                }
                child.kill()?;
                (killed, limit) = (true, Instant::now() + GONE_WITHIN);
            }
            sleep(LOOK_EACH);
        };
        let mut text = Vec::new();
        said.seek(SeekFrom::Start(0))?;
        said.take(1 << 20).read_to_end(&mut text)?;
        Ok((ended, String::from_utf8_lossy(&text).into_owned()))
    };
    let (ended, said) = run().map_err(|e| format!("{name}: {e}"))?;
    let short = || said.trim().replace('\n', " / ").chars().take(300).collect::<String>();
    match ended {
        Some(0) => Ok(said),
        Some(exit) => Err(format!("{name}: exit {exit}: {}", short())),
        None => Err(format!("{name}: it was killed at the time it had: {}", short())),
    }
}

/// The names that the device mapper has for a member's devices, the lower first. It doubles a name's own
/// hyphens.
pub(crate) fn devices(group: &str, m: &Member) -> [String; 4] {
    let name = |lv: &str, layer: &str| format!("{}-{}{layer}", group.replace('-', "--"), lv.replace('-', "--"));
    [name(&m.origin, "-real"), name(&m.snapshot, "-cow"), name(&m.origin, ""), name(&m.snapshot, "")]
}

/// The state of every device of the device mapper, by its name: `L` for a table that is live, `I` for one
/// that is loaded and is not, `s` for one that is suspended. `/sys/block` lacks those without a table.
pub(crate) fn device_states(input: Option<&File>) -> Result<BTreeMap<String, String>, String> {
    let words = ["dmsetup", "info", "-c", "--noheadings", "--separator", " ", "-o", "name,attr"];
    let said = tool(&words, Instant::now() + UNDO_TOOL, input, &mut Vec::new())?;
    Ok(said.lines().filter_map(|l| l.trim().split_once(' ')).map(|(n, a)| (n.to_owned(), a.trim().to_owned())).collect())
}

/// Lets every member go, in the one order that is safe. A tool that was killed may have loaded a table
/// for the origin that stands on a device with none yet, and a resume switches to what is loaded: the
/// application would get I/O errors. So what was loaded is dropped first. A suspend froze the file system
/// too, and a thaw says "not frozen" while one of two is left: so the resume goes before the thaw.
fn let_go(job: &Job, input: Option<&File>, stuck: &mut Stuck) -> Result<(), String> {
    let mut wrong = Vec::new();
    let run = |words: &[&str], stuck: &mut Stuck| tool(words, Instant::now() + UNDO_TOOL, input, stuck);
    let states = device_states(input).or_else(|_| device_states(input))?;
    let ours: Vec<(String, &str)> = job.members.iter().flat_map(|m| devices(&job.group, m)).filter_map(|n| Some((n.clone(), states.get(&n)?.as_str()))).collect();
    for (word, state) in [("clear", 'I'), ("resume", 's')] {
        for (name, _) in ours.iter().filter(|(_, has)| has.contains(state)) {
            // One without a table takes no resume, and holds up nobody.
            if let Err(why) = run(&["dmsetup", word, name], stuck)
                && !why.contains("Invalid argument")
            {
                wrong.push(why);
            }
        }
    }
    let mounted: Vec<&str> = job.members.iter().filter(|m| is_mounted(&m.at)).filter_map(|m| m.at.to_str()).collect();
    // Each once, so that all go on, and then each until it says twice that it is not frozen.
    for at in &mounted {
        let _ = run(&["fsfreeze", "-u", at], stuck);
    }
    for at in &mounted {
        let mut not = 0;
        for _ in 0..10 {
            match run(&["fsfreeze", "-u", at], stuck) {
                Ok(_) => not = 0,
                Err(why) if why.contains("Invalid argument") => not += 1,
                Err(why) => {
                    wrong.push(why);
                    break;
                }
            }
            if not == 2 {
                break;
            }
        }
    }
    if wrong.is_empty() { Ok(()) } else { Err(wrong.join("; ")) }
}

// ---- The freezer, `ng-agent freeze FILE`. ----

/// Does the job of the file, and writes there how it ended.
pub fn freeze(file: &Path) -> Result<(), String> {
    // It has the state's lock, as each tool of an agent has, and by the agent's own name a drain would
    // take it for one that runs, and end nothing.
    fs::write("/proc/self/comm", "ng-freeze").map_err(|e| format!("a name of its own: {e}"))?;
    let words = |e: rustix::io::Errno| format!("a session of its own: {e}");
    let pid = setsid().map_err(words)?;
    let started = stat(pid.as_raw_nonzero().get().unsigned_abs()).ok_or("its own process cannot be read")?.started;
    say(file, &Line::Begins { pid: pid.as_raw_nonzero().get().unsigned_abs(), started })?;
    // Read after that line. Whoever undoes a job adds a line and then reads, so one of the two sees the
    // other: a freezer that was stopped here until after the timer freezes nothing.
    let told = read(file).map_err(|f| format!("{f:?}"))?.ok_or("its file is gone")?;
    if told.undoes || told.over.is_some() {
        return Err("it is too late: the job was undone".to_owned());
    }
    let left = (told.armed_ms + millis(FREEZER_ENDS)).saturating_sub(now_ms());
    say(file, &Line::Over(act(&told.job, Instant::now() + Duration::from_millis(left))))
}

/// Does the job, or undoes it. When this returns nothing is held any more. It may take longer than the
/// freezer has, and is ended then by the agent or by what systemd starts.
fn act(job: &Job, until: Instant) -> Over {
    let mut stuck = Vec::new();
    let from_ms = now_ms();
    let mut all = || -> Result<(), String> {
        for m in job.members.iter().filter(|_| job.freezes) {
            // What is above a folder that is no mount would be frozen in its place.
            let at = m.at.to_str().filter(|_| is_mounted(&m.at)).ok_or_else(|| format!("{} is no mount", m.at.display()))?;
            tool(&["fsfreeze", "-f", at], until, None, &mut stuck)?;
        }
        for call in &job.calls {
            let (words, began) = (call.iter().map(String::as_str).collect::<Vec<_>>(), Instant::now());
            while let Err(why) = tool(&words, until, None, &mut stuck) {
                if !why.contains("Can't get lock") || began.elapsed() > LOCKED_FOR {
                    return Err(why);
                }
                sleep(LOCK_EACH);
            }
        }
        // Each has to be frozen still. One that is not was thawed by somebody meanwhile, and what is in
        // its snapshot is of no one instant.
        let thaw = |m: &Member| tool(&["fsfreeze", "-u", m.at.to_str().unwrap_or_default()], Instant::now() + UNDO_TOOL, None, &mut stuck).err();
        let not: Vec<String> = job.members.iter().filter(|_| job.freezes).filter_map(thaw).collect();
        if not.is_empty() { Ok(()) } else { Err(format!("not every volume was frozen to the end: {}", not.join("; "))) }
    };
    let why = all().err();
    while why.is_some() {
        // One that is still in the kernel may finish a freeze there, so the last look is after its end.
        stuck.retain_mut(|child| matches!(child.try_wait(), Ok(None)));
        let have_gone = stuck.is_empty();
        if let_go(job, None, &mut stuck).is_ok() && have_gone {
            break;
        }
        sleep(UNDO_EACH);
    }
    Over { why, from_ms, held_ms: now_ms().saturating_sub(from_ms) }
}

// ---- What undoes a job. ----

/// `ng-agent thaw FILE`, which systemd starts at the job's end. It has no limit: were the disk to answer
/// late, a freeze that was in the kernel would stand from then on.
pub fn thaw(file: &Path) -> Result<(), String> {
    undo(file, None, None)
}

/// Undoes the job of the file, unless it is over.
fn undo(file: &Path, input: Option<&File>, within: Option<Duration>) -> Result<(), String> {
    let look = || read(file).map_err(|f| format!("{:?}: {}", f.reason, f.detail.map(|d| d.to_string()).unwrap_or_default()));
    if look()?.is_none_or(|t| t.over.is_some()) {
        return Ok(());
    }
    // Before the look at who began: see `freeze`.
    say(file, &Line::Undoes)?;
    let Some(told) = look()? else { return Ok(()) };
    let began = Instant::now();
    loop {
        let gone = end_freezer(file, told.begins);
        let done = let_go(&told.job, input, &mut Vec::new());
        // What had not gone may have finished a freeze or a suspend since.
        if gone && done.is_ok() {
            break;
        }
        if within.is_some_and(|w| began.elapsed() > w) {
            return Err(done.err().unwrap_or_else(|| "a tool of it does not end".to_owned()));
        }
        sleep(UNDO_EACH);
    }
    let from_ms = told.armed_ms;
    let over = Over { why: Some("it was not done in time, or what did it was ended".to_owned()), from_ms, held_ms: now_ms().saturating_sub(from_ms) };
    say(file, &Line::Over(over))
}

/// A process, by the kernel's word.
struct Stat {
    session: u32,
    started: u64,
    /// It has ended, and only its parent has not looked yet.
    ended: bool,
}

fn stat(pid: u32) -> Option<Stat> {
    let text = fs::read_to_string(format!("/proc/{pid}/stat")).ok()?;
    // Its name may hold anything, a parenthesis too.
    let words: Vec<&str> = text.rsplit_once(')')?.1.split_whitespace().collect();
    Some(Stat { session: words.get(3)?.parse().ok()?, started: words.get(19)?.parse().ok()?, ended: matches!(*words.first()?, "Z" | "X") })
}

/// Kills the freezer of this file and every process of its session, stopped ones too, and waits a moment
/// for them. Whether none is left. One that has not written its line yet is known by its words: it would
/// hold the state's lock, and the next agent would wait for that.
fn end_freezer(file: &Path, begins: Option<(u32, u64)>) -> bool {
    // As long as one of its session is there, no other process gets its number.
    let session = begins.filter(|(leader, started)| stat(*leader).is_none_or(|s| s.started == *started)).map(|(leader, _)| leader);
    let parts: [&[u8]; 4] = [b"", FREEZE.as_bytes(), file.as_os_str().as_bytes(), b""];
    let words = parts.join(&0);
    let is_its = |pid: u32| {
        let of_it = |s: Stat| !s.ended && (Some(s.session) == session || fs::read(format!("/proc/{pid}/cmdline")).is_ok_and(|w| w.ends_with(&words)));
        stat(pid).is_some_and(of_it)
    };
    let until = Instant::now() + GONE_WITHIN;
    loop {
        let all = fs::read_dir("/proc").into_iter().flatten().flatten().filter_map(|p| p.file_name().to_str()?.parse::<u32>().ok());
        let its: Vec<u32> = all.filter(|pid| is_its(*pid)).collect();
        if its.is_empty() {
            return true;
        }
        if until <= Instant::now() {
            return false;
        }
        for pid in its.into_iter().filter_map(|p| Pid::from_raw(p.cast_signed())) {
            let _ = kill_process(pid, Signal::KILL);
        }
        sleep(LOOK_EACH);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// What is resumed, cleared or frozen goes by these names, and a group's own name may have hyphens.
    #[test]
    fn a_member_s_devices_are_named_as_the_device_mapper_does() {
        let m = Member { origin: "ngv-ab".into(), snapshot: "ngsnap-ab".into(), at: "/x".into() };
        assert_eq!(devices("my-group", &m), ["my--group-ngv--ab-real", "my--group-ngsnap--ab-cow", "my--group-ngv--ab", "my--group-ngsnap--ab"]);
    }

    #[test]
    fn a_file_says_how_its_job_first_ended() {
        let job = Job { group: "g".into(), members: vec![], freezes: true, calls: vec![] };
        let over = |why: Option<&str>| Line::Over(Over { why: why.map(str::to_owned), from_ms: 5, held_ms: 1 });
        let file = |lines: &[Line]| lines.iter().flat_map(|l| line(l).expect("a line")).map(char::from).collect::<String>();
        let first = || Line::Job { job: job.clone(), armed_ms: 1, unit: "u".into() };
        let begun = told(&file(&[first(), Line::Begins { pid: 7, started: 9 }])).expect("a job");
        assert!(begun.begins == Some((7, 9)) && !begun.undoes && begun.over.is_none());
        let ended = told(&file(&[first(), Line::Undoes, over(Some("late")), over(None)])).expect("a job");
        assert!(ended.undoes && ended.over.is_some_and(|o| o.why.is_some()));
        assert!(told("").is_err());
    }
}
