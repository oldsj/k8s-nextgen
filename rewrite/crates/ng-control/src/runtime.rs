//! The runtime: one task that asks every controller about every object something changed for. One
//! question after another, so a node's room is never given twice.
//!
//! A step reads the store at one point. It follows every change up to there, and then asks one
//! question at the same point. So whatever comes after what a controller saw is still to be
//! followed when its wait is registered, and no cause is lost between the two. What nodes say is
//! taken by the same rule: what is new is taken together with the copy the question is asked from.
//!
//! All it keeps in memory can be lost: it starts by asking about every object.

use crate::paths::{Changed, Declared, lead, walk};
use crate::room::{Moved, Room};
use crate::store::Stored;
use crate::told::{Heardsay, News, Told};
use crate::turns::{Ask, Turns};
use crate::view::{Shared, World, invoke};
use crate::{Answer, Controller, Decision, LeftOut, Look, Now, Refused, Suppose, Until, Watched, id_text};
use ng_admission::Admission;
use ng_decide::instances::{EndHolder, end_is_settled};
use ng_kinds::{CONTROLLER, Clock, Runs};
use ng_model::{Change, Gen, Id, Index};
use ng_nodeproto::v1::{End, ExecId, Report, SessionNo};
use ng_storeapi::Store;
use serde_json::Value as Json;
use std::collections::{BTreeMap, BTreeSet};
use std::io::Read;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::Duration;
use tokio::sync::{Notify, watch};

/// The code of a decision refused because something it was made from has changed.
pub const STALE: &str = "D0101";
/// How long after a failure an object is asked about again, on the running clock. A change of what
/// the controller reads asks sooner.
const AGAIN: i64 = 5_000;
/// How often in a row a decision may be refused as stale and be made again at once.
const STALE_IN_A_ROW: u32 = 3;

/// The counts of one controller since the control plane started.
#[derive(Clone, Copy, Default)]
struct Counts {
    asked: u64,
    written: u64,
    refused: u64,
    waiting: u64,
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
    /// The objects it waits for something about, now.
    pub waiting: u64,
}

/// What a controller says for an object. Nothing of it is written.
#[derive(Debug)]
pub struct Asked {
    pub controller: String,
    pub built: bool,
    /// Err: why there is no answer.
    pub answer: Result<Answer, String>,
}

