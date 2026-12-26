//! The node's volumes (ADR 0006). One thread makes what is there what the set asks for: it makes
//! them, sets them aside, takes them back and removes them, and says how each stands.
//!
//! **An execution has its volumes** from before they are mounted until all of the execution has been
//! given back, they are unmounted, and the kernel says that nobody has them open. Until then no other
//! execution gets one, whichever instance it is of, and nothing is done to one. That an agent before
//! this one gave a volume to an execution is in the execution's record.
//!
//! **A volume that becomes of a copy is made here,** in two steps of LVM's: nothing is written into it.
//!
//! **A volume that is made from a backup is had by its restore** from before it is formatted until its
//! mark is gone. Without that a look at the volumes would take it for one that an agent left, unmount
//! it under `restic` and begin it anew, at worst between the last write and the last step, and an empty
//! volume would be told as made. This thread never makes one: the thread of the backups does, through
//! [`Volumes::fill`].
//!
//! **Silence asks nothing.** What no item names is unmounted once nobody has it, is told in the
//! report, and stays as it is.

use crate::node::Node;
use crate::wake::Waker;
use ng_model::Id;
use ng_nodeproto::bounded::Detail;
use ng_nodeproto::v1::{ExecId, Fault, Instance, MadeFrom, Reason, Space, User, Volume, VolumePhase, VolumeState, Want};
use ng_sandbox::{Aside, Found};
use ng_volume::{FLUSHED_WITHIN, Group, Taken, There};
use std::collections::{BTreeMap, BTreeSet};
use std::fs::File;
use std::path::{Path, PathBuf};
use std::sync::mpsc::{Receiver, Sender, channel};
use std::sync::{Arc, Mutex, MutexGuard, OnceLock, PoisonError};
use std::time::{Duration, Instant};

/// Between two looks at the group when all is as it is asked for.
const LOOK_EACH: Duration = Duration::from_secs(60);
/// Between two looks when something is not, or the group is not here: doubling from the first to the
/// second.
const AGAIN_FIRST: Duration = Duration::from_secs(1);
const AGAIN_LAST: Duration = Duration::from_secs(30);
/// Between two looks whether the file system of a mounted volume has recorded an error.
const ERRORS_EACH: Duration = Duration::from_secs(5);
/// Between two tries of a restore: doubling from the first to the second.
const TRY_FIRST: Duration = Duration::from_secs(5);
const TRY_LAST: Duration = Duration::from_secs(300);
/// How often what is not written yet is written before a freeze, until that is quick.
const FLUSHES: usize = 5;

/// What an execution has.
#[derive(Clone, Debug)]
pub struct Hold {
    instance: Id,
    volumes: Which,
    /// It is over, and something of it cannot be given back.
    left: bool,
}

#[derive(Clone, Debug)]
enum Which {
    These(BTreeSet<Id>),
    /// Nobody knows which: every volume but these, which another execution was given.
    AllBut(BTreeSet<Id>),
}

impl Hold {
    fn has(&self, volume: Id) -> bool {
        match &self.volumes {
            Which::These(these) => these.contains(&volume),
            Which::AllBut(others) => !others.contains(&volume),
        }
    }
}

pub type Holds = BTreeMap<ExecId, Hold>;

/// What an instance that is to start waits for.
struct Ask {
    volumes: BTreeSet<Id>,
    answer: Sender<Result<(), Fault>>,
    waker: Waker,
}

/// How far the restore of one volume is.
#[derive(Clone, Debug)]
struct Try {
    done: u64,
    of: u64,
    /// What the last try came to, and when there is another. None: there was none that ended.
    last: Option<(Fault, Instant)>,
    pause: Duration,
}

impl Default for Try {
    fn default() -> Try {
        Try { done: 0, of: 0, last: None, pause: TRY_FIRST }
    }
}

/// A volume that waits to be made from a backup.
pub struct Waiting {
    pub volume: Volume,
    /// None: it was not tried yet, and goes before everything else.
    pub at: Option<Instant>,
}

#[derive(Default)]
struct State {
    /// What the set in force asks for. Empty also until there is one.
    asked: BTreeMap<Id, Volume>,
    /// Changed only by who holds `Volumes::work`, but for `Hold::left`.
    holds: Holds,
    /// At most one of each instance: a worker prepares one start at a time.
    asks: BTreeMap<Id, Ask>,
    /// As the last look had it.
    phases: BTreeMap<Id, VolumePhase>,
    space: Option<Space>,
    /// The run of backups that has snapshots here, and of which volumes. Those of any other go. Changed
    /// only by who holds `Volumes::work`.
    run: Option<(Id, BTreeSet<Id>)>,
    /// A workload waits to start on a volume that this run has a snapshot of.
    in_the_way: bool,
    /// Of each volume that is asked for from somewhere, once it was tried.
    tries: BTreeMap<Id, Try>,
    /// A look is due now.
    due: bool,
    /// There was one.
    looked: bool,
}

