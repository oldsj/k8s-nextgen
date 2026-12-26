//! Runs of backups on this node (ADR 0006): what the set orders, and how each ended. What holds the
//! volumes still is this program under a word of its own, in a process of its own, and so is what lets
//! them go: neither may end with the agent.
//!
//! One run at a time: the repositories are asked for the newest backup that the order names, then every
//! volume gets a snapshot, all at one instant, and each is sent by `restic` and read back by another.
//! **A run is written down before it begins and once it has ended.** One that was cut off is told as cut
//! and never gone on with.
//!
//! And the restores: a volume whose data is to come from a backup is made here, since one `restic` runs at
//! a time. **A restore goes before the backups:** somebody waits for it, with an application that is held.
//! One that has failed is tried again without end, and a run of backups has its turn between two tries, or
//! what is lost of one tenant's would stop everybody's.

use crate::confined::{self, Shut};
use crate::node::Node;
use crate::volumes::{Volumes, Waiting};
use crate::wake::Waker;
use ng_model::{Hash, Id};
use ng_nodeproto::bounded::{AtMost, Detail, Repository};
use ng_nodeproto::v1::{Backup, BackupEnd, BackupPhase, BackupState, Fault, MadeFrom, Member, MemberEnd, Reason, RepositoryKey, Target, Tool, Volume};
use ng_sandbox::group;
use ng_volume::Window;
use ng_volume::freeze::{self, now_ms};
use ng_volume::restic::{self, CA, CACHE, DATA, Step, Tags};
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, BTreeSet};
use std::ffi::OsString;
use std::fs::{self, DirBuilder, File, OpenOptions};
use std::io::{ErrorKind, Read, Write};
use std::num::NonZeroU32;
use std::os::unix::fs::{DirBuilderExt, OpenOptionsExt};
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::{Duration, Instant};

/// The cgroup of `restic`, and its name in the bundle.
const RESTIC: &str = "restic";
/// Enough for a volume with a million files, where 256 MiB were not (PLAN.md, row m8). What Go's own runtime
/// aims to stay below is three quarters of it.
const MEMORY: u64 = 512 << 20;
const PROCESSES: u32 = 64;
const FILES: u32 = 4096;
const WEIGHT: NonZeroU32 = NonZeroU32::new(10).expect("not zero");

/// A run that takes longer is over.
const RUN_WITHIN: Duration = Duration::from_secs(24 * 3600);
/// One restore begins with nothing, so its end has to be far away.
const RESTORED_WITHIN: Duration = Duration::from_secs(7 * 24 * 3600);
/// How long the target has to say which backups it has. After that it counts as away.
const ANSWER_WITHIN: Duration = Duration::from_secs(60);
/// Between two looks at the program that runs, and at how full the snapshots are.
const LOOK: Duration = Duration::from_millis(100);
const FILL_EACH: Duration = Duration::from_secs(5);
/// What is kept of a line that restic prints, and of its errors.
const LINE: usize = 64 << 10;
const SAID: usize = 4 << 10;

/// Where a machine keeps the authorities that it trusts.
const AUTHORITIES: [&str; 2] = ["/etc/ssl/certs/ca-certificates.crt", "/etc/pki/tls/certs/ca-bundle.crt"];

/// The file through which the freezer, the agent and what systemd starts know of each other.
pub fn window(run: &Path) -> Result<Window, String> {
    let program = std::env::current_exe().map_err(|e| format!("its own program: {e}"))?;
    Ok(Window { program, file: run.join("backup/freeze") })
}

/// The form of a record. A record of another form is of a run that nobody goes on with.
const FORM: u32 = 1;

#[derive(Serialize, Deserialize)]
struct Record {
    form: u32,
    /// None: it began.
    end: Option<BackupPhase>,
}

#[derive(Default)]
struct State {
    /// What the set in force orders. None: there is none yet, and nothing is forgotten.
    asked: Option<Vec<Backup>>,
    /// When this agent first saw each, by [`now_ms`].
    seen: BTreeMap<Id, u64>,
    /// How each ended that did.
    ends: BTreeMap<Id, BackupPhase>,
    /// When the last run of a tenant ended here.
    last: BTreeMap<Id, u64>,
}

