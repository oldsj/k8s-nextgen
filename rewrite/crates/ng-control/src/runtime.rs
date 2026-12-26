//! The runtime: one task that asks every controller about every object something changed for. One
//! question after another, so a node's room is never given twice.
//!
//! A step reads the store at one point. It follows every change up to there, and then asks
//! questions at the same point, until one is to be written. So whatever comes after what a
//! controller saw is still to be followed when its wait is registered, and no cause is lost between
//! the two. What nodes say is taken by the same rule: what is new is taken together with the copy
//! the questions are asked from.
//!
//! A step with an outside system is the one thing that is done beside this task, since it may take
//! long. What came of it is told, as what a node says is.
//!
//! All it keeps in memory can be lost: it starts by asking about every object. When nothing is left
//! to ask, and once in a while, it asks about every object again: that is the audit, and whatever
//! it finds to write is a cause that was missed.

use crate::inquiry::Inquiry;
use crate::paths::{Changed, Declared, lead, node_of, walk};
use crate::room::{self, Moved, Room};
use crate::steps::Steps;
use crate::store::{Decided, Stored};
use crate::told::{BackupAsk, Heardsay, News, NotHeld, Told};
use crate::turns::{Ask, Turns};
use crate::view::{Shared, World, invoke};
use crate::waits::{Waits, Why, millis};
use crate::{Answer, Controller, Decision, LeftOut, Look, Now, Refused, Suppose, System, Times, Until, Watched, id_text};
use ng_admission::{Admission, own_secret};
use ng_decide::budget::{counts_for, held_until};
use ng_decide::instances::{EndHolder, end_is_settled};
use ng_kinds::{CONTROLLER, Clock, Runs};
use ng_model::{Change, Gen, Id, Index, State};
use ng_nodeproto::v1::{End, ExecId, Report, SessionNo};
use ng_storeapi::Store;
use serde_json::Value as Json;
use std::cell::RefCell;
use std::collections::{BTreeMap, BTreeSet, VecDeque};
use std::convert::Infallible;
use std::io::Read;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::Duration;
use tokio::sync::{Notify, watch};
use tokio::task::JoinSet;

/// The code of a decision refused because something it was made from has changed.
pub const STALE: &str = "D0101";
/// How long after a failure an object is asked about again, on the running clock: twice as long
/// after each in a row, up to the last. A change of what the controller declares asks sooner, and
/// starts it anew. So long is also the pause before the same step with an outside system is taken
/// again.
const AGAIN: i64 = 5_000;
const AGAIN_LAST: i64 = 300_000;
/// The longest that a step with an outside system may take, whatever limit the system has itself.
const LONGEST_STEP: i64 = 60_000;
/// After this long at one change the change feed is called stopped (ADR 0030).
const STOPPED: i64 = 10_000;
/// The most questions one step asks, none of them to be written but the last.
const AT_ONCE: usize = 32;
/// How often in a row a decision may be refused as stale and be made again at once.
const STALE_IN_A_ROW: u32 = 3;

/// How fast the runtime goes by.
#[derive(Clone, Copy, Debug)]
pub struct Clocks {
    /// Every length of time a controller decides by, its budget's refill among them, is divided by
    /// this: a script cannot wait for hours. 1 is as declared.
    pub shorter_by: u32,
    /// How long after the start, and after the end of the last, an audit begins.
    pub audit_every: Duration,
}

impl Default for Clocks {
    fn default() -> Clocks {
        Clocks { shorter_by: 1, audit_every: Duration::from_secs(3600) }
    }
}

/// The counts of one controller since the control plane started.
#[derive(Clone, Copy, Default)]
struct Counts {
    asked: u64,
    written: u64,
    refused: u64,
    missed: u64,
    waiting: u64,
    held: u64,
}

/// One controller the store declares, and what it has done since the control plane started.
#[derive(Clone, Debug)]
pub struct Standing {
    pub name: String,
    pub runs: Runs,
    /// Its code is in this release.
    pub built: bool,
    pub asked: u64,
    /// Decisions stored.
    pub written: u64,
    /// Decisions that admission refused, and questions that failed.
    pub refused: u64,
    /// The decisions the audit found, each for a cause that asked nothing.
    pub missed: u64,
    /// The objects it waits for something about, now.
    pub waiting: u64,
    /// Those of them whose decision its budget holds.
    pub held: u64,
}

/// The controllers at one index of the store.
#[derive(Clone, Debug)]
pub struct Standings {
    pub generation: Gen,
    pub index: Index,
    pub controllers: Vec<Standing>,
    /// How many items are left out of nodes' sets now.
    pub left_out: u64,
    /// The audits that asked about every object, since the control plane started.
    pub audits: u64,
    /// The changes are not followed, so the controllers decide nothing.
    pub stopped: Option<Stopped>,
}

/// The change feed fails at one change, and goes on trying.
#[derive(Clone, Debug)]
pub struct Stopped {
    /// The entry it cannot follow. None: it did not begin.
    pub at: Option<Index>,
    /// How long it has failed there.
    pub for_ms: u64,
    pub error: String,
}

/// A change that could not be followed, since a time on the running clock.
struct Failing {
    at: Option<Index>,
    since: i64,
    error: String,
    /// It is in the log.
    said: bool,
}

/// What a controller says for an object. Nothing of it is written.
#[derive(Debug)]
pub struct Asked {
    pub controller: String,
    pub says: Says,
}

#[derive(Debug)]
pub enum Says {
    Answer(Answer),
    /// It decides, and its budget holds the decision until this time on the running clock: it made
    /// as many about this object as it may, of `budget` and one more for each `refill_ms`.
    Held { until: i64, budget: u32, refill_ms: i64, decision: Decision },
    /// Why there is no answer.
    Failed(String),
    /// Its code is not in this release.
    NotBuilt,
}

struct Inner {
    store: Stored,
    admission: Admission,
    /// In the order they are asked about one object.
    controllers: Vec<Box<dyn Controller>>,
    /// The outside systems that their declarations name.
    systems: Vec<Arc<dyn System>>,
    clocks: Clocks,
    times: Times,
    /// When this began, on the running clock.
    started: i64,
    told: Mutex<Told>,
    counts: Mutex<BTreeMap<String, Counts>>,
    /// Why the last question failed, by the object and the controller's place.
    failed: Mutex<BTreeMap<Ask, String>>,
    /// When decisions were stored that a budget still counts, the oldest first, on the running
    /// clock. The store has them; they are read from it once.
    past: Mutex<BTreeMap<Ask, Vec<i64>>>,
    audits: Mutex<u64>,
    /// For what people ask: the runtime follows its own from change to change.
    room: Mutex<Option<(Index, Arc<Room>)>>,
    failing: Mutex<Option<Failing>>,
    /// Something was told.
    wake: Notify,
    /// Marked changed when ends were stored.
    stored: watch::Sender<()>,
}