pub struct Volumes {
    node: Arc<Node>,
    /// None: this node keeps no volume.
    group: Option<String>,
    /// One thing at a time is done to the group and to what is mounted of it.
    work: Mutex<()>,
    state: Mutex<State>,
    waker: Waker,
    /// Wakes the thread that makes volumes from backups. Unset: this node cannot.
    restores: OnceLock<Waker>,
}

fn lock<T>(m: &Mutex<T>) -> MutexGuard<'_, T> {
    m.lock().unwrap_or_else(PoisonError::into_inner)
}

fn of(i: &Instance) -> BTreeSet<Id> {
    i.mounts.iter().map(|m| m.volume).collect()
}

/// Of an execution that is over.
const LEFT: &str = "something of an execution that is over cannot be given back, and may still write it";

fn held(volume: Id, why: &str) -> Fault {
    Fault { reason: Reason::VolumeHeld { volume }, detail: Some(Detail::new(why)) }
}

/// Which execution has which volume, as an agent that starts finds it.
pub fn holds(executions: &[Found], aside: &[Aside]) -> Holds {
    let running = executions.iter().filter(|f| f.running.is_some());
    // One that runs was given them when all before it had let them go.
    let given: BTreeSet<Id> = running.flat_map(|f| of(&f.asked)).collect();
    let mut all = Holds::new();
    for f in executions {
        let volumes = if f.running.is_some() { of(&f.asked) } else { &of(&f.asked) - &given };
        if !volumes.is_empty() {
            all.insert(f.id, Hold { instance: f.asked.id, volumes: Which::These(volumes), left: false });
        }
    }
    for Aside { id, of, .. } in aside {
        let (instance, volumes) = match of {
            Some(w) => (w.instance, Which::These(&w.volumes - &given)),
            None => (id.0, Which::AllBut(given.clone())),
        };
        all.insert(*id, Hold { instance, volumes, left: true });
    }
    all
}

/// Whether two phases are the same to a reader. The text in a fault may differ, and how much of one is
/// made.
fn same(a: &VolumePhase, b: &VolumePhase) -> bool {
    match (a, b) {
        (VolumePhase::Failed(a), VolumePhase::Failed(b)) => a.reason == b.reason,
        (a, b) => std::mem::discriminant(a) == std::mem::discriminant(b),
    }
}

/// The path of the tenant whose volume it is.
fn tenant(v: &Volume) -> &str {
    v.name.rsplit_once('/').map_or("", |(tenant, _)| tenant)
}

/// Whether what a volume is made from is the same, its login too.
fn is_same(a: &MadeFrom, b: &MadeFrom) -> bool {
    match (a, b) {
        (MadeFrom::Backup { repository: r, key: k, target: t, backup: b }, MadeFrom::Backup { repository, key, target, backup }) => {
            let login = t.user == target.user && t.password.expose() == target.password.expose() && t.ca == target.ca;
            b == backup && r.to_string() == repository.to_string() && k.expose() == key.expose() && t.address.as_str() == target.address.as_str() && login
        }
        (MadeFrom::Copy { volume: a }, MadeFrom::Copy { volume: b }) => a == b,
        (MadeFrom::Backup { .. } | MadeFrom::Copy { .. }, _) => false,
    }
}

/// What the set says besides, of a volume that something is to be done to.
#[derive(Clone, Copy)]
struct Beside {
    /// This node can make volumes from backups.
    restores: bool,
    /// Another volume of its tenant is not made yet from what it is to come from.
    unfinished: bool,
}

/// The copy that a volume is to become of.
fn copy_of(v: &Volume) -> Option<Id> {
    if let Some(MadeFrom::Copy { volume }) = &v.from { Some(*volume) } else { None }
}