struct Runs {
    node: Arc<Node>,
    volumes: Arc<Volumes>,
    state: Mutex<State>,
    waker: Waker,
    /// The records, and the caches by volume.
    records: PathBuf,
    caches: PathBuf,
}

/// Which repository `restic` runs for, and until when.
struct Job<'a> {
    volume: Id,
    target: &'a Target,
    repository: &'a Repository,
    key: &'a RepositoryKey,
    /// The run whose snapshots are looked after meanwhile.
    run: Option<Id>,
    /// An error ends it.
    goes_on: &'a dyn Fn() -> Result<(), Fault>,
}

impl<'a> Job<'a> {
    fn of(b: &'a Backup, m: &'a Member, goes_on: &'a dyn Fn() -> Result<(), Fault>) -> Job<'a> {
        Job { volume: m.volume, target: &b.target, repository: &m.repository, key: &m.key, run: Some(b.run), goes_on }
    }
}

/// None: this node runs no backups.
pub struct Backups(Option<Arc<Runs>>);

impl Backups {
    /// Undoes what a run left that was cut off, but for its snapshots, which the volumes' thread removes
    /// with its first look.
    pub fn new(node: &Arc<Node>, volumes: &Arc<Volumes>) -> Result<Backups, String> {
        let words = |e: std::io::Error| format!("the backups: {e}");
        if let Err(e) = window(&node.dirs.run)?.settle(&node.lock) {
            // The volumes' thread tries again. What systemd starts does so all the time.
            eprintln!("ng-agent: a freeze that an earlier agent began: {e:?}");
        }
        group::end(RESTIC).map_err(words)?;
        // Process 1 is what lets a frozen volume go when nobody else does.
        if !volumes.kept() || !node.dirs.programs.join(RESTIC).is_file() || !Path::new("/run/systemd/system").is_dir() {
            return Ok(Backups(None));
        }
        let folder = node.dirs.state.join("backup");
        let (records, caches) = (folder.join("runs"), folder.join("cache"));
        for at in [&records, &caches, &node.dirs.run.join("backup/root")] {
            DirBuilder::new().recursive(true).mode(0o700).create(at).map_err(words)?;
        }
        let ends = recorded(&records).map_err(words)?;
        let state = Mutex::new(State { ends, ..State::default() });
        let runs = Arc::new(Runs { node: Arc::clone(node), volumes: Arc::clone(volumes), state, waker: Waker::new()?, records, caches });
        volumes.restored_by(runs.waker.clone());
        let me = Arc::clone(&runs);
        std::thread::Builder::new().name("backups".to_owned()).spawn(move || me.run()).map_err(words)?;
        Ok(Backups(Some(runs)))
    }

    /// Whether this node runs them, and makes volumes from them, which it says of itself.
    pub fn kept(&self) -> bool {
        self.0.is_some()
    }

    /// The runs that a new set asks for.
    pub fn set<'a>(&self, orders: impl Iterator<Item = &'a Backup>) {
        let Some(runs) = &self.0 else { return };
        let (orders, now) = (orders.cloned().collect::<Vec<_>>(), now_ms());
        let mut s = runs.lock();
        let seen = orders.iter().map(|b| (b.run, s.seen.get(&b.run).copied().unwrap_or(now))).collect();
        (s.seen, s.asked) = (seen, Some(orders));
        drop(s);
        runs.waker.wake();
    }

    /// How each run stands that the set asks for.
    pub fn states(&self) -> Vec<BackupState> {
        let Some(runs) = &self.0 else { return Vec::new() };
        let s = runs.lock();
        let stands = |b: &Backup| BackupState { run: b.run, phase: s.ends.get(&b.run).cloned().unwrap_or(BackupPhase::Running) };
        s.asked.iter().flatten().map(stands).collect()
    }
}