/// The runtime, the store it shares with the node link, and what nodes said. Cheap to clone.
#[derive(Clone)]
pub struct Control(Arc<Inner>);

fn locked<T>(m: &Mutex<T>) -> MutexGuard<'_, T> {
    m.lock().unwrap_or_else(PoisonError::into_inner)
}

impl Control {
    /// The runtime on the store that admission writes: both must be given the same one. Each crate
    /// that holds controllers or speaks with outside systems hands its own. Refused: a controller
    /// that the store does not declare, one given twice, one whose declaration this release cannot
    /// follow, and one that checks a system which is not given.
    pub async fn new<S: Store>(store: Arc<Watched<S>>, admission: Admission, mut controllers: Vec<Box<dyn Controller>>, systems: Vec<Arc<dyn System>>, clocks: Clocks) -> Result<Control, String> {
        let store = Stored::new(store);
        for (n, s) in systems.iter().enumerate() {
            if systems.iter().take(n).any(|other| other.name() == s.name()) {
                return Err(format!("the outside system {} was given twice", s.name()));
            }
        }
        let started = store.now().1;
        let order = store
            .read(|look| {
                for (n, c) in controllers.iter().enumerate() {
                    let name = c.name();
                    if controllers.iter().take(n).any(|other| other.name() == name) {
                        return Err(format!("the controller {name} was given twice"));
                    }
                    let declared = look.declaration(name)?.ok_or_else(|| format!("the store does not declare the controller {name}"))?;
                    declared.followed()?;
                    if let Some(check) = declared.of.checks.iter().find(|check| systems.iter().all(|s| s.name() != check.system)) {
                        return Err(format!("the controller {name} checks the outside system {}, which was not given", check.system));
                    }
                }
                Ok(look.declarations()?.iter().map(|d| d.of.name.clone()).collect::<Vec<_>>())
            })
            .await?;
        controllers.sort_by_key(|c| order.iter().position(|name| name == c.name()));
        Ok(Control(Arc::new(Inner {
            store,
            admission,
            controllers,
            systems,
            clocks,
            times: Times::shorter_by(clocks.shorter_by),
            started,
            told: Mutex::default(),
            counts: Mutex::default(),
            failed: Mutex::default(),
            past: Mutex::default(),
            audits: Mutex::default(),
            room: Mutex::default(),
            failing: Mutex::default(),
            wake: Notify::new(),
            stored: watch::Sender::new(()),
        })))
    }