/// Does what is asked of one that nobody has. None: there is nothing to do here.
fn act(group: &Group, v: &Volume, there: Option<There>, beside: Beside, lock: &File) -> Option<Result<(), Fault>> {
    match (v.want, there) {
        // Its data comes from somewhere. An empty one in its place would be told as made, and the
        // application would start on it.
        (Want::Here, None | Some(There::Unfinished)) if v.from.is_some() => match v.from {
            Some(MadeFrom::Backup { .. }) if beside.restores => None,
            Some(MadeFrom::Copy { volume }) if there.is_none() => Some(group.become_of(v, volume, lock)),
            _ => {
                let why = "its data is to come from where this node cannot bring it from; nothing was made";
                Some(Err(Fault { reason: Reason::NotDelivered, detail: Some(Detail::new(why)) }))
            }
        },
        (Want::Here, None | Some(There::Unfinished)) => Some(group.make(v, lock)),
        // An agent before this one had begun, or the volume was deleted between the two steps. It holds
        // what the copy did, and is not told of as the volume before it is called so.
        (Want::Here, Some(There::Became(copy))) => Some(group.become_of(v, copy, lock)),
        (Want::Aside | Want::Gone, Some(There::Became(copy))) => Some(group.stay_aside(v, copy, lock)),
        (Want::Here, Some(There::Aside)) => Some(group.take_back(v.id, lock)),
        (Want::Aside, Some(There::Made)) => Some(group.set_aside(v.id, lock)),
        // It holds nothing of anyone's.
        (Want::Aside | Want::Gone, Some(There::Unfinished)) => Some(group.give_up(v.id, lock)),
        // As long as a restore of the tenant is not whole, each copy that was set aside may be the only
        // way back, or what a volume is to become of. The store asks for none of them then; this is so that
        // a mistake there loses nothing.
        (Want::Gone, Some(There::Aside)) if beside.unfinished => Some(Err(held(v.id, "a volume of its tenant is not restored yet"))),
        (Want::Gone, Some(There::Aside)) => Some(group.remove(v.id, lock)),
        // The store asks for `Gone` once it was told that the volume is set aside. Of one that is not,
        // the report says what it is, and nothing is removed.
        (Want::Gone, None | Some(There::Made)) | (Want::Here, Some(There::Made)) | (Want::Aside, None | Some(There::Aside)) => None,
        (Want::Here | Want::Aside | Want::Gone, Some(There::InPart)) => None,
    }
}

impl Volumes {
    pub fn new(node: Arc<Node>, group: Option<String>, holds: Holds) -> Result<Volumes, String> {
        Ok(Volumes { node, group, work: Mutex::default(), state: Mutex::new(State { holds, due: true, ..State::default() }), waker: Waker::new()?, restores: OnceLock::new() })
    }

    /// Starts the thread, on a node that keeps volumes.
    pub fn start(self: &Arc<Volumes>) -> Result<(), String> {
        let me = Arc::clone(self);
        if self.group.is_some() {
            std::thread::Builder::new().name("volumes".to_owned()).spawn(move || me.run()).map_err(|e| format!("a thread: {e}"))?;
        }
        Ok(())
    }

    // ---- What the link's thread asks and tells. ----

    /// Whether the group was looked at, so that a hello says its room. The link is woken when it was.
    pub fn looked(&self) -> bool {
        self.group.is_none() || lock(&self.state).looked
    }

    /// Whether this node keeps volumes. Its group may not be here yet.
    pub fn kept(&self) -> bool {
        self.group.is_some()
    }

    /// The group's room, once it is here.
    pub fn space(&self) -> Option<Space> {
        lock(&self.state).space.clone()
    }

    pub fn states(&self) -> Vec<VolumeState> {
        lock(&self.state).phases.iter().map(|(volume, phase)| VolumeState { volume: *volume, phase: phase.clone() }).collect()
    }