fn hex(id: Id) -> String {
    id.0.iter().map(|b| format!("{b:02x}")).collect()
}

fn fault(reason: Reason, why: &str) -> Fault {
    Fault { reason, detail: Some(Detail::new(why)) }
}

fn words(f: &Fault) -> String {
    format!("{:?} {}", f.reason, f.detail.as_ref().map(ToString::to_string).unwrap_or_default())
}

/// The identities that name what is in a folder. Anything else there is not ours.
fn named(folder: &Path) -> std::io::Result<Vec<(Id, PathBuf)>> {
    let all = fs::read_dir(folder)?.collect::<Result<Vec<_>, _>>()?;
    Ok(all.into_iter().filter_map(|e| Some((serde_json::from_value(e.file_name().to_str()?.into()).ok()?, e.path()))).collect())
}

/// How each run ended that is written down here. One that had not ended was cut off.
fn recorded(folder: &Path) -> std::io::Result<BTreeMap<Id, BackupPhase>> {
    let mut ends = BTreeMap::new();
    for (run, at) in named(folder)? {
        let record: Option<Record> = serde_json::from_slice(&fs::read(at)?).ok();
        let end = record.filter(|r| r.form == FORM).and_then(|r| r.end);
        ends.insert(run, end.unwrap_or_else(|| BackupPhase::Failed(fault(Reason::Cut, "the agent ended on the way"))));
    }
    Ok(ends)
}

/// What `restic` said: its last line, and the end of its errors.
#[derive(Default)]
struct Said {
    line: String,
    errors: String,
}

/// What became of one run of it.
struct Ran {
    /// An error: it was ended by us, and why.
    ended: Result<(), Fault>,
    exit: Option<i32>,
    /// It was out of memory.
    killed: bool,
    said: Said,
}

/// Reads to the end, and gives each line. What is longer than [`LINE`] is cut: the target has a say in it.
fn lines(mut from: impl Read, mut each: impl FnMut(&str)) {
    let (mut line, mut part) = (Vec::new(), vec![0; 16 << 10]);
    let mut ends = |line: &mut Vec<u8>| each(String::from_utf8_lossy(&std::mem::take(line)).trim_end());
    while let Ok(read @ 1..) = from.read(&mut part) {
        for byte in &part[..read] {
            match byte {
                b'\n' => ends(&mut line),
                byte if line.len() < LINE => line.push(*byte),
                _ => {}
            }
        }
    }
    if !line.is_empty() {
        ends(&mut line);
    }
}