    fn told(&self) -> MutexGuard<'_, Told> {
        locked(&self.0.told)
    }

    fn count(&self, controller: &str, f: impl FnOnce(&mut Counts)) {
        f(locked(&self.0.counts).entry(controller.to_owned()).or_default());
    }

    fn now(&self) -> Now {
        let (wall, running) = self.0.store.now();
        Now { wall, running }
    }

    // ---- The store, for the node link. ----

    /// Reads the store at its latest point.
    pub async fn read<T>(&self, f: impl FnOnce(&Look<'_>) -> Result<T, String>) -> Result<T, String> {
        self.0.store.read(f).await
    }

    /// The term this control plane leads in, which orders nodes' sessions. Asked before and after
    /// the read that judges a node: that read then holds what every earlier term wrote.
    pub fn term(&self) -> Result<u64, String> {
        self.0.store.term()
    }

    /// Writes a decision of a controller that the runtime does not run, about no declared object:
    /// one that runs in a node's session, or on a time of its own.
    pub async fn decide(&self, controller: &str, read_at: Index, d: Decision) -> Result<Index, Refused> {
        let fault = |message| Refused { code: "S0500", message };
        self.count(controller, |c| c.asked += 1);
        let known = self.read(|look| Ok((look.declaration(controller)?.map(|d| d.rev), look.root))).await.map_err(fault)?;
        let (Some(declared), tenant) = known else { return Err(fault(format!("there is no controller {controller}"))) };
        self.write(controller, declared, (tenant, None), read_at, d).await
    }

    async fn write(&self, controller: &str, declared: u64, (tenant, target): (Id, Option<Id>), read_at: Index, d: Decision) -> Result<Index, Refused> {
        let Decision { reason, reads, rows, own } = d;
        let d = ng_admission::Decision { controller: controller.to_owned(), declared, tenant, target, reason, read_at, reads, rows, own };
        let done = self.0.admission.decide(&d).await;
        self.count(controller, |c| if done.is_ok() { c.written += 1 } else { c.refused += 1 });
        done
    }

    /// Marked changed whenever an entry was applied.
    pub fn applied(&self) -> watch::Receiver<Index> {
        self.0.store.applied()
    }

    /// The wall clock, in milliseconds.
    pub fn wall(&self) -> i64 {
        self.now().wall
    }

    /// An identity for a new row, in the layout of a version 7 UUID as admission makes them.
    pub fn fresh(&self) -> Result<Id, String> {
        let mut b = [0u8; 16];
        std::fs::File::open("/dev/urandom").and_then(|mut f| f.read_exact(&mut b)).map_err(|e| format!("/dev/urandom: {e}"))?;
        b[..6].copy_from_slice(&self.wall().to_be_bytes()[2..8]);
        b[6] = 0x70 | (b[6] & 0x0f);
        b[8] = 0x80 | (b[8] & 0x3f);
        Ok(Id(b))
    }

    // ---- What a node's session tells. ----

    /// A whole report. The first of a session is what everything decided for the node waits for.
    pub fn heard(&self, node: Id, report: Report) {
        let came = self.now().running;
        self.told().heard(node, report, came);
        self.0.wake.notify_one();
    }

    /// The set the node has applied is what the store asked of it at this index.
    pub fn matches(&self, node: Id, session: SessionNo, at: Index) {
        if self.told().applied(node, session, at) {
            self.0.wake.notify_one();
        }
    }

    /// How executions ended. Each is told again until [`Control::take_stored`] names it.
    pub fn ended(&self, node: Id, ends: &[End]) {
        self.told().ended(node, ends);
        self.0.wake.notify_one();
    }

    /// The ends that have been stored since this was last asked, or that nothing is left to hold.
    /// None for a session that is no longer the node's, which could tell them to no one.
    pub fn take_stored(&self, node: Id, session: SessionNo) -> Vec<ExecId> {
        let mut t = self.told();
        if t.holds(node, session) { t.stored.remove(&node).unwrap_or_default() } else { Vec::new() }
    }

    /// Marked changed when [`Control::take_stored`] may have more.
    pub fn stored(&self) -> watch::Receiver<()> {
        self.0.stored.subscribe()
    }

    /// The session is over. What the node said counts no longer.
    pub fn gone(&self, node: Id, session: SessionNo) {
        let now = self.now().running;
        if self.told().gone(node, session, now) {
            self.0.wake.notify_one();
        }
    }

    /// The items of a node's set that could not be made, in place of those named before. The node
    /// has all the others.
    pub fn left_out(&self, node: Id, session: SessionNo, items: Vec<LeftOut>) {
        let mut t = self.told();
        if !t.holds(node, session) {
            return;
        }
        let before = t.left_out.remove(&node).unwrap_or_default();
        for i in items.iter().filter(|i| !before.contains(i)) {
            eprintln!("ngd: left out of the set of node {}: {:?} of {}: {}", id_text(node), i.item, id_text(i.object), i.why);
        }
        if !items.is_empty() {
            t.left_out.insert(node, items);
        }
    }

    // ---- What a person asks. ----

    /// Holds a person's ask for a backup of a volume, for a while after it came last. `person` is whose
    /// it is, and `by` how a record names them.
    pub fn ask_backup(&self, id: Id, (tenant, volume): (Id, Id), (person, by): (Id, String)) -> Result<(), NotHeld> {
        let now = self.now().running;
        self.told().asked(BackupAsk { id, volume, tenant, person, by, since: now, came: now })?;
        self.0.wake.notify_one();
        Ok(())
    }

    /// Every controller the store declares, in the order they are asked.
    pub async fn standing(&self) -> Result<Standings, String> {
        let (generation, index, declared) = self.read(|look| Ok((look.generation, look.point, look.declarations()?))).await?;
        let counts = locked(&self.0.counts).clone();
        let one = |d: &Arc<Declared>| {
            let Counts { asked, written, refused, missed, waiting, held } = counts.get(&d.of.name).copied().unwrap_or_default();
            Standing { name: d.of.name.clone(), runs: d.of.runs, built: self.built(d), asked, written, refused, missed, waiting, held }
        };
        let left_out = self.told().left_out.values().map(|items| items.len() as u64).sum();
        let audits = *locked(&self.0.audits);
        Ok(Standings { generation, index, controllers: declared.iter().map(one).collect(), left_out, audits, stopped: self.stopped() })
    }

    /// What the change feed stands still at, once it has for long enough to be called stopped.
    fn stopped(&self) -> Option<Stopped> {
        let now = self.now().running;
        locked(&self.0.failing).as_ref().filter(|f| now - f.since >= STOPPED).map(|f| Stopped { at: f.at, for_ms: u64::try_from(now - f.since).unwrap_or(0), error: f.error.clone() })
    }

    /// Until when a decision is held, with the budget that holds it.
    pub(crate) fn held(&self, ask: Ask, d: &Declared, running: i64) -> Option<(i64, u32, i64)> {
        let (budget, refill) = self.budget(d);
        let until = held_until(locked(&self.0.past).get(&ask)?, budget, refill, running)?;
        Some((until, budget, refill))
    }

    fn budget(&self, d: &Declared) -> (u32, i64) {
        (d.of.budget, self.0.times.of(i64::try_from(d.of.refill_ms).unwrap_or(i64::MAX)))
    }

    /// The running clock.
    pub(crate) fn running(&self) -> i64 {
        self.now().running
    }

    pub(crate) fn longest_step(&self) -> Duration {
        millis(self.0.times.of(LONGEST_STEP).max(1_000))
    }

    fn audit_every(&self) -> i64 {
        i64::try_from(self.0.clocks.audit_every.as_millis()).unwrap_or(i64::MAX)
    }

    /// The runtime's controllers are given to it. One that runs in a node's session is the
    /// session's own code.
    fn built(&self, d: &Declared) -> bool {
        match d.of.runs {
            Runs::Runtime => self.0.controllers.iter().any(|c| c.name() == d.of.name),
            Runs::Session => true,
        }
    }

    /// Reads for an answer to a person, on the connections of people's reads.
    pub async fn read_for<T>(&self, who: Id, f: impl FnOnce(&Look<'_>) -> Result<T, String>) -> Result<T, String> {
        self.0.store.read_for(who, f).await
    }

    /// Asks the controllers for a person: as things are, and as they would be if something were so.
    pub async fn inquire<T>(&self, who: Id, suppose: Option<Suppose>, f: impl FnOnce(&Inquiry<'_>) -> Result<T, String>) -> Result<T, String> {
        let (says, left_out) = {
            let told = self.told();
            (told.says.clone(), told.left_out.clone())
        };
        let now = self.now();
        self.read_for(who, |look| f(&Inquiry::new(self, look, now, says, left_out, suppose)?)).await
    }

    pub(crate) fn times(&self) -> &Times {
        &self.0.times
    }

    /// When this began, on the running clock.
    pub(crate) fn started(&self) -> i64 {
        self.0.started
    }

    /// A controller that the runtime runs, as it is asked about an object, and why that failed
    /// last if it did.
    pub(crate) fn of(&self, object: Id, controller: &str) -> Option<(Ask, &dyn Controller, Option<String>)> {
        let place = self.0.controllers.iter().position(|c| c.name() == controller)?;
        let ask = Ask { object, controller: place };
        let failed = locked(&self.0.failed).get(&ask).cloned();
        Some((ask, &*self.0.controllers[place], failed))
    }

    /// What nodes may still be given at a point of the store. It is read from every placement, so
    /// it is kept until the store has moved.
    pub(crate) fn room(&self, look: &Look<'_>) -> Result<Arc<Room>, String> {
        let kept = locked(&self.0.room).as_ref().filter(|(at, _)| *at == look.point).map(|(_, room)| Arc::clone(room));
        if let Some(room) = kept {
            return Ok(room);
        }
        let room = Arc::new(Room::read(look)?);
        *locked(&self.0.room) = Some((look.point, Arc::clone(&room)));
        Ok(room)
    }

    // ---- The runtime. ----

    /// Runs the controllers for as long as the process lives. A fault in the runtime's own code
    /// ends all it had in memory, and it begins again from the store.
    pub async fn run(self) {
        loop {
            // It ends with this future, as a task of its own would not.
            let mut one = JoinSet::new();
            one.spawn(Run::new(self.clone()).lives());
            match one.join_next().await {
                Some(Err(end)) if end.is_panic() => {}
                // The process ends.
                Some(_) | None => return,
            }
            self.fails(None, "a fault in the runtime's code".to_owned());
            tokio::time::sleep(Duration::from_secs(1)).await;
        }
    }

    /// The changes could not be followed. That is told once it has gone on for a while.
    fn fails(&self, at: Option<Index>, error: String) {
        let now = self.now().running;
        let mut failing = locked(&self.0.failing);
        match &mut *failing {
            // The 10 s are counted at one change.
            Some(f) if f.at == at => {
                f.error = error;
                if !f.said && now - f.since >= STOPPED {
                    f.said = true;
                    let at = at.map_or("the start".to_owned(), |at| format!("index {}", at.0));
                    eprintln!("ngd: the controllers have stopped: for {} ms the change at {at} could not be followed: {}", now - f.since, f.error);
                }
            }
            Some(_) | None => *failing = Some(Failing { at, since: now, error, said: false }),
        }
    }

    fn follows(&self) {
        if let Some(f) = locked(&self.0.failing).take().filter(|f| f.said) {
            eprintln!("ngd: the controllers go on, after {} ms", self.now().running - f.since);
        }
    }
}

/// When the next step is due.
enum Next {
    Now,
    /// When something comes, or after this long.
    At(Duration),
}

/// Every object asked about once more, a few at a time, each only while nothing else is to be.
struct Audit {
    /// When the next begins, on the running clock.
    due: i64,
    /// What is left to ask of the one that has begun, and how much it asked.
    left: VecDeque<(Id, Ask)>,
    asked: u64,
    on: bool,
}

/// A question that was asked, on its way to be written or kept.
struct Question {
    lane: Id,
    ask: Ask,
    tenant: Id,
    declared: u64,
    read_at: Index,
    answer: Result<Answer, String>,
    /// Until when the budget holds what it is to write.
    held: Option<i64>,
    audit: bool,
}

/// The runtime's memory. All of it can be lost.
struct Run {
    control: Control,
    applied: watch::Receiver<Index>,
    /// Something may have been applied that was not followed.
    unread: bool,
    /// The index the changes were followed up to. None: every object is to be asked about.
    after: Option<Index>,
    /// The last one they were, whatever came after.
    followed: Option<Index>,
    /// What was told and not followed yet.
    news: News,
    /// Rows that changed since ends were last looked at.
    changed: BTreeSet<Id>,
    /// Changed rows whose earlier references are still to be read.
    parted: Vec<Changed>,
    /// Those whose earlier references were read, with the objects they led to.
    was: Vec<(Changed, BTreeSet<Id>)>,
    /// The controllers' declarations, in their order.
    declared: Vec<Arc<Declared>>,
    room: Room,
    shared: RefCell<Shared>,
    todo: Turns,
    waits: Waits,
    steps: Steps,
    /// How often in a row a question's decision was refused as stale.
    stale: BTreeMap<Ask, u32>,
    /// How often in a row a question failed, with nothing it rests on changed.
    failures: BTreeMap<Ask, u32>,
    audit: Audit,
}

impl Run {
    fn new(control: Control) -> Run {
        // What an earlier one had kept is gone.
        for c in locked(&control.0.counts).values_mut() {
            (c.waiting, c.held) = (0, 0);
        }
        locked(&control.0.failed).clear();
        let audit = Audit { due: control.now().running.saturating_add(control.audit_every()), left: VecDeque::new(), asked: 0, on: false };
        Run {
            applied: control.applied(),
            control,
            unread: true,
            after: None,
            followed: None,
            news: News::default(),
            changed: BTreeSet::new(),
            parted: Vec::new(),
            was: Vec::new(),
            declared: Vec::new(),
            room: Room::default(),
            shared: RefCell::default(),
            todo: Turns::default(),
            waits: Waits::default(),
            steps: Steps::default(),
            stale: BTreeMap::new(),
            failures: BTreeMap::new(),
            audit,
        }
    }

    /// One step after another. It has no end.
    async fn lives(mut self) -> Infallible {
        loop {
            let pause = match self.step().await {
                Ok(next) => {
                    self.control.follows();
                    match next {
                        Next::Now => continue,
                        Next::At(pause) => pause,
                    }
                }
                Err(e) => {
                    // What was not followed is still to be. An audit would judge by what is not known.
                    self.control.fails(self.followed.map(|at| Index(at.0 + 1)), e);
                    self.audit.left.clear();
                    self.audit.on = false;
                    tokio::time::sleep(Duration::from_secs(1)).await;
                    continue;
                }
            };
            tokio::select! {
                // The other end is dropped with the store, when the process ends.
                Ok(()) = self.applied.changed() => self.applied.mark_changed(),
                () = self.control.0.wake.notified() => {}
                Some((with, took)) = self.steps.ends(&self.control) => self.control.told().took(with, took),
                () = tokio::time::sleep(pause) => {}
            }
        }
    }

    /// Follows what is new and asks what is to be asked. A step that fails loses nothing: what it
    /// did not follow is followed by the next.
    async fn step(&mut self) -> Result<Next, String> {
        let control = self.control.clone();
        if self.applied.has_changed().unwrap_or(false) {
            self.applied.borrow_and_update();
            self.unread = true;
        }
        while let Some((with, took)) = self.steps.ended(&control) {
            control.told().took(with, took);
        }
        let says = {
            let mut t = control.told();
            self.news.add(std::mem::take(&mut t.news));
            t.says.clone()
        };
        let now = control.now();
        self.wake(self.waits.on_time(now), true);
        let nodes = self.news.nodes.iter().flat_map(|node| self.waits.on_node(*node));
        let applied = self.news.applied.iter().flat_map(|(node, to)| self.waits.on_applied(*node, *to));
        let over = nodes.chain(applied).collect();
        self.wake(over, false);
        self.news.applied.clear();
        if !self.behind() && !self.audits(now) {
            let audit = millis(self.audit.due - now.running);
            return Ok(Next::At(self.waits.due(now).map_or(audit, |due| due.min(audit))));
        }
        self.earlier().await;
        let questions = control
            .read(|look| {
                self.follow(look, &says)?;
                // What a changed row referred to before is read next, and may ask more.
                if self.todo.is_empty() && self.parted.is_empty() { self.audited(look, &says, now) } else { Ok(self.questions(look, &says)) }
            })
            .await?;
        for q in questions {
            self.answered(q).await;
        }
        self.steps.begin(&control);
        Ok(Next::Now)
    }

    /// Whether anything is still to be followed or asked, with all that a step that failed left.
    fn behind(&self) -> bool {
        // What was applied has ended its waits by now, and nothing else follows it.
        let News { instances, volumes, nodes, gateways, signed_out, backups, asked, steps, applied: _ } = &self.news;
        let news = !(instances.is_empty() && volumes.is_empty() && nodes.is_empty() && gateways.is_empty() && signed_out.is_empty() && backups.is_empty() && asked.is_empty() && steps.is_empty());
        let rows = !(self.parted.is_empty() && self.was.is_empty() && self.changed.is_empty());
        self.unread || self.after.is_none() || news || rows || !self.todo.is_empty()
    }

    /// Asks again what waited for something that has come. After a time alone, a failure is still
    /// one in a row.
    fn wake(&mut self, over: Vec<Ask>, time: bool) {
        for ask in over {
            if let Some(lane) = self.unwait(ask) {
                if !time {
                    self.failures.remove(&ask);
                }
                self.todo.add(lane, ask);
            }
        }
    }

    /// Asks these, for a change of what their controllers declare.
    fn asks(&mut self, asks: BTreeSet<(Id, Ask)>) {
        for (lane, ask) in asks {
            self.failures.remove(&ask);
            self.todo.add(lane, ask);
        }
    }

    fn unwait(&mut self, ask: Ask) -> Option<Id> {
        let was = self.waits.remove(ask)?;
        self.control.count(self.control.0.controllers[ask.controller].name(), |c| {
            c.waiting -= 1;
            c.held -= u64::from(was.why == Why::Held);
        });
        Some(was.lane)
    }

    fn wait(&mut self, lane: Id, ask: Ask, why: Why, until: Vec<Until>) {
        self.unwait(ask);
        self.waits.insert(ask, lane, why, until);
        self.control.count(self.control.0.controllers[ask.controller].name(), |c| {
            c.waiting += 1;
            c.held += u64::from(why == Why::Held);
        });
    }

    // ---- The audit. ----

    /// Whether an audit has begun, or is to.
    fn audits(&self, now: Now) -> bool {
        self.audit.on || self.audit.due <= now.running
    }

    /// Asks a few objects more of the audit, once every change up to the look's point was followed
    /// and nothing is left to ask for one. `now` is the step's own: a time that came since then has
    /// not been followed yet.
    fn audited(&mut self, look: &Look<'_>, says: &Heardsay, now: Now) -> Result<Vec<Question>, String> {
        if !self.audits(now) {
            return Ok(Vec::new());
        }
        if !self.audit.on {
            self.audit = Audit { due: self.audit.due, left: self.everyone(look)?.into(), asked: 0, on: true };
        }
        let mut out = Vec::new();
        while out.len() < AT_ONCE {
            let Some((lane, ask)) = self.audit.left.pop_front() else {
                self.audited_all(now);
                break;
            };
            // What is held, fails or takes a step is asked again at its own time.
            if self.waits.why(ask).is_some_and(|why| why != Why::Asked) {
                continue;
            }
            self.audit.asked += 1;
            let q = self.ask_one(look, says, now, lane, ask, true);
            let writes = matches!(q.answer, Ok(Answer::Write(_)));
            out.push(q);
            if writes {
                break;
            }
        }
        Ok(out)
    }

    fn audited_all(&mut self, now: Now) {
        let missed: u64 = locked(&self.control.0.counts).values().map(|c| c.missed).sum();
        *locked(&self.control.0.audits) += 1;
        eprintln!("ngd: an audit asked {} questions; causes missed since the start: {missed}", self.audit.asked);
        self.audit = Audit { due: now.running.saturating_add(self.control.audit_every()), left: VecDeque::new(), asked: 0, on: false };
        self.forget(now);
    }

    /// Drops the times of decisions that no budget counts any more.
    fn forget(&self, now: Now) {
        let longest = self.declared.iter().map(|d| self.control.budget(d)).map(|(budget, refill)| counts_for(budget, refill)).max().unwrap_or(0);
        locked(&self.control.0.past).retain(|_, times| times.last().is_some_and(|at| at.saturating_add(longest) > now.running));
    }

    // ---- What changed, and whom it concerns. ----

    /// Reads what the changed rows referred to before, for the paths that follow that. When it can
    /// no longer be read, everything is asked about.
    async fn earlier(&mut self) {
        let rows = std::mem::take(&mut self.parted);
        let mut was = vec![BTreeSet::new(); rows.len()];
        for at in rows.iter().flat_map(|c| &c.parted).collect::<BTreeSet<_>>() {
            let of: Vec<usize> = (0..rows.len()).filter(|n| rows[*n].parted.contains(at)).collect();
            let read = self.control.0.store.read_at(Index(at.0.saturating_sub(1)), |look| of.iter().map(|n| look.refers_to(rows[*n].row.id, None)).collect::<Result<Vec<_>, _>>());
            match read.await {
                Ok(ids) => of.iter().zip(ids).for_each(|(n, ids)| was[*n].extend(ids)),
                Err(e) => {
                    eprintln!("ngd: the controllers: the store before index {}: {e}; every object is asked about", at.0);
                    self.after = None;
                    return;
                }
            }
        }
        self.was.extend(rows.into_iter().zip(was));
    }

    /// Follows every change up to the look's point, and what was told.
    fn follow(&mut self, look: &Look<'_>, says: &Heardsay) -> Result<(), String> {
        // Something may have been applied that nothing was marked for yet.
        self.unread |= self.after != Some(look.point);
        while self.unread {
            self.followed = self.after.or(self.followed);
            let Some(after) = self.after else {
                self.everything(look, says)?;
                break;
            };
            match look.part(after)? {
                Some((changes, all)) => {
                    let to = changes.last().map_or(look.point, |c| c.index);
                    if self.part(look, &changes)? {
                        self.after = Some(if all { look.point } else { to });
                        self.unread = !all;
                    } else {
                        self.after = None;
                    }
                }
                // They are not held any more.
                None => self.after = None,
            }
        }
        (self.unread, self.followed) = (false, self.after);
        self.before(look)?;
        self.said(look, says)
    }

    /// Asks about every object, as at the start.
    fn everything(&mut self, look: &Look<'_>, says: &Heardsay) -> Result<(), String> {
        let mut declared = Vec::new();
        for c in &self.control.0.controllers {
            let d = look.declaration(c.name())?.ok_or_else(|| format!("the store does not declare the controller {}", c.name()))?;
            d.followed()?;
            declared.push(d);
        }
        let room = Room::read(look)?;
        (self.declared, self.room, self.shared) = (declared, room, RefCell::default());
        let mut asks = self.everyone(look)?;
        asks.extend(self.recall(look)?);
        (self.parted, self.was) = (Vec::new(), Vec::new());
        self.changed.extend(says.nodes.values().filter_map(|n| n.heard.as_ref()).flat_map(|h| h.ends.iter().map(|e| e.instance)));
        self.wake(self.waits.everyone(), false);
        // A declaration may have changed, and what was found by the old one is no audit.
        self.audit.left.clear();
        self.audit.on = false;
        self.asks(asks.into_iter().collect());
        self.after = Some(look.point);
        Ok(())
    }

    /// Every question there is, each once and in the order of the tenants' lists.
    fn everyone(&self, look: &Look<'_>) -> Result<Vec<(Id, Ask)>, String> {
        let (mut out, mut seen) = (Vec::new(), BTreeSet::new());
        for (controller, d) in self.declared.iter().enumerate() {
            for kind in &d.of.acts_on {
                for row in look.everywhere(kind)? {
                    let ask = Ask { object: row.id, controller };
                    if seen.insert(ask) {
                        out.push((look.lane(row.tenant)?, ask));
                    }
                }
            }
            // A deleted object is in no list. What is left of it is about it, or about an object of
            // another controller that writes the same kind.
            let mut left = BTreeSet::new();
            for kind in &d.of.writes {
                let about = look.everywhere(kind)?.into_iter().filter_map(|row| row.target);
                self.ask(look, controller, about.filter(|id| !seen.contains(&Ask { object: *id, controller })), &mut left)?;
            }
            out.extend(left);
        }
        Ok(out)
    }

    /// Reads from the store, once, the decisions that the budgets still count, so that a restart
    /// forgets no hold. In the same stretch of the log an object may have been deleted that nothing
    /// is about yet, and so is in no list: each is to be asked about.
    fn recall(&self, look: &Look<'_>) -> Result<Vec<(Id, Ask)>, String> {
        let mut past = locked(&self.control.0.past);
        let first = past.is_empty();
        let longest = self.declared.iter().map(|d| self.control.budget(d)).map(|(budget, refill)| counts_for(budget, refill)).max().unwrap_or(0);
        let (decided, before) = look.decided_since(self.control.now().running.saturating_sub(longest))?;
        let actors = self.declared.iter().map(|d| look.actor_of(&d.of.name)).collect::<Result<Vec<_>, _>>()?;
        for Decided { actor, target, running } in decided.into_iter().filter(|_| first) {
            if let Some(controller) = actors.iter().position(|a| *a == Some(actor)) {
                past.entry(Ask { object: target, controller }).or_default().push(running);
            }
        }
        let mut asks = BTreeSet::new();
        for (id, _) in look.changed(before)?.unwrap_or_default() {
            for controller in 0..self.declared.len() {
                self.ask(look, controller, [id], &mut asks)?;
            }
        }
        Ok(asks.into_iter().collect())
    }

    /// Follows one part of the changes. Everything is read first, so that a read that fails leaves
    /// nothing half done. False: a declaration is among them, so every object is to be asked about
    /// by the new one.
    fn part(&mut self, look: &Look<'_>, changes: &[Change]) -> Result<bool, String> {
        let rows = Changed::of(look, changes)?;
        if rows.iter().any(|c| c.kind.as_deref() == Some(CONTROLLER)) {
            return Ok(false);
        }
        let (mut asks, mut all) = (BTreeSet::new(), BTreeSet::new());
        let mut moved = Vec::new();
        for c in &rows {
            if let Some(kind) = &c.kind {
                moved.extend(Moved::of(look, &c.row, kind)?);
            }
            // A path that follows what the row referred to before is walked once that is read.
            self.led(look, c, |read| !read.is_of_targets(), &BTreeSet::new(), (&mut asks, &mut all))?;
        }
        let mut nodes = BTreeSet::new();
        for c in rows.iter().filter(|c| self.is_of_node(c)) {
            nodes.extend(node_of(look, &c.row)?);
        }
        self.shared.get_mut().changed(&rows.iter().filter_map(|c| c.kind.as_deref()).collect());
        let ids: BTreeSet<Id> = rows.iter().map(|c| c.row.id).collect();
        let mut over = self.waits.on_room(&self.room.apply(moved));
        let about: BTreeSet<Id> = rows.iter().filter_map(|c| c.row.target).collect();
        over.extend(ids.union(&about).flat_map(|id| self.waits.on_row(*id)));
        over.extend(nodes.iter().flat_map(|node| self.waits.on_node(*node)));
        self.wake(over, false);
        self.asks(asks);
        let retired: BTreeSet<Id> = rows.iter().filter(|c| c.retired).map(|c| c.row.id).collect();
        self.control.told().retired(&retired);
        self.changed.extend(ids);
        let by_targets = |c: &Changed| self.declared.iter().flat_map(|d| &d.reads).any(|r| r.is_of_targets() && r.is_of(c.kind.as_deref(), c.row.class));
        self.parted.extend(rows.into_iter().filter(by_targets));
        Ok(true)
    }

    /// Whether a change is of what a node can do. Whoever waits for the node may have what it asks
    /// for now. What the node has room for ends the waits for that, and only those it is enough for.
    fn is_of_node(&self, c: &Changed) -> bool {
        let Some(kind) = c.kind.as_deref() else { return false };
        let read = |f: &String| !room::counts(kind, f) && self.declared.iter().flat_map(|d| &d.reads).any(|r| r.kind == kind && r.is_of_placed() && r.shows(f));
        matches!(kind, "node" | "node_facts") && (c.state || c.fields.iter().any(read))
    }

    /// Follows the paths that lead to what a changed row refers to, or did.
    fn before(&mut self, look: &Look<'_>) -> Result<(), String> {
        let (mut asks, mut all) = (BTreeSet::new(), BTreeSet::new());
        for (c, was) in &self.was {
            self.led(look, c, crate::paths::Read::is_of_targets, was, (&mut asks, &mut all))?;
        }
        self.was.clear();
        self.asks(asks);
        Ok(())
    }

    /// The questions a changed row leads to, by the reads that are of this sort. `all`: the controllers
    /// that are asked about everything by now. Many rows may lead there at once, and it is read once.
    fn led(&self, look: &Look<'_>, c: &Changed, of: impl Fn(&crate::paths::Read) -> bool, was: &BTreeSet<Id>, (asks, all): (&mut BTreeSet<(Id, Ask)>, &mut BTreeSet<usize>)) -> Result<(), String> {
        for (controller, d) in self.declared.iter().enumerate() {
            for read in d.reads.iter().filter(|r| r.is_of(c.kind.as_deref(), c.row.class) && of(r)) {
                let own = || read.is_of_own_secrets() && c.row.tenant == look.root && own_secret(&c.row.name) == Some(d.of.name.as_str());
                if (read.is_of_all() || own()) && read.sees(c) {
                    if !all.insert(controller) {
                        continue;
                    }
                    for kind in &d.of.acts_on {
                        for row in look.everywhere(kind)? {
                            asks.insert((look.lane(row.tenant)?, Ask { object: row.id, controller }));
                        }
                    }
                } else {
                    self.ask(look, controller, lead(look, read, c, was)?, asks)?;
                }
            }
        }
        Ok(())
    }

    /// Adds the objects that a controller acts on.
    fn ask(&self, look: &Look<'_>, controller: usize, objects: impl IntoIterator<Item = Id>, asks: &mut BTreeSet<(Id, Ask)>) -> Result<(), String> {
        for object in objects {
            let Some(row) = look.get(object)? else { continue };
            // One that a tenant declared has no name here, and is acted on by naming all.
            let kind = look.kind_named(row.kind)?.unwrap_or_default();
            if self.declared[controller].of.acts_on_kind(&kind, row.class) {
                asks.insert((look.lane(row.tenant)?, Ask { object, controller }));
            }
        }
        Ok(())
    }

    /// Follows what nodes and outside systems said. A change of what is said of an instance, a volume
    /// or a run of backups leads where a change of its row does, and one of a gateway or a sign-in to itself; and
    /// when a node is heard, or no longer is, that is a change for all of them that it has.
    fn said(&mut self, look: &Look<'_>, says: &Heardsay) -> Result<(), String> {
        let mut asks = BTreeSet::new();
        let (mut instances, mut volumes, mut gateways) = (self.news.instances.clone(), self.news.volumes.clone(), self.news.gateways.clone());
        let mut backups = self.news.backups.clone();
        for node in &self.news.nodes {
            instances.extend(look.referrers(*node, "instance", Some("node"))?.iter().map(|row| row.id));
            volumes.extend(look.referrers(*node, "volume_node", Some("node"))?.iter().filter_map(|row| row.target));
            gateways.extend(look.referrers(*node, "gateway", Some("node"))?.iter().map(|row| row.id));
            backups.extend(look.referrers(*node, "backup_run", Some("node"))?.iter().map(|row| row.id));
        }
        let of = |all: &BTreeSet<Id>, kind| all.iter().map(|id| (*id, kind)).collect::<Vec<_>>();
        for (id, kind) in [of(&instances, "instance"), of(&volumes, "volume"), of(&backups, "backup_run")].concat() {
            // A node may say anything of an identity, and is believed only of what it is asked for.
            let Some(row) = look.get(id)? else { continue };
            if look.kind_named(row.kind)?.as_deref() != Some(kind) {
                continue;
            }
            let observes = |d: &Declared| match kind {
                "volume" => d.observes_volumes(),
                "backup_run" => d.observes_backups(),
                _ => d.observes_instances(),
            };
            for (controller, d) in self.declared.iter().enumerate().filter(|(_, d)| observes(d)) {
                for read in d.reads.iter().filter(|r| r.kind == kind) {
                    self.ask(look, controller, walk(look, read, &row)?, &mut asks)?;
                }
            }
        }
        for (controller, d) in self.declared.iter().enumerate() {
            if d.observes_gateways() {
                self.ask(look, controller, gateways.iter().copied(), &mut asks)?;
            }
            if d.observes_signed_out() {
                self.ask(look, controller, self.news.signed_out.iter().copied(), &mut asks)?;
            }
            if d.observes_asks() {
                self.ask(look, controller, self.news.asked.iter().copied(), &mut asks)?;
            }
            let steps = self.news.steps.iter().filter(|(_, system)| d.period(system).is_some());
            self.ask(look, controller, steps.map(|(object, _)| *object), &mut asks)?;
        }
        let (settled, no_more) = settled(look, says, &(&instances | &self.changed))?;
        let mut left = BTreeSet::new();
        for (object, _) in &self.news.steps {
            if look.get(*object)?.is_none_or(|row| row.state == State::Retired) {
                left.insert(*object);
            }
        }

        self.asks(asks);
        self.news = News::default();
        self.changed.clear();
        // An object may go while a step of it runs.
        self.control.told().retired(&left);
        if !settled.is_empty() {
            let mut told = self.control.told();
            told.settled(&settled);
            told.retired(&no_more);
            drop(told);
            self.control.0.stored.send_replace(());
        }
        Ok(())
    }

    // ---- Questions. ----

    /// Asks what is next, until there is something to write: what is asked after that would rest on
    /// what the store no longer has.
    fn questions(&mut self, look: &Look<'_>, says: &Heardsay) -> Vec<Question> {
        let mut out = Vec::new();
        while out.len() < AT_ONCE {
            let Some((lane, ask)) = self.todo.next() else { break };
            let now = self.control.now();
            let q = self.ask_one(look, says, now, lane, ask, false);
            let writes = matches!(q.answer, Ok(Answer::Write(_))) && q.held.is_none();
            out.push(q);
            if writes {
                break;
            }
        }
        out
    }

    /// Asks a controller about one object. Whatever fails is that question's failure.
    fn ask_one(&mut self, look: &Look<'_>, says: &Heardsay, now: Now, lane: Id, ask: Ask, audit: bool) -> Question {
        let control = Arc::clone(&self.control.0);
        let c = &*control.controllers[ask.controller];
        let d = Arc::clone(&self.declared[ask.controller]);
        let world = World { says, room: &self.room, now, times: &control.times, started: control.started };
        let nothing = |why: &str| Ok(Answer::Nothing { why: why.into() });
        let row = look.get(ask.object).and_then(|row| row.map(|row| Ok((look.lives(row.tenant)?, row))).transpose());
        let (tenant, answer) = match row {
            Ok(Some((true, row))) => (row.tenant, self.control.fresh().and_then(|seed| invoke(look, c, &d, &row, &world, &self.shared, seed))),
            Ok(Some((false, row))) => (row.tenant, nothing("its tenant is deleted")),
            Ok(None) => (look.root, nothing("the object is gone")),
            Err(e) => (look.root, Err(e)),
        };
        if !audit {
            self.control.count(c.name(), |c| c.asked += 1);
        }
        let held = if let Ok(Answer::Write(_)) = &answer { self.control.held(ask, &d, now.running).map(|(until, ..)| until) } else { None };
        Question { lane, ask, tenant, declared: d.rev, read_at: look.point, answer, held, audit }
    }

    /// Writes what was answered, or keeps what it waits for.
    async fn answered(&mut self, Question { lane, ask, tenant, declared, read_at, answer, held, audit }: Question) {
        let control = self.control.clone();
        let name = control.0.controllers[ask.controller].name();
        let was = self.waits.why(ask);
        self.unwait(ask);
        let stale = self.stale.remove(&ask).unwrap_or(0);
        if !matches!(answer, Ok(Answer::Step { .. })) {
            self.steps.forget(ask);
        }
        if audit && matches!(answer, Ok(Answer::Write(_) | Answer::Step { .. })) {
            control.count(name, |c| c.missed += 1);
            eprintln!("ngd: the audit found a cause that {name} was not asked for, about {}", id_text(ask.object));
        }
        let failed = match answer {
            Ok(Answer::Nothing { why: _ }) => None,
            Ok(Answer::Wait { until, why: _ }) => {
                self.wait(lane, ask, Why::Asked, until);
                None
            }
            // An audit takes no step. The object is asked about in its turn, for what was missed.
            Ok(Answer::Step { .. }) if audit => {
                self.todo.add(lane, ask);
                None
            }
            Ok(Answer::Step { system, step, why: _ }) => {
                let until = self.pause(ask, system, &step);
                if until.is_some() {
                    self.steps.forget(ask);
                } else if let Some(system) = control.0.systems.iter().find(|s| s.name() == system) {
                    self.steps.want(lane, ask, Arc::clone(system), step);
                }
                self.wait(lane, ask, Why::Step, until.map(|at| Until::Time { at, clock: Clock::Running }).into_iter().collect());
                None
            }
            // It is not kept: at the end of the hold the controller decides from what is so then.
            Ok(Answer::Write(d)) if held.is_some() => {
                if was != Some(Why::Held) {
                    eprintln!("ngd: {name} for {}: its budget holds this: {}", id_text(ask.object), d.reason);
                }
                self.wait(lane, ask, Why::Held, held.map(|at| Until::Time { at, clock: Clock::Running }).into_iter().collect());
                None
            }
            Ok(Answer::Write(mut d)) => {
                if audit {
                    d.reason.insert_str(0, "audit: ");
                }
                let reason = d.reason.clone();
                match control.write(name, declared, (tenant, Some(ask.object)), read_at, d).await {
                    // Its rows lead back to the object, so it is asked about again.
                    Ok(at) => {
                        self.stored(ask);
                        eprintln!("ngd: {name} at 1.{}: {reason}", at.0);
                        None
                    }
                    // Something it read has changed, and is followed before it is asked again.
                    Err(e) if e.code == STALE && stale < STALE_IN_A_ROW => {
                        self.stale.insert(ask, stale + 1);
                        self.todo.add(lane, ask);
                        None
                    }
                    Err(e) => Some(format!("{} {}", e.code, e.message)),
                }
            }
            Err(why) => {
                control.count(name, |c| c.refused += 1);
                Some(why)
            }
        };
        let mut told = locked(&control.0.failed);
        match failed {
            None => {
                told.remove(&ask);
                drop(told);
                self.failures.remove(&ask);
            }
            Some(why) => {
                // Said once, for as long as it fails the same way.
                if told.get(&ask) != Some(&why) {
                    eprintln!("ngd: {name} for {}: {why}", id_text(ask.object));
                    told.insert(ask, why);
                }
                drop(told);
                let n = self.failures.entry(ask).or_default();
                let again = AGAIN.saturating_mul(1 << (*n).min(16)).min(AGAIN_LAST);
                *n = n.saturating_add(1);
                let at = control.now().running + control.0.times.of(again);
                self.wait(lane, ask, Why::Failed, vec![Until::Time { at, clock: Clock::Running }]);
            }
        }
    }

    /// Until when a step has to wait, since it is the one that was taken last. It is never longer
    /// than the period in which the controller declares that it checks the system.
    fn pause(&self, ask: Ask, system: &str, step: &Json) -> Option<i64> {
        let times = &self.control.0.times;
        let told = self.control.told();
        let last = told.says.taken(ask.object, system).filter(|last| last.took.step == *step)?;
        let again = AGAIN.saturating_mul(1 << (last.times - 1).min(16)).min(AGAIN_LAST);
        let period = self.declared[ask.controller].period(system).unwrap_or(AGAIN_LAST);
        let until = last.took.at + times.of(again.min(period).max(AGAIN));
        (until > self.control.running()).then_some(until)
    }

    /// Counts a decision that was stored, for the budget.
    fn stored(&self, ask: Ask) {
        let running = self.control.now().running;
        let (budget, refill) = self.control.budget(&self.declared[ask.controller]);
        let mut past = locked(&self.control.0.past);
        let times = past.entry(ask).or_default();
        times.push(running);
        times.retain(|at| at.saturating_add(counts_for(budget, refill)) > running);
    }
}

/// Ends, each with the node that told it, and the instances among theirs that are no more: a node
/// that was away can tell of one after its row has gone.
type Settled = (Vec<(Id, ExecId)>, BTreeSet<Id>);

/// The ends told of these instances that the store holds by now, or never will.
fn settled(look: &Look<'_>, says: &Heardsay, instances: &BTreeSet<Id>) -> Result<Settled, String> {
    let (mut out, mut no_more) = (Vec::new(), BTreeSet::new());
    for (from, h) in says.nodes.iter().filter_map(|(id, n)| Some((*id, n.heard.as_ref()?))) {
        for end in h.ends.iter().filter(|e| instances.contains(&e.instance)) {
            let row = look.object(end.instance)?.filter(|r| r.live() && r.kind == "instance");
            if row.is_none() {
                no_more.insert(end.instance);
            }
            let node = row.as_ref().map(|r| look.node_of(r.id)).transpose()?.flatten();
            let holder = row.as_ref().map(|r| EndHolder {
                on_this_node: node == Some(from),
                asked: matches!(r.text("state"), "placed" | "backoff"),
                generation: r.int("generation"),
                counted: r.value("last_end")["ends"].as_str().unwrap_or_default(),
            });
            if end_is_settled(holder, i64::try_from(end.generation).unwrap_or(i64::MAX), &id_text(end.id.0)) {
                out.push((from, end.id));
            }
        }
    }
    Ok((out, no_more))
}