    /// What a new set asks for, and the instances in it.
    pub fn set<'a>(&self, volumes: impl Iterator<Item = &'a Volume>, instances: &BTreeSet<Id>) {
        let mut s = lock(&self.state);
        let before = std::mem::replace(&mut s.asked, volumes.map(|v| (v.id, v.clone())).collect());
        // One that comes from elsewhere now, or by another login, is tried at once.
        let State { asked, tries, .. } = &mut *s;
        let from = |of: &BTreeMap<Id, Volume>, id: &Id| of.get(id).and_then(|v| v.from.clone());
        tries.retain(|id, _| from(asked, id).zip(from(&before, id)).is_some_and(|(a, b)| is_same(&a, &b)));
        s.asks.retain(|instance, _| instances.contains(instance));
        drop(s);
        self.look_again();
    }

    fn look_again(&self) {
        lock(&self.state).due = true;
        self.waker.wake();
    }

    // ---- What a worker asks. ----

    /// Asks for the volumes of an instance that is to start. The answer comes once each is here and
    /// was looked at after this, or once one of them cannot be had. It waits for one that is being
    /// made, that the store does not know yet to be made, whose group is not here yet, or that an
    /// instance has which is not over. What the instance itself has now is no matter: that ends
    /// before the start.
    pub fn ask(&self, w: &Instance, waker: &Waker) -> Receiver<Result<(), Fault>> {
        let (answer, receiver) = channel();
        let ask = Ask { volumes: of(w), answer, waker: waker.clone() };
        if ask.volumes.is_empty() {
            // Nobody waits for it but the one who gets it now.
            let _ = ask.answer.send(Ok(()));
        } else if self.group.is_none() {
            let _ = ask.answer.send(Err(Fault::internal("this node keeps no volumes")));
        } else {
            lock(&self.state).asks.insert(w.id, ask);
            self.look_again();
        }
        receiver
    }

    /// Gives an execution that starts now its volumes, and the folder of each. Whatever this returns,
    /// the execution has them until [`Volumes::release`] succeeds.
    pub fn take(&self, exec: ExecId, w: &Instance, user: User) -> Result<BTreeMap<Id, PathBuf>, Fault> {
        let volumes = of(w);
        if volumes.is_empty() {
            return Ok(BTreeMap::new());
        }
        let _work = lock(&self.work);
        let group = self.group()?;
        {
            let mut s = lock(&self.state);
            for id in &volumes {
                if s.holds.values().any(|h| h.has(*id)) {
                    return Err(held(*id, "another execution has it"));
                }
                if s.asked.get(id).is_some_and(|v| v.want != Want::Here) {
                    return Err(Fault::internal("a volume of it is deleted"));
                }
            }
            s.holds.insert(exec, Hold { instance: w.id, volumes: Which::These(volumes.clone()), left: false });
        }
        let mounted = volumes.into_iter().map(|id| Ok((id, group.mount(id, user, &self.node.lock)?))).collect();
        self.look_again();
        mounted
    }

    /// Takes the volumes back from an execution of which nothing is left. An error: something still has
    /// one open, and the execution keeps them all.
    pub fn release(&self, exec: ExecId) -> Result<(), Fault> {
        if !lock(&self.state).holds.contains_key(&exec) {
            return Ok(());
        }
        let _work = lock(&self.work);
        let group = self.group();
        let its = {
            let s = lock(&self.state);
            let Some(hold) = s.holds.get(&exec) else { return Ok(()) };
            let others = |id: Id| s.holds.iter().any(|(e, h)| *e != exec && h.has(id));
            let all = if let Which::These(these) = &hold.volumes { these.iter().copied().collect() } else { group.as_ref().map_or_else(|_| Vec::new(), Group::mounted) };
            all.into_iter().filter(|id| hold.has(*id) && !others(*id)).collect::<Vec<_>>()
        };
        match group {
            Ok(group) => its.into_iter().try_for_each(|id| group.unmount(id, &self.node.lock))?,
            // Started without the group's name. After a boot nobody has anything of it.
            Err(e) => if its.into_iter().any(ng_volume::is_active) { return Err(e) },
        }
        lock(&self.state).holds.remove(&exec);
        self.look_again();
        Ok(())
    }

    /// The execution is over, and something of it cannot be given back.
    pub fn is_left(&self, exec: ExecId) {
        let first = lock(&self.state).holds.get_mut(&exec).is_some_and(|h| !std::mem::replace(&mut h.left, true));
        if first {
            self.look_again();
        }
    }

    // ---- What makes a volume from a backup. ----

    /// This node makes volumes from backups, by the thread that this wakes.
    pub fn restored_by(&self, waker: Waker) {
        let _ = self.restores.set(waker);
    }

    /// The volume that is next to be made from a backup, and when. Those that were not tried yet go
    /// first, and of the others the one that has waited longest.
    pub fn next_to_fill(&self) -> Option<Waiting> {
        let s = lock(&self.state);
        let waits = s.asked.values().filter(|v| matches!(s.phases.get(&v.id), Some(VolumePhase::Making { .. })) && matches!(v.from, Some(MadeFrom::Backup { .. })));
        let at = |v: &Volume| s.tries.get(&v.id).and_then(|t| t.last.as_ref()).map(|(_, at)| *at);
        waits.map(|v| (at(v), v)).min_by_key(|(at, v)| (*at, v.id)).map(|(at, v)| Waiting { volume: v.clone(), at })
    }

    /// Whether the set still asks for this volume, and from the same place. An error: it does not.
    pub fn is_to_be_filled(&self, v: &Volume) -> Result<(), Fault> {
        let s = lock(&self.state);
        let now = s.asked.get(&v.id).filter(|now| now.want == Want::Here && !now.existing).and_then(|now| now.from.as_ref());
        if now.zip(v.from.as_ref()).is_some_and(|(a, b)| is_same(a, b)) {
            return Ok(());
        }
        Err(Fault { reason: Reason::Cut, detail: Some(Detail::new("it is not asked for any more, or from elsewhere")) })
    }

    /// Of the bytes that it is to hold, how many are there.
    pub fn is_filled_to(&self, volume: Id, done: u64, of: u64) {
        let mut s = lock(&self.state);
        let t = s.tries.entry(volume).or_default();
        (t.done, t.of) = (done, of);
        let why = t.last.as_ref().map(|(why, _)| why.clone());
        // It goes with the next report, and is no reason for one.
        if let Some(phase @ VolumePhase::Making { .. }) = s.phases.get_mut(&volume) {
            *phase = VolumePhase::Making { done, of, why };
        }
    }

    /// Makes a volume with what `fill` writes into the empty folder that it is given, once. Meanwhile
    /// nobody else has the volume. What goes wrong leaves its mark, and there is another try.
    pub fn fill(&self, v: &Volume, fill: impl FnOnce(&Path) -> Result<(), Fault>) -> Result<(), Fault> {
        let exec = ExecId(v.id);
        let came = self.filled(exec, v, fill);
        // Whatever `fill` had started has ended. If the mount does not go now, the next look sees to it.
        let work = lock(&self.work);
        let off = self.group().and_then(|group| group.unmount(v.id, &self.node.lock));
        let mut s = lock(&self.state);
        s.holds.remove(&exec);
        let came = came.and(off);
        match &came {
            // The look that follows says what it is now. Until then it is not to be made once more.
            Ok(()) => {
                s.tries.remove(&v.id);
                s.phases.insert(v.id, VolumePhase::NotReady);
            }
            Err(why) => {
                let t = s.tries.entry(v.id).or_default();
                (t.done, t.last) = (0, Some((why.clone(), Instant::now() + t.pause)));
                t.pause = (t.pause * 2).min(TRY_LAST);
            }
        }
        drop((s, work));
        self.look_again();
        came
    }

    fn filled(&self, exec: ExecId, v: &Volume, fill: impl FnOnce(&Path) -> Result<(), Fault>) -> Result<(), Fault> {
        let data = {
            let _work = lock(&self.work);
            let group = self.group()?;
            self.is_to_be_filled(v)?;
            {
                let mut s = lock(&self.state);
                if s.holds.values().any(|h| h.has(v.id)) {
                    return Err(held(v.id, "an execution has it"));
                }
                s.holds.insert(exec, Hold { instance: v.id, volumes: Which::These(BTreeSet::from([v.id])), left: false });
            }
            group.begin(v, &self.node.lock)?
        };
        // An agent before this one may have ended just after the last step.
        let Some(data) = data else { return Ok(()) };
        fill(&data)?;
        let _work = lock(&self.work);
        self.is_to_be_filled(v)?;
        self.group()?.finish(v.id, &self.node.lock)
    }

    // ---- What a run of backups asks. ----

    /// Every volume that is here and not set aside, once there was a look.
    pub fn here(&self) -> BTreeSet<Id> {
        let s = lock(&self.state);
        s.phases.iter().filter(|(_, p)| !matches!(p, VolumePhase::Aside | VolumePhase::Gone)).map(|(id, _)| *id).collect()
    }

    /// Its tenant's path and its name.
    pub fn name_of(&self, volume: Id) -> String {
        lock(&self.state).asked.get(&volume).map(|v| v.name.clone()).unwrap_or_default()
    }

    /// Takes a snapshot of each of these volumes at one instant. They are there until
    /// [`Volumes::is_backed_up`]. `goes_on`: asked before each try.
    pub fn back_up(&self, run: Id, volumes: &[Id], goes_on: impl Fn() -> Result<(), Fault>) -> Result<Taken, Fault> {
        for _ in 0..FLUSHES {
            goes_on()?;
            // Others wait here for as long as the disk writes. Without the lock an open file of ours would
            // keep them from unmounting a volume.
            let _work = lock(&self.work);
            let group = self.group()?;
            if group.flush(volumes)? < FLUSHED_WITHIN {
                lock(&self.state).run = Some((run, volumes.iter().copied().collect()));
                return group.take_snapshots(run, volumes, &self.window()?, &self.node.lock);
            }
        }
        Err(Fault { reason: Reason::NotFrozen, detail: Some(Detail::new("nothing was frozen: more is written to the volumes all the time than their disk takes")) })
    }

    /// The volumes whose snapshot of this run holds all that it did.
    pub fn still_whole(&self, run: Id) -> Result<BTreeSet<Id>, Fault> {
        let _work = lock(&self.work);
        self.group()?.look_after(run, &self.window()?, &self.node.lock)
    }

    /// The folder of the data in the snapshot of this volume.
    pub fn open_snapshot(&self, volume: Id) -> Result<PathBuf, Fault> {
        let _work = lock(&self.work);
        self.group()?.open_snapshot(volume, &self.node.lock)
    }

    pub fn drop_snapshot(&self, volume: Id) -> Result<(), Fault> {
        let _work = lock(&self.work);
        self.group()?.drop_snapshot(volume, &self.window()?, &self.node.lock)?;
        if let Some((_, volumes)) = &mut lock(&self.state).run {
            volumes.remove(&volume);
        }
        Ok(())
    }

    /// Whether a workload waits to start until the run has ended. A volume that has a snapshot cannot be
    /// mounted (see `ng_volume`), and an application does not wait for a backup.
    pub fn is_in_the_way(&self) -> bool {
        lock(&self.state).in_the_way
    }

    /// The run is over: what is left of its snapshots goes now, or with the next looks.
    pub fn is_backed_up(&self) {
        let work = lock(&self.work);
        {
            let mut s = lock(&self.state);
            (s.run, s.in_the_way) = (None, false);
        }
        if let Err(e) = self.group().and_then(|group| self.sweep(&group)) {
            eprintln!("ng-agent: the snapshots of a run of backups: {e:?}");
        }
        drop(work);
        self.look_again();
    }

    fn window(&self) -> Result<ng_volume::Window, Fault> {
        crate::backups::window(&self.node.dirs.run).map_err(|e| Fault::internal(&e))
    }

    /// Removes the snapshots of every run but the one that goes on.
    fn sweep(&self, group: &Group) -> Result<(), Fault> {
        let run = lock(&self.state).run.as_ref().map(|(run, _)| *run);
        group.sweep(run, &self.window()?, &self.node.lock)
    }

    // ---- The thread. ----

    fn run(&self) {
        // Before anything is said of a volume. A group that is on it is here then.
        if let Err(e) = ng_volume::attach(&self.node.dirs.state) {
            eprintln!("ng-agent: the volumes' file: {e}");
        }
        let (mut pause, mut look_at) = (AGAIN_FIRST, Instant::now());
        loop {
            let due = std::mem::take(&mut lock(&self.state).due);
            if due || look_at <= Instant::now() || self.has_new_error() {
                let settled = self.turn();
                look_at = Instant::now() + if settled { LOOK_EACH } else { pause };
                pause = if settled { AGAIN_FIRST } else { (pause * 2).min(AGAIN_LAST) };
            }
            let until = look_at.min(Instant::now() + ERRORS_EACH);
            if let Err(e) = self.waker.wait(&[], Some(until)) {
                eprintln!("ng-agent: the volumes: {e}");
                std::thread::sleep(AGAIN_FIRST);
            }
        }
    }

    fn name(&self) -> Result<String, Fault> {
        self.group.clone().ok_or_else(|| Fault::internal("this node keeps no volumes"))
    }

    fn group(&self) -> Result<Group, Fault> {
        let name = self.name()?;
        let network = self.node.network().ok_or_else(|| Fault::internal("the node does not know its cluster yet"))?;
        Ok(Group { name, cluster: network.prefix, mounts: self.node.dirs.run.join("volumes") })
    }

    /// What this look at the group says. None: the group is not here, nor on the file.
    fn see<T>(&self, look: impl Fn(&File) -> Result<Option<T>, Fault>) -> Result<Option<T>, Fault> {
        if let Some(seen) = look(&self.node.lock)? {
            return Ok(Some(seen));
        }
        match ng_volume::attach(&self.node.dirs.state) {
            Ok(None) => Ok(None),
            Ok(Some(_)) => look(&self.node.lock),
            Err(e) => Err(Fault::internal(&e)),
        }
    }

    /// Whether a volume that was mounted and well is so no longer. It asks the kernel, and no tool.
    fn has_new_error(&self) -> bool {
        let Ok(group) = self.group() else { return false };
        let s = lock(&self.state);
        s.phases.iter().any(|(id, p)| matches!(p, VolumePhase::Mounted) && group.failing(*id).is_some())
    }

    /// Looks at the group, does what is to be done, and says how each volume stands. Whether all is as
    /// it is asked for.
    fn turn(&self) -> bool {
        let _work = lock(&self.work);
        let Ok(group) = self.group() else {
            // This machine is not of a cluster yet. Its first hello says what room it has.
            let space = self.name().and_then(|name| self.see(|lock| ng_volume::space(&name, lock)));
            let space = space.unwrap_or_else(|e| {
                eprintln!("ng-agent: the volume group: {e:?}");
                None
            });
            self.say(BTreeMap::new(), space, BTreeMap::new());
            return false;
        };
        let (asked, holds, asks) = {
            let mut s = lock(&self.state);
            (s.asked.clone(), s.holds.clone(), std::mem::take(&mut s.asks))
        };
        let is_free = |id: Id| holds.values().all(|h| !h.has(id));
        let restores = self.restores.get();
        let unfinished: BTreeSet<&str> = asked.values().filter(|v| v.want == Want::Here && v.from.is_some()).map(tenant).collect();

        let mut faults: BTreeMap<Id, Fault> = BTreeMap::new();
        // Of one that an agent before this one mounted, and died.
        for id in group.mounted().into_iter().filter(|id| is_free(*id)) {
            if let Err(e) = group.unmount(id, &self.node.lock) {
                faults.insert(id, e);
            }
        }
        let mut seen = self.see(|lock| group.look(lock));
        let mut swept = true;
        if let Ok(Some(now)) = &seen {
            // Nothing is done to a volume that has a snapshot, and an earlier agent may have left some.
            if let Err(e) = self.sweep(&group) {
                eprintln!("ng-agent: a snapshot that is left of a run of backups: {e:?}");
                swept = false;
            }
            let mut acted = false;
            for v in asked.values().filter(|v| is_free(v.id) && copy_of(v).is_none_or(is_free)) {
                if faults.contains_key(&v.id) {
                    continue;
                }
                let beside = Beside { restores: restores.is_some(), unfinished: unfinished.contains(tenant(v)) };
                if let Some(done) = act(&group, v, now.volumes.get(&v.id).copied(), beside, &self.node.lock) {
                    acted = true;
                    faults.extend(done.err().map(|e| (v.id, e)));
                }
            }
            if acted {
                seen = self.see(|lock| group.look(lock));
            }
        }

        let wanted = asks.values().flat_map(|a| a.volumes.iter().copied()).collect::<BTreeSet<Id>>();
        let mounted: BTreeSet<Id> = group.mounted().into_iter().collect();
        let stands = |id: Id| -> Option<VolumePhase> {
            if holds.values().any(|h| h.left && h.has(id)) {
                return Some(VolumePhase::Failed(held(id, LEFT)));
            }
            if let Some(fault) = faults.get(&id) {
                return Some(VolumePhase::Failed(fault.clone()));
            }
            let want = asked.get(&id).map(|v| v.want);
            let comes = asked.get(&id).is_some_and(|v| matches!(v.from, Some(MadeFrom::Backup { .. })));
            let now = match &seen {
                Err(fault) => return Some(VolumePhase::Failed(fault.clone())),
                Ok(None) => return Some(VolumePhase::NotReady),
                Ok(Some(now)) => now,
            };
            match (now.volumes.get(&id), want) {
                (Some(There::Made), _) if mounted.contains(&id) => Some(group.failing(id).map_or(VolumePhase::Mounted, VolumePhase::Failed)),
                (Some(There::Made), _) if want == Some(Want::Here) || wanted.contains(&id) => {
                    Some(group.check(id, now, &self.node.lock).map_or_else(VolumePhase::Failed, |()| VolumePhase::Made))
                }
                (Some(There::Made), _) => Some(VolumePhase::Made),
                (Some(There::Aside), _) => Some(VolumePhase::Aside),
                (None | Some(There::Unfinished), Some(Want::Here)) if comes => Some(self.making(id)),
                (Some(There::Unfinished | There::Became(_) | There::InPart), _) | (None, Some(Want::Here)) => Some(VolumePhase::NotReady),
                (None, Some(Want::Aside | Want::Gone)) => Some(VolumePhase::Gone),
                (None, None) => None,
            }
        };
        let here = seen.as_ref().ok().and_then(Option::as_ref);
        let named = asked.keys().copied().chain(here.into_iter().flat_map(|s| s.volumes.keys().copied()));
        let phases: BTreeMap<Id, VolumePhase> = named.filter_map(|id| Some((id, stands(id)?))).collect();

        let snapped = lock(&self.state).run.as_ref().map(|(_, volumes)| volumes.clone()).unwrap_or_default();
        let judge = |instance: Id, ask: &Ask| -> Option<Result<(), Fault>> {
            let mut all_here = true;
            for id in &ask.volumes {
                // One that the store does not know to be made is given to nobody yet: were it lost
                // after a first write, the node would be asked for an empty one, and nobody would
                // hear of the loss. The store writes that by itself once this node reports it made.
                let may = asked.get(id).is_none_or(|v| v.want == Want::Here && v.existing) && holds.values().all(|h| h.left || h.instance == instance || !h.has(*id));
                match phases.get(id).cloned().or_else(|| stands(*id)) {
                    Some(VolumePhase::Failed(fault)) => return Some(Err(fault)),
                    Some(VolumePhase::Made | VolumePhase::Mounted) if may && snapped.contains(id) => {
                        lock(&self.state).in_the_way = true;
                        all_here = false;
                    }
                    Some(VolumePhase::Made | VolumePhase::Mounted) if may => {}
                    Some(VolumePhase::Made | VolumePhase::Mounted | VolumePhase::NotReady | VolumePhase::Making { .. } | VolumePhase::Aside | VolumePhase::Gone) => all_here = false,
                    None => return Some(Err(Fault { reason: Reason::VolumeMissing { volume: *id }, detail: Some(Detail::new("the node is not asked for it, and it is not here")) })),
                }
            }
            all_here.then_some(Ok(()))
        };
        let mut waiting = BTreeMap::new();
        for (instance, ask) in asks {
            match judge(instance, &ask) {
                None => drop(waiting.insert(instance, ask)),
                // A worker that wants it no longer has dropped its end.
                Some(answer) => {
                    if ask.answer.send(answer).is_ok() {
                        ask.waker.wake();
                    }
                }
            }
        }

        // Of one that is being made its restore says when there is something to look at.
        let is_well = |v: &Volume| !matches!(phases.get(&v.id), None | Some(VolumePhase::NotReady | VolumePhase::Failed(_)));
        let settled = swept && here.is_some() && waiting.is_empty() && asked.values().all(is_well);
        self.say(phases, here.map(|s| s.space.clone()), waiting);
        restores.into_iter().for_each(Waker::wake);
        settled
    }

    fn making(&self, id: Id) -> VolumePhase {
        let Try { done, of, last, .. } = lock(&self.state).tries.get(&id).cloned().unwrap_or_default();
        VolumePhase::Making { done, of, why: last.map(|(why, _)| why) }
    }

    /// What the next report says.
    fn say(&self, phases: BTreeMap<Id, VolumePhase>, space: Option<Space>, waiting: BTreeMap<Id, Ask>) {
        let mut s = lock(&self.state);
        for (instance, ask) in waiting {
            // It may have asked again meanwhile.
            s.asks.entry(instance).or_insert(ask);
        }
        for (id, phase) in &phases {
            let was = s.phases.get(id);
            if let VolumePhase::Failed(fault) = phase
                && was.is_none_or(|w| !same(w, phase))
            {
                let id: String = id.0.iter().map(|b| format!("{b:02x}")).collect();
                eprintln!("ng-agent: volume {id}: {:?} {}", fault.reason, fault.detail.as_ref().map(ToString::to_string).unwrap_or_default());
            }
        }
        let changed = !std::mem::replace(&mut s.looked, true) || s.space != space || s.phases.len() != phases.len() || s.phases.iter().zip(&phases).any(|((a, x), (b, y))| a != b || !same(x, y));
        (s.phases, s.space) = (phases, space);
        drop(s);
        if changed {
            self.node.changed();
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use ng_model::Hash;
    use ng_nodeproto::bounded::Prefix;
    use ng_nodeproto::v1::{MadeFrom, VolumeClass};
    use std::net::Ipv6Addr;

    fn volume(want: Want, from: Option<MadeFrom>) -> Volume {
        Volume { id: Id([5; 16]), name: "root/shop/db".into(), class: VolumeClass::Pinned, bytes: 1 << 30, existing: false, want, from }
    }

    fn backup(password: &str) -> MadeFrom {
        MadeFrom::Backup {
            repository: format!("{}-{}", "0a".repeat(16), "0b".repeat(16)).parse().expect("a name"),
            key: ng_nodeproto::v1::RepositoryKey::new(vec![7; 32]).expect("a key"),
            target: ng_nodeproto::v1::Target { address: "https://backups.example.com/".parse().expect("a URL"), user: "u".into(), password: ng_nodeproto::bounded::Secret::new(password.into()).expect("a password"), ca: None },
            backup: Hash([3; 32]),
        }
    }

    /// What asks LVM fails here: there is no such group.
    fn done(v: &Volume, there: Option<There>, beside: Beside) -> Option<Result<(), Fault>> {
        let group = Group { name: "ng-no-such-group".into(), cluster: Prefix::new(Ipv6Addr::new(0xfd00, 1, 2, 0, 0, 0, 0, 0), 48).expect("a prefix"), mounts: "/nonexistent".into() };
        act(&group, v, there, beside, &File::open("/dev/null").expect("a file"))
    }

    /// An empty volume in the place of one that is to be restored would be taken for the data. It is left
    /// to the restore, or becomes of the copy, and where there is neither, that is said.
    #[test]
    fn nothing_is_made_of_a_volume_that_is_to_come_from_somewhere() {
        for restores in [true, false] {
            let beside = Beside { restores, unfinished: true };
            for there in [None, Some(There::Unfinished)] {
                let from = |from| done(&volume(Want::Here, Some(from)), there, beside);
                let (backup, copy) = (from(backup("p")), from(MadeFrom::Copy { volume: Id([6; 16]) }));
                let refused = |done: &Option<Result<(), Fault>>| matches!(done, Some(Err(Fault { reason: Reason::NotDelivered, .. })));
                assert!(if restores { backup.is_none() } else { refused(&backup) }, "{there:?}: {backup:?}");
                // LVM is asked for the copy, and never for a new volume.
                assert!(if there.is_none() { matches!(&copy, Some(Err(f)) if format!("{f:?}").contains("lvs")) } else { refused(&copy) }, "{there:?}: {copy:?}");
            }
        }
        let plain = done(&volume(Want::Here, None), None, Beside { restores: true, unfinished: false });
        assert!(matches!(&plain, Some(Err(f)) if f.reason != Reason::NotDelivered), "{plain:?}");
    }

    /// The copies are the present data, until the restore that set them aside is whole.
    #[test]
    fn no_copy_goes_while_its_tenant_has_a_volume_that_is_not_restored() {
        let copy = |unfinished| done(&volume(Want::Gone, None), Some(There::Aside), Beside { restores: true, unfinished });
        assert!(matches!(copy(true), Some(Err(Fault { reason: Reason::VolumeHeld { .. }, .. }))));
        assert!(matches!(copy(false), Some(Err(f)) if !matches!(f.reason, Reason::VolumeHeld { .. })), "it goes to LVM");
    }

    /// A login that was mended ends the pause.
    #[test]
    fn a_new_login_is_another_place_to_come_from() {
        assert!(is_same(&backup("p"), &backup("p")));
        assert!(!is_same(&backup("p"), &backup("q")));
        assert!(!is_same(&backup("p"), &MadeFrom::Copy { volume: Id([6; 16]) }));
    }
}