struct Inner {
    store: Stored,
    admission: Admission,
    /// In the order they are asked about one object.
    controllers: Vec<Box<dyn Controller>>,
    told: Mutex<Told>,
    counts: Mutex<BTreeMap<String, Counts>>,
    /// Why the last question failed, by the object and the controller's place.
    failed: Mutex<BTreeMap<Ask, String>>,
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
    /// that holds controllers hands its own. Refused: one that the store does not declare, one
    /// given twice, and one whose declaration this release cannot follow.
    pub async fn new<S: Store>(store: Arc<Watched<S>>, admission: Admission, mut controllers: Vec<Box<dyn Controller>>) -> Result<Control, String> {
        let store = Stored::new(store);
        let order = store
            .read(|look| {
                for (n, c) in controllers.iter().enumerate() {
                    let name = c.name();
                    if controllers.iter().take(n).any(|other| other.name() == name) {
                        return Err(format!("the controller {name} was given twice"));
                    }
                    look.declaration(name)?.ok_or_else(|| format!("the store does not declare the controller {name}"))?.followed()?;
                }
                Ok(look.declarations()?.iter().map(|d| d.of.name.clone()).collect::<Vec<_>>())
            })
            .await?;
        controllers.sort_by_key(|c| order.iter().position(|name| name == c.name()));
        Ok(Control(Arc::new(Inner {
            store,
            admission,
            controllers,
            told: Mutex::default(),
            counts: Mutex::default(),
            failed: Mutex::default(),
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
        let Decision { reason, reads, rows } = d;
        let d = ng_admission::Decision { controller: controller.to_owned(), declared, tenant, target, reason, read_at, reads, rows };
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

    // ---- What a crate that checks an outside system tells. ----

    /// What a check of an outside system said about an object. It reaches the controllers that
    /// declare the system and act on the object, and asks them again when it is news.
    pub fn checked(&self, system: &'static str, object: Id, said: Json) {
        if self.told().checked(system, object, said) {
            self.0.wake.notify_one();
        }
    }

    // ---- What a person asks. ----

    /// Every controller the store declares, in the order they are asked, and how many items are
    /// left out of nodes' sets now.
    pub async fn standing(&self) -> Result<(Gen, Index, Vec<Standing>, u64), String> {
        let (generation, at, declared) = self.read(|look| Ok((look.generation, look.point, look.declarations()?))).await?;
        let counts = locked(&self.0.counts).clone();
        let one = |d: &Arc<Declared>| {
            let Counts { asked, written, refused, waiting } = counts.get(&d.of.name).copied().unwrap_or_default();
            Standing { name: d.of.name.clone(), runs: d.of.runs, built: self.built(d), asked, written, refused, waiting }
        };
        let left_out = self.told().left_out.values().map(|items| items.len() as u64).sum();
        Ok((generation, at, declared.iter().map(one).collect(), left_out))
    }

    /// The runtime's controllers are given to it. One that runs in a node's session is the
    /// session's own code, and none that runs on a time of its own is in this release.
    fn built(&self, d: &Declared) -> bool {
        match d.of.runs {
            Runs::Runtime => self.0.controllers.iter().any(|c| c.name() == d.of.name),
            Runs::Session => true,
            Runs::Timed => false,
        }
    }

    /// What every controller that acts on an object says of it now, or would if something were so.
    /// Nothing is written. The identities in an answer are the same for every such question.
    pub async fn asked(&self, object: Id, suppose: Option<Suppose>) -> Result<Vec<Asked>, String> {
        let now = self.now();
        let mut says = self.told().says.clone();
        if let Some(s) = suppose {
            says.suppose(s, now.wall, now.running);
        }
        let mut seed = object;
        seed.0[14] ^= 0xff;
        self.read(|look| {
            let Some(row) = look.get(object)? else { return Ok(Vec::new()) };
            // No declaration names a tenant's own kind, but by naming all.
            let kind = look.kind_named(row.kind)?.unwrap_or_default();
            let room = Room::read(look)?;
            let world = World { says: &says, room: &room, now };
            let mut out = Vec::new();
            for d in look.declarations()?.iter().filter(|d| d.of.acts_on_kind(&kind, row.class)) {
                let place = self.0.controllers.iter().position(|c| c.name() == d.of.name);
                let failed = place.and_then(|controller| locked(&self.0.failed).get(&Ask { object, controller }).cloned());
                let answer = match (place, failed) {
                    (None, _) => Err("declared, not built".to_owned()),
                    // What failed is told until it is asked again and does not.
                    (Some(_), Some(why)) if suppose.is_none() => Err(why),
                    (Some(n), _) => invoke(look, &*self.0.controllers[n], d, &row, &world, &mut Shared::default(), seed),
                };
                out.push(Asked { controller: d.of.name.clone(), built: place.is_some(), answer });
            }
            Ok(out)
        })
        .await
    }

    // ---- The runtime. ----

    /// Runs the controllers for as long as the process lives.
    pub async fn run(self) {
        let mut run = Run::new(self);
        loop {
            let pause = match run.step().await {
                Ok(Next::Now) => continue,
                Ok(Next::At(pause)) => pause,
                Err(e) => {
                    eprintln!("ngd: the controllers: {e}");
                    // What was not followed is still to be.
                    tokio::time::sleep(Duration::from_secs(1)).await;
                    continue;
                }
            };
            let sleep = async {
                match pause {
                    Some(d) => tokio::time::sleep(d).await,
                    None => std::future::pending().await,
                }
            };
            tokio::select! {
                // The other end is dropped with the store, when the process ends.
                Ok(()) = run.applied.changed() => run.applied.mark_changed(),
                () = run.control.0.wake.notified() => {}
                () = sleep => {}
            }
        }
    }
}

/// When the next step is due.
enum Next {
    Now,
    /// When something comes, or after this long.
    At(Option<Duration>),
}

/// A wait, with the lane its object is in.
struct Waiting {
    lane: Id,
    until: Vec<Until>,
}

/// A question that was asked, on its way to be written or kept.
struct Question {
    lane: Id,
    ask: Ask,
    tenant: Id,
    declared: u64,
    read_at: Index,
    answer: Result<Answer, String>,
}

/// The runtime's memory. All of it can be lost.
struct Run {
    control: Control,
    applied: watch::Receiver<Index>,
    /// Something may have been applied that was not followed.
    unread: bool,
    /// The index the changes were followed up to. None: every object is to be asked about.
    after: Option<Index>,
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
    shared: Shared,
    todo: Turns,
    waits: BTreeMap<Ask, Waiting>,
    /// How often in a row a question's decision was refused as stale.
    stale: BTreeMap<Ask, u32>,
}

impl Run {
    fn new(control: Control) -> Run {
        Run {
            applied: control.applied(),
            control,
            unread: true,
            after: None,
            news: News::default(),
            changed: BTreeSet::new(),
            parted: Vec::new(),
            was: Vec::new(),
            declared: Vec::new(),
            room: Room::default(),
            shared: Shared::default(),
            todo: Turns::default(),
            waits: BTreeMap::new(),
            stale: BTreeMap::new(),
        }
    }

    /// Follows what is new and asks one question. A step that fails loses nothing: what it did not
    /// follow is followed by the next.
    async fn step(&mut self) -> Result<Next, String> {
        let control = self.control.clone();
        if self.applied.has_changed().unwrap_or(false) {
            self.applied.borrow_and_update();
            self.unread = true;
        }
        let says = {
            let mut t = control.told();
            self.news.add(std::mem::take(&mut t.news));
            t.says.clone()
        };
        let now = control.now();
        self.wake(|run, until| match until {
            Until::Time { at, clock: Clock::Running } => *at <= now.running,
            Until::Time { at, clock: Clock::Wall } => *at <= now.wall,
            Until::Node(node) => run.news.nodes.contains(node),
            Until::Applied { node, at } => run.news.applied.get(node).is_some_and(|to| to >= at),
            Until::Row(_) | Until::Room { .. } => false,
        });
        self.news.applied.clear();
        if !self.behind() {
            return Ok(Next::At(self.due(now)));
        }
        self.earlier().await;
        let question = control
            .read(|look| {
                self.follow(look, &says)?;
                Ok(self.question(look, &says))
            })
            .await?;
        if let Some(q) = question {
            self.answered(q).await;
        }
        Ok(Next::Now)
    }

    /// Whether anything is still to be followed or asked, with all that a step that failed left.
    fn behind(&self) -> bool {
        // What was applied has ended its waits by now, and nothing else follows it.
        let News { instances, nodes, checks, applied: _ } = &self.news;
        let news = !(instances.is_empty() && nodes.is_empty() && checks.is_empty());
        let rows = !(self.parted.is_empty() && self.was.is_empty() && self.changed.is_empty());
        self.unread || self.after.is_none() || news || rows || !self.todo.is_empty()
    }

    /// How long until the first time that ends a wait. The wall clock may be set forward, so a wait
    /// on it is looked at each minute.
    fn due(&self, now: Now) -> Option<Duration> {
        const LOOK: i64 = 60_000;
        let left = |until: &Until| match until {
            Until::Time { at, clock: Clock::Running } => Some(at - now.running),
            Until::Time { at, clock: Clock::Wall } => Some((at - now.wall).min(LOOK)),
            Until::Node(_) | Until::Applied { .. } | Until::Row(_) | Until::Room { .. } => None,
        };
        let first = self.waits.values().flat_map(|w| &w.until).filter_map(left).min();
        first.map(|ms| Duration::from_millis(u64::try_from(ms).unwrap_or(0).max(1)))
    }

    /// Ends the waits that something ends, and asks again.
    fn wake(&mut self, ends: impl Fn(&Run, &Until) -> bool) {
        let over: Vec<Ask> = self.waits.iter().filter(|(_, w)| w.until.iter().any(|u| ends(self, u))).map(|(ask, _)| *ask).collect();
        for ask in over {
            if let Some(w) = self.unwait(ask) {
                self.todo.add(w.lane, ask);
            }
        }
    }

    fn unwait(&mut self, ask: Ask) -> Option<Waiting> {
        let was = self.waits.remove(&ask);
        if was.is_some() {
            self.control.count(self.control.0.controllers[ask.controller].name(), |c| c.waiting -= 1);
        }
        was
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
        self.unread = false;
        self.before(look)?;
        self.said(look, says)
    }

    /// Asks about every object, as at the start.
    fn everything(&mut self, look: &Look<'_>, says: &Heardsay) -> Result<(), String> {
        let mut declared = Vec::new();
        for c in &self.control.0.controllers {
            declared.push(look.declaration(c.name())?.ok_or_else(|| format!("there is no controller {}", c.name()))?);
        }
        let room = Room::read(look)?;
        let mut asks = Vec::new();
        for (controller, d) in declared.iter().enumerate() {
            for kind in &d.of.acts_on {
                asks.extend(look.everywhere(kind)?.iter().map(|row| (row.id, row.tenant, controller)));
            }
            // A deleted object is in no list. What is left of it is about it.
            for kind in &d.of.writes {
                asks.extend(look.everywhere(kind)?.iter().filter_map(|row| Some((row.target?, row.tenant, controller))));
            }
        }
        let asks = asks.into_iter().map(|(object, tenant, controller)| Ok((look.lane(tenant)?, Ask { object, controller }))).collect::<Result<Vec<_>, String>>()?;
        (self.declared, self.room, self.shared) = (declared, room, Shared::default());
        (self.parted, self.was) = (Vec::new(), Vec::new());
        self.changed.extend(says.nodes.values().filter_map(|n| n.heard.as_ref()).flat_map(|h| h.ends.iter().map(|e| e.instance)));
        self.wake(|_, _| true);
        asks.into_iter().for_each(|(lane, ask)| self.todo.add(lane, ask));
        self.after = Some(look.point);
        Ok(())
    }

    /// Follows one part of the changes. Everything is read first, so that a read that fails leaves
    /// nothing half done. False: a declaration is among them, so every object is to be asked about
    /// by the new one.
    fn part(&mut self, look: &Look<'_>, changes: &[Change]) -> Result<bool, String> {
        let rows = Changed::of(look, changes)?;
        if rows.iter().any(|c| c.kind.as_deref() == Some(CONTROLLER)) {
            return Ok(false);
        }
        let mut asks = BTreeSet::new();
        let mut moved = Vec::new();
        for c in &rows {
            if let Some(kind) = &c.kind {
                moved.extend(Moved::of(look, &c.row, kind)?);
            }
            // A path that follows what the row referred to before is walked once that is read.
            self.led(look, c, |read| !read.is_of_targets(), &BTreeSet::new(), &mut asks)?;
        }
        self.shared.changed(&rows.iter().filter_map(|c| c.kind.as_deref()).collect());
        let ids: BTreeSet<Id> = rows.iter().map(|c| c.row.id).collect();
        let more = self.room.apply(moved);
        self.wake(|_, until| match until {
            Until::Row(id) => ids.contains(id),
            Until::Room { need } => more.iter().any(|(was, now)| reaches(*now, *need) && !reaches(*was, *need)),
            Until::Time { .. } | Until::Node(_) | Until::Applied { .. } => false,
        });
        asks.into_iter().for_each(|(lane, ask)| self.todo.add(lane, ask));
        let retired: BTreeSet<Id> = rows.iter().filter(|c| c.retired).map(|c| c.row.id).collect();
        self.control.told().retired(&retired);
        self.changed.extend(ids);
        let by_targets = |c: &Changed| self.declared.iter().flat_map(|d| &d.reads).any(|r| r.is_of_targets() && r.is_of(c.kind.as_deref(), c.row.class));
        self.parted.extend(rows.into_iter().filter(by_targets));
        Ok(true)
    }

    /// Follows the paths that lead to what a changed row refers to, or did.
    fn before(&mut self, look: &Look<'_>) -> Result<(), String> {
        let mut asks = BTreeSet::new();
        for (c, was) in &self.was {
            self.led(look, c, crate::paths::Read::is_of_targets, was, &mut asks)?;
        }
        self.was.clear();
        asks.into_iter().for_each(|(lane, ask)| self.todo.add(lane, ask));
        Ok(())
    }

    /// The questions a changed row leads to, by the reads that are of this sort.
    fn led(&self, look: &Look<'_>, c: &Changed, of: impl Fn(&crate::paths::Read) -> bool, was: &BTreeSet<Id>, asks: &mut BTreeSet<(Id, Ask)>) -> Result<(), String> {
        for (controller, d) in self.declared.iter().enumerate() {
            for read in d.reads.iter().filter(|r| r.is_of(c.kind.as_deref(), c.row.class) && of(r)) {
                if read.is_of_all() && read.sees(c) {
                    for kind in &d.of.acts_on {
                        self.ask(look, controller, look.everywhere(kind)?.iter().map(|row| row.id), asks)?;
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
            let kind = look.kind_named(row.kind)?;
            if kind.is_some_and(|kind| self.declared[controller].of.acts_on_kind(&kind, row.class)) {
                asks.insert((look.lane(row.tenant)?, Ask { object, controller }));
            }
        }
        Ok(())
    }

    /// Follows what nodes and outside systems said. A change of what is said of an instance leads
    /// where a change of its row does; and when a node is heard, or no longer is, that is a change
    /// for every instance it has.
    fn said(&mut self, look: &Look<'_>, says: &Heardsay) -> Result<(), String> {
        let mut asks = BTreeSet::new();
        let mut instances = self.news.instances.clone();
        for node in &self.news.nodes {
            instances.extend(look.referrers(*node, "instance", Some("node"))?.iter().map(|row| row.id));
        }
        for id in &instances {
            let Some(row) = look.get(*id)? else { continue };
            let kind = look.kind_named(row.kind)?;
            for (controller, d) in self.declared.iter().enumerate().filter(|(_, d)| d.observes_instances()) {
                for read in d.reads.iter().filter(|r| r.kind == "instance" && r.is_of(kind.as_deref(), row.class)) {
                    self.ask(look, controller, walk(look, read, &row)?, &mut asks)?;
                }
            }
        }
        for (system, object) in &self.news.checks {
            for (controller, _) in self.declared.iter().enumerate().filter(|(_, d)| d.checks(system)) {
                self.ask(look, controller, [*object], &mut asks)?;
            }
        }
        let settled = settled(look, says, &(&instances | &self.changed))?;

        asks.into_iter().for_each(|(lane, ask)| self.todo.add(lane, ask));
        self.news = News::default();
        self.changed.clear();
        if !settled.is_empty() {
            self.control.told().settled(&settled);
            self.control.0.stored.send_replace(());
        }
        Ok(())
    }

    // ---- One question. ----

    /// Asks a controller about one object. Whatever fails is that question's failure.
    fn question(&mut self, look: &Look<'_>, says: &Heardsay) -> Option<Question> {
        let (lane, ask) = self.todo.next()?;
        let c = &*self.control.0.controllers[ask.controller];
        let d = Arc::clone(&self.declared[ask.controller]);
        let world = World { says, room: &self.room, now: self.control.now() };
        let (tenant, answer) = match look.get(ask.object) {
            Ok(Some(row)) => (row.tenant, self.control.fresh().and_then(|seed| invoke(look, c, &d, &row, &world, &mut self.shared, seed))),
            Ok(None) => (look.root, Ok(Answer::Nothing { why: "the object is gone".into() })),
            Err(e) => (look.root, Err(e)),
        };
        self.control.count(c.name(), |c| c.asked += 1);
        Some(Question { lane, ask, tenant, declared: d.rev, read_at: look.point, answer })
    }

    /// Writes what was answered, or keeps what it waits for.
    async fn answered(&mut self, Question { lane, ask, tenant, declared, read_at, answer }: Question) {
        let control = self.control.clone();
        let name = control.0.controllers[ask.controller].name();
        self.unwait(ask);
        let stale = self.stale.remove(&ask).unwrap_or(0);
        let failed = match answer {
            Ok(Answer::Nothing { why: _ }) => None,
            Ok(Answer::Wait { until, why: _ }) => {
                self.wait(lane, ask, until);
                None
            }
            Ok(Answer::Write(d)) => {
                let reason = d.reason.clone();
                match control.write(name, declared, (tenant, Some(ask.object)), read_at, d).await {
                    // Its rows lead back to the object, so it is asked about again.
                    Ok(at) => {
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
            }
            Some(why) => {
                // Said once, for as long as it fails the same way.
                if told.get(&ask) != Some(&why) {
                    eprintln!("ngd: {name} for {}: {why}", id_text(ask.object));
                    told.insert(ask, why);
                }
                drop(told);
                self.wait(lane, ask, vec![Until::Time { at: control.now().running + AGAIN, clock: Clock::Running }]);
            }
        }
    }

    fn wait(&mut self, lane: Id, ask: Ask, until: Vec<Until>) {
        self.waits.insert(ask, Waiting { lane, until });
        self.control.count(self.control.0.controllers[ask.controller].name(), |c| c.waiting += 1);
    }
}

fn reaches(free: i64, need: u64) -> bool {
    u64::try_from(free).is_ok_and(|free| free >= need)
}

/// The ends told of these instances that the store holds by now, or never will.
fn settled(look: &Look<'_>, says: &Heardsay, instances: &BTreeSet<Id>) -> Result<Vec<(Id, ExecId)>, String> {
    let mut out = Vec::new();
    for (from, h) in says.nodes.iter().filter_map(|(id, n)| Some((*id, n.heard.as_ref()?))) {
        for end in h.ends.iter().filter(|e| instances.contains(&e.instance)) {
            let row = look.object(end.instance)?.filter(|r| r.live() && r.kind == "instance");
            let node = row.as_ref().map(|r| look.named("node", r.text("node"))).transpose()?.flatten();
            let holder = row.as_ref().map(|r| EndHolder {
                on_this_node: node.is_some_and(|n| n.id == from),
                placed: r.text("state") == "placed",
                generation: r.int("generation"),
                last_end: r.value("last_end")["execution"].as_str(),
            });
            if end_is_settled(holder, i64::try_from(end.generation).unwrap_or(i64::MAX), &id_text(end.id.0)) {
                out.push((from, end.id));
            }
        }
    }
    Ok(out)
}