impl Runs {
    fn lock(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    // ---- The thread. ----

    fn run(&self) {
        // After a try of a restore a run of backups has its turn.
        let mut their_turn = false;
        loop {
            self.forget();
            match (self.volumes.next_to_fill(), self.next()) {
                (Some(Waiting { volume, at }), order) if at.is_none_or(|at| at <= Instant::now() && !(their_turn && order.is_some())) => {
                    self.restore(&volume);
                    their_turn = true;
                }
                (_, Some(order)) => {
                    self.one(&order);
                    their_turn = false;
                }
                (waiting, None) => {
                    if let Err(e) = self.waker.wait(&[], waiting.and_then(|w| w.at)) {
                        eprintln!("ng-agent: the backups: {e}");
                        std::thread::sleep(Duration::from_secs(1));
                    }
                }
            }
        }
    }

    // ---- A restore. ----

    /// Makes a volume from its backup, or tries to.
    fn restore(&self, v: &Volume) {
        let Some(MadeFrom::Backup { repository, key, target, backup }) = &v.from else { return };
        let goes_on = || self.volumes.is_to_be_filled(v);
        let job = Job { volume: v.id, target, repository, key, run: None, goes_on: &goes_on };
        let (name, began) = (hex(v.id), Instant::now());
        eprintln!("ng-agent: volume {name}: its restore begins");
        match self.volumes.fill(v, |data| self.bring(&job, *backup, data)) {
            Ok(()) => eprintln!("ng-agent: volume {name}: restored in {} ms", began.elapsed().as_millis()),
            Err(why) => eprintln!("ng-agent: volume {name}: not restored: {}", words(&why)),
        }
    }

    /// Writes a backup into this folder, and sees that the target has it before.
    fn bring(&self, job: &Job<'_>, backup: Hash, data: &Path) -> Result<(), Fault> {
        self.has(job, Some(backup)).map_err(|(_, why)| why)?;
        let volume = job.volume;
        let each = |line: &str| {
            if let Some((done, of)) = restic::restored(line) {
                self.volumes.is_filled_to(volume, done, of);
            }
        };
        if let Err((_, why)) = self.step(job, &Step::Restore { backup }, Some(data), each) {
            return Err(self.about_it(job, why));
        }
        restic::empty_again(data).map_err(|e| Fault::internal(&format!("what stands for an empty volume: {e}")))
    }

    // ---- A run of backups. ----

    /// The run of the tenant whose last one here ended longest ago, and of those the oldest. So one
    /// tenant's large volume makes each other wait once.
    fn next(&self) -> Option<Backup> {
        let s = self.lock();
        let waits = s.asked.iter().flatten().filter(|b| !s.ends.contains_key(&b.run));
        waits.min_by_key(|b| (s.last.get(&b.tenant).copied().unwrap_or(0), b.ordered_at_ms, b.run)).cloned()
    }

    /// The set names a run until the store has its end. After that nobody asks.
    fn forget(&self) {
        let mut s = self.lock();
        let Some(asked) = &s.asked else { return };
        let asked: BTreeSet<Id> = asked.iter().map(|b| b.run).collect();
        let over: Vec<Id> = s.ends.keys().filter(|run| !asked.contains(run)).copied().collect();
        for run in over {
            match fs::remove_file(self.records.join(hex(run))) {
                Err(e) if e.kind() != ErrorKind::NotFound => eprintln!("ng-agent: the record of a run of backups: {e}"),
                Ok(()) | Err(_) => _ = s.ends.remove(&run),
            }
        }
    }

    fn write_down(&self, run: Id, end: Option<BackupPhase>) -> std::io::Result<()> {
        let (at, new) = (self.records.join(hex(run)), self.records.join("new"));
        let mut f = OpenOptions::new().write(true).create(true).truncate(true).mode(0o600).open(&new)?;
        f.write_all(&serde_json::to_vec(&Record { form: FORM, end })?)?;
        f.sync_all()?;
        fs::rename(&new, &at)?;
        File::open(&self.records)?.sync_all()
    }

    /// Carries out one run, to its end or its withdrawal.
    fn one(&self, b: &Backup) {
        let run = hex(b.run);
        let internal = |e: std::io::Error| BackupPhase::Failed(Fault::internal(&format!("the run's record: {e}")));
        let phase = match self.write_down(b.run, None) {
            Err(e) => internal(e),
            Ok(()) => {
                eprintln!("ng-agent: backups {run}: it begins, with {} volumes", b.members.as_slice().len());
                let phase = self.carry_out(b, Instant::now()).unwrap_or_else(BackupPhase::Failed);
                // Whatever is left of its snapshots goes.
                self.volumes.is_backed_up();
                self.write_down(b.run, Some(phase.clone())).map_or_else(internal, |()| phase)
            }
        };
        match &phase {
            BackupPhase::Failed(why) => eprintln!("ng-agent: backups {run}: failed: {}", words(why)),
            BackupPhase::Ended { frozen_ms, members, .. } => {
                eprintln!("ng-agent: backups {run}: ended; the volumes were held still for {frozen_ms} ms");
                for m in members.as_slice() {
                    match &m.end {
                        BackupEnd::Good { bytes, sent, .. } => eprintln!("ng-agent: volume {}: backed up, {bytes} bytes, {sent} of them new there", hex(m.volume)),
                        BackupEnd::Failed(why) => eprintln!("ng-agent: volume {}: not backed up: {}", hex(m.volume), words(why)),
                    }
                }
            }
            BackupPhase::Running => {}
        }
        let mut s = self.lock();
        s.ends.insert(b.run, phase);
        s.last.insert(b.tenant, now_ms());
        drop(s);
        self.node.changed();
    }

    /// Whether the run goes on. An error: it was withdrawn, its target is another one now, its time is over,
    /// a workload waits to start on a volume of it, or a restore is asked for that was not tried yet.
    fn goes_on(&self, b: &Backup, began: Instant) -> Result<(), Fault> {
        if began.elapsed() > RUN_WITHIN {
            return Err(fault(Reason::TimeOver, "it took longer than a day"));
        }
        if self.volumes.next_to_fill().is_some_and(|w| w.at.is_none()) {
            return Err(fault(Reason::Cut, "a restore goes first"));
        }
        if self.volumes.is_in_the_way() {
            return Err(fault(Reason::Cut, "a workload starts on a volume that it has a snapshot of, and goes first"));
        }
        let s = self.lock();
        match s.asked.iter().flatten().find(|asked| asked.run == b.run) {
            None => Err(fault(Reason::Cut, "it was withdrawn")),
            // A new login changes nothing: the run goes on with the one that it began with.
            Some(now) if now.target.address.as_str() != b.target.address.as_str() => Err(fault(Reason::Cut, "the target is at another address now")),
            Some(_) => Ok(()),
        }
    }

    fn carry_out(&self, b: &Backup, began: Instant) -> Result<BackupPhase, Fault> {
        self.drop_caches();
        let mut ends: BTreeMap<Id, Result<BackupEnd, Fault>> = BTreeMap::new();
        for m in b.members.as_slice() {
            match self.look(b, m, began) {
                Ok(()) => {}
                Err(why) if matches!(why.reason, Reason::HistoryGone { .. }) => _ = ends.insert(m.volume, Err(why)),
                // Nothing of this is about one volume.
                Err(why) => return Err(why),
            }
        }
        let volumes: Vec<Id> = b.members.as_slice().iter().map(|m| m.volume).filter(|id| !ends.contains_key(id)).collect();
        let seen = self.lock().seen.get(&b.run).copied().unwrap_or_else(now_ms);
        let (mut after_ms, mut frozen_ms) = (now_ms().saturating_sub(seen), 0);
        if !volumes.is_empty() {
            let taken = self.volumes.back_up(b.run, &volumes, || self.goes_on(b, began))?;
            ends.extend(taken.without.into_iter().map(|(id, why)| (id, Err(why))));
            // From then until the first was frozen everything was still written: the instant is not too late.
            (after_ms, frozen_ms) = (taken.from_ms.saturating_sub(seen), taken.held_ms);
        }
        let at_ms = b.ordered_at_ms.saturating_add_unsigned(after_ms);
        // What ends all that are left.
        let mut stops = None;
        for m in b.members.as_slice() {
            if ends.contains_key(&m.volume) {
                continue;
            }
            let end = stops.clone().map_or_else(|| self.member(b, m, at_ms, began), Err);
            stops = match self.goes_on(b, began) {
                // What was sent and read back by then is good.
                Err(why) if matches!(why.reason, Reason::TimeOver) => Some(why),
                Err(why) => return Err(why),
                // restic tries for 15 minutes to reach one that is away. That is waited for once.
                Ok(()) => end.as_ref().err().filter(|f| matches!(f.reason, Reason::TargetUnreachable | Reason::TargetRefused)).cloned(),
            };
            ends.insert(m.volume, end);
        }
        let ends = ends.into_iter().map(|(volume, end)| MemberEnd { volume, end: end.unwrap_or_else(BackupEnd::Failed) }).collect::<Vec<_>>();
        let members = AtMost::new(ends).ok_or_else(|| Fault::internal("more ends than members"))?;
        Ok(BackupPhase::Ended { after_ms, frozen_ms, members })
    }

    /// Sees that the repository has the newest backup that the order names. Only where that names none is a
    /// missing one made: else a target that lost all would be filled again as if nothing had been there.
    fn look(&self, b: &Backup, m: &Member, began: Instant) -> Result<(), Fault> {
        let goes_on = || self.goes_on(b, began);
        let job = Job::of(b, m, &goes_on);
        match (self.has(&job, m.newest), m.newest) {
            (Err((Some(restic::NO_REPOSITORY), _)), None) => self.step(&job, &Step::Init, None, |_| {}).map(|_| ()).map_err(|(_, why)| why),
            (found, _) => found.map_err(|(_, why)| why),
        }
    }

    /// Sees that the target answers, and that the repository has this backup. The error has restic's exit too.
    fn has(&self, job: &Job<'_>, backup: Option<Hash>) -> Result<(), (Option<i32>, Fault)> {
        let name = backup.map(|n| n.0.iter().map(|b| format!("{b:02x}")).collect::<String>());
        let mut has = false;
        self.step(job, &Step::List, None, |line| has |= Some(line) == name.as_deref())?;
        match name.filter(|_| !has) {
            Some(name) => Err((None, fault(Reason::HistoryGone { volume: job.volume }, &format!("the repository lacks {name}")))),
            None => Ok(()),
        }
    }

    /// What a failure is about. A pack that is cut short or missing reads like a target that went away. One
    /// that answers is there, and then this is about this volume alone.
    fn about_it(&self, job: &Job<'_>, why: Fault) -> Fault {
        let seems_away = matches!(why.reason, Reason::TargetUnreachable | Reason::TargetRefused);
        let reason = if seems_away && self.has(job, None).is_ok() { Reason::CheckFailed { volume: job.volume } } else { why.reason };
        Fault { reason, detail: why.detail }
    }

    /// Sends one volume, and reads it back.
    fn member(&self, b: &Backup, m: &Member, at_ms: i64, began: Instant) -> Result<BackupEnd, Fault> {
        let full = || fault(Reason::SnapshotFull { volume: m.volume }, "more was written to the volume meanwhile than its snapshot has room for");
        if !self.volumes.still_whole(b.run)?.contains(&m.volume) {
            return Err(full());
        }
        let goes_on = || self.goes_on(b, began);
        let job = Job::of(b, m, &goes_on);
        let data = self.volumes.open_snapshot(m.volume)?;
        let empty = fs::read_dir(&data).map_err(|e| fault(Reason::Unreadable { volume: m.volume }, &e.to_string()))?.next().is_none();
        let name = self.volumes.name_of(m.volume);
        let tags = Tags { set: b.run, volume: &name, empty, at_ms };
        let sent = self.step(&job, &Step::Backup { tags: &tags }, (!empty).then_some(&data), |_| {});
        self.goes_on(b, began)?;
        // Whatever restic said: what ran full reads as zeros or as errors.
        if !self.volumes.still_whole(b.run)?.contains(&m.volume) {
            return Err(full());
        }
        let said = sent.map_err(|(_, why)| why)?;
        let sent = restic::sent(&said.line).ok_or_else(|| fault(Reason::Tool { tool: Tool::Restic, exit: 0 }, "it did not say what it sent"))?;
        // The room is somebody else's as soon as may be. One that does not go now goes with the run.
        if let Err(e) = self.volumes.drop_snapshot(m.volume) {
            eprintln!("ng-agent: a snapshot of volume {}: {}", hex(m.volume), words(&e));
        }
        if let Err((_, why)) = self.step(&job, &Step::Check { backup: sent.backup, read: m.read }, None, |_| {}) {
            return Err(self.about_it(&job, why));
        }
        Ok(BackupEnd::Good { backup: sent.backup, bytes: sent.bytes, sent: sent.new, read: m.read })
    }

    /// One run of restic. Nothing of it runs any more when this returns. The error has its exit too.
    fn step(&self, job: &Job<'_>, step: &Step<'_>, data: Option<&Path>, mut each: impl FnMut(&str) + Send) -> Result<Said, (Option<i32>, Fault)> {
        let internal = |what: &str, e: &dyn std::fmt::Display| (None, Fault::internal(&format!("{what}: {e}")));
        let writes = matches!(step, Step::Restore { .. });
        // What user 0 leaves in a cache the other could not read, so a restore has one for itself, once.
        let (user, cache) = if writes { (0, self.caches.join("restore")) } else { (confined::RESTIC, self.caches.join(hex(job.volume))) };
        // What a run that was cut off had begun to write goes.
        let old = if writes { cache.clone() } else { cache.join("tmp") };
        confined::remove(&old).and_then(|()| self.cache(&cache, user)).map_err(|e| internal("restic's cache", &e))?;
        let input = given(job, matches!(step, Step::Backup { .. }) && data.is_none()).map_err(|e| (None, e))?;
        let both = [(cache.as_path(), CACHE), (data.unwrap_or(&cache), DATA)];
        let how = Shut {
            group: RESTIC,
            user,
            may: if writes { confined::WRITES } else { confined::READS },
            memory: MEMORY,
            processes: PROCESSES,
            weight: WEIGHT,
            files: FILES,
            root: &self.node.dirs.run.join("backup/root"),
            program: (&self.node.dirs.programs.join(RESTIC), "/restic"),
            writes: if writes { &both } else { &both[..1] },
            reads: data.filter(|_| !writes).map(|d| (d, DATA)),
        };
        let limit = (MEMORY / 4 * 3).to_string();
        let env = [("RESTIC_REPOSITORY_FILE", REPOSITORY), ("RESTIC_PASSWORD_FILE", KEY), ("RESTIC_CACHE_DIR", "/cache/restic"), ("TMPDIR", "/cache/tmp"), ("TZ", "UTC"), ("GOMEMLIMIT", limit.as_str()), ("RESTIC_PROGRESS_FPS", "1")];
        let within = match step {
            Step::List => ANSWER_WITHIN,
            Step::Restore { .. } => RESTORED_WITHIN,
            Step::Init | Step::Backup { .. } | Step::Check { .. } => RUN_WITHIN,
        };
        let looks = matches!(step, Step::Backup { .. } | Step::Check { .. });
        let mut run = || -> std::io::Result<Ran> {
            group::end(RESTIC)?;
            let mut child = how.command(&env, &step.args())?.stdin(Stdio::piped()).stdout(Stdio::piped()).stderr(Stdio::piped()).spawn()?;
            let pipes = (child.stdin.take(), child.stdout.take(), child.stderr.take());
            let (Some(mut stdin), Some(stdout), Some(stderr)) = pipes else { return Err(std::io::Error::other("it has no pipes")) };
            let mut said = Said::default();
            let (last, errors) = (&mut said.line, &mut said.errors);
            let (ended, events) = std::thread::scope(|s| {
                s.spawn(|| {
                    lines(stdout, |line| {
                        each(line);
                        line.clone_into(last);
                    });
                });
                s.spawn(|| {
                    lines(stderr, |line| {
                        errors.push_str(line);
                        errors.push('\n');
                        // The last of it says why.
                        let over = errors.len().saturating_sub(SAID);
                        errors.drain(..errors.ceil_char_boundary(over));
                    });
                });
                // One that ended before it read its files says so itself.
                let _ = stdin.write_all(&input);
                drop(stdin);
                let (until, mut fill_at) = (Instant::now() + within, Instant::now() + FILL_EACH);
                let ended = loop {
                    match child.try_wait() {
                        Ok(None) => {}
                        ended => break Ok(ended),
                    }
                    if let Err(why) = (job.goes_on)() {
                        break Err(why);
                    }
                    if until <= Instant::now() {
                        break Err(fault(Reason::TargetUnreachable, "it gave no answer in time"));
                    }
                    if let Some(run) = job.run.filter(|_| looks && fill_at <= Instant::now()) {
                        fill_at = Instant::now() + FILL_EACH;
                        // Whether each is whole is asked again at its end.
                        let _ = self.volumes.still_whole(run);
                    }
                    let _ = self.waker.wait(&[], Some(Instant::now() + LOOK));
                };
                let events = fs::read_to_string(group::path(RESTIC).join("memory.events")).unwrap_or_default();
                // In here: the two threads read until every process of it has gone, and this waits for them.
                group::end(RESTIC).map(|()| (ended, events))
            })?;
            let status = child.wait()?;
            let killed = events.lines().any(|l| l.strip_prefix("oom_kill ").is_some_and(|n| n != "0"));
            let ended = match ended {
                Ok(looked) => looked.map(|_| Ok(()))?,
                Err(why) => Err(why),
            };
            Ok(Ran { ended, exit: status.code(), killed, said })
        };
        let Ran { ended, exit, killed, said } = run().map_err(|e| {
            let _ = group::end(RESTIC);
            internal("running restic", &e)
        })?;
        if writes && let Err(e) = confined::remove(&cache) {
            eprintln!("ng-agent: the cache of a restore: {e}");
        }
        let errors = restic::unnamed(job.target, &said.errors);
        ended.map_err(|why| (None, Fault { detail: why.detail.map(|d| Detail::new(&format!("{d}. {}", restic::last(&errors)))), ..why }))?;
        if killed {
            return Err((exit, fault(Reason::Tool { tool: Tool::Restic, exit: exit.unwrap_or(-1) }, "it needed more memory than it may have")));
        }
        if exit == Some(0) {
            return Ok(said);
        }
        Err((exit, restic::why(step, job.volume, exit, &errors)))
    }

    /// A volume's cache, and a folder in it that is emptied before each run of the program.
    fn cache(&self, at: &Path, user: u32) -> std::io::Result<()> {
        if !at.exists() {
            confined::folder(at, user)?;
        }
        confined::folder(&at.join("tmp"), user)
    }

    /// A cache goes with its volume.
    fn drop_caches(&self) {
        let here = self.volumes.here();
        for (_, at) in named(&self.caches).unwrap_or_default().into_iter().filter(|(id, _)| !here.contains(id)) {
            if let Err(e) = confined::remove(&at) {
                eprintln!("ng-agent: the cache of a volume that is gone: {e}");
            }
        }
    }
}

/// Where in its root restic finds what no argument and no environment has.
const REPOSITORY: &str = "/repository";
const KEY: &str = "/key";

/// The files of restic's root.
fn given(job: &Job<'_>, empty: bool) -> Result<Vec<u8>, Fault> {
    let read = |path: &str| fs::read_to_string(path).map_err(|e| Fault::internal(&format!("{path}: {e}")));
    let address = restic::address(job.target, job.repository).ok_or_else(|| fault(Reason::TargetRefused, "its address is none of a repository's: it has a query"))?;
    let authorities = match &job.target.ca {
        Some(ca) => ca.clone(),
        None => AUTHORITIES.iter().find(|p| Path::new(p).exists()).ok_or_else(|| Fault::internal("this machine trusts no authority")).and_then(|p| read(p))?,
    };
    let key: String = job.key.expose().iter().map(|b| format!("{b:02x}")).collect();
    let mut all = BTreeMap::from([(REPOSITORY, address), (KEY, key), (CA, authorities), ("/etc/resolv.conf", read("/etc/resolv.conf")?), ("/etc/hosts", read("/etc/hosts")?)]);
    if empty {
        all.insert(restic::EMPTY, String::new());
    }
    confined::files(&all).map_err(|e| Fault::internal(&format!("restic's files: {e}")))
}

fn file(mut args: impl Iterator<Item = OsString>) -> Result<PathBuf, String> {
    match (args.next(), args.next()) {
        (Some(file), None) => Ok(PathBuf::from(file)),
        _ => Err("it takes one file".to_owned()),
    }
}

pub fn freeze(args: impl Iterator<Item = OsString>) -> Result<(), String> {
    freeze::freeze(&file(args)?)
}

pub fn thaw(args: impl Iterator<Item = OsString>) -> Result<(), String> {
    freeze::thaw(&file(args)?)
}
