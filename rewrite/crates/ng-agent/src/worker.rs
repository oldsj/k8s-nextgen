//! One instance on this node: a thread that makes what runs what the set asks for. It alone starts
//! and stops the instance's executions, so no two starts of one generation can cross.
//!
//! **A new generation.** Its image and its files are fetched while the generation before goes on.
//! Then the two run beside each other until the new one answers, where they can: both are services
//! with a port, neither has a volume, which one instance alone may write, and the node has the
//! memory for both now. Otherwise the one before stops first. One that never answers takes nothing
//! from the one that does. The new one takes the address once it answers: what comes after that is its,
//! and a connection that is open stays with the one before, which is asked to end [`LAST_WORDS`] later
//! and has its grace from then on.
//!
//! **What ends** is started again as another generation, which the control plane decides. A node
//! with no session for 30 s does it itself: the same generation, as a new execution, after the wait
//! the control plane would have made (ADR 0033).
//!
//! **Before one stops for the next**, all is judged that can be: the image, the files, the secrets and
//! the volumes are here and can be put in place. A start that is sure to fail takes nothing down.
//!
//! **What cannot be given back.** Something of an execution may stay after it: a mount that is in use,
//! a process the kernel cannot end. The execution keeps its user range and its volumes, and nothing of
//! its instance starts, until a later try has removed all of it. The node's other instances go on,
//! but for one that waits for such a volume.

use crate::identity::fresh;
use crate::images::{Ask, Hold, Ready};
use crate::node::{Node, Now, Stores, number};
use crate::runtimes;
use crate::secrets::owned;
use crate::wake::Waker;
use ng_model::{Hash, Id};
use ng_nodeproto::bounded::{Bytes, UpTo};
use ng_nodeproto::v1::{Answers, At, End, ExecId, Exit, Fault, Image, Instance, Lifecycle, MountAt, PortState, Reason, Room, SecretField, User};
use ng_sandbox::{Cpu, EndRecord, Execution, Found, Limits, Mount, UserRange};
use rustix::event::PollFlags;
use rustix::process::{Pid, PidfdFlags, pidfd_open};
use std::collections::BTreeMap;
use std::num::{NonZeroU16, NonZeroU32};
use std::os::fd::{AsFd, OwnedFd};
use std::path::PathBuf;
use std::sync::Arc;
use std::sync::mpsc::{Receiver, Sender, TryRecvError, channel};
use std::thread::JoinHandle;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

/// How long a port has to accept a connection.
const ANSWER_WITHIN: Duration = Duration::from_secs(1);
/// Between two looks at the ports: from the first, doubling to the second, until all answer; then
/// the third.
const LOOK_FIRST: Duration = Duration::from_millis(10);
const LOOK_AT_LEAST: Duration = Duration::from_millis(500);
const LOOK_WHEN_READY: Duration = Duration::from_secs(5);
/// From when another execution takes the address until the one before is asked to end: a request that
/// it has just been given is answered, whatever its application does with the signal.
const LAST_WORDS: Duration = Duration::from_secs(1);
/// Between two tries of a start that failed: doubling from the first to the second.
const AGAIN_FIRST: Duration = Duration::from_secs(1);
const AGAIN_LAST: Duration = Duration::from_secs(60);
/// The longest between two tries to give back what an execution has left.
const LEFT_LAST: Duration = Duration::from_secs(10);
/// Between two tries to ask one to end that is only being started.
const ASK_EACH: Duration = Duration::from_millis(20);
/// The waits after ends in a row, and how long one must have been ready to begin a new row: those of
/// `ng_decide::instances`, which decides while there is a session. The agent does not link it.
const BACKOFF_FIRST: Duration = Duration::from_secs(5);
const BACKOFF_LAST: Duration = Duration::from_secs(300);
const RESET_AFTER: Duration = Duration::from_secs(600);
/// One that ran for this long at least and is then lost with its machine is no failure. The control
/// plane has the same figure.
const SETTLE: Duration = Duration::from_secs(10);

const PROCESSES: u32 = 1024;
const WEIGHT: NonZeroU32 = NonZeroU32::new(100).expect("not zero");
/// Of an instance's declared memory, the part a folder in memory may have.
const FOLDER_PART: u64 = 4;
/// The memory that stays free on the node when a second execution of an instance starts beside the
/// first.
const MEMORY_FREE: u64 = 128 << 20;
/// The ends of one instance that a node keeps until they are stored.
const ENDS_KEPT: usize = 20;

/// What the link's thread tells a worker.
pub enum Order {
    /// The instance as the set has it now, or that the set has it no longer.
    Want(Option<Arc<Instance>>),
    /// This execution's record may go (`record_may_go`).
    Forget(ExecId),
    /// This execution is to end for its machine's sake (`renew.rs`).
    Renew(ExecId),
}

pub struct Handle {
    orders: Sender<Order>,
    waker: Waker,
    thread: JoinHandle<()>,
}

impl Handle {
    pub fn tell(&self, order: Order) {
        // A worker ends only when this handle is gone.
        let _ = self.orders.send(order);
        self.waker.wake();
    }

    /// Has it look again at what holds for the whole node: whether there is a session.
    pub fn wake(&self) {
        self.waker.wake();
    }

    /// Ends a worker that has nothing left to do.
    pub fn end(self) {
        let Handle { orders, waker, thread } = self;
        drop(orders);
        waker.wake();
        let _ = thread.join();
    }
}

/// An execution that runs.
struct Running {
    id: ExecId,
    /// The instance as last told, at the generation this one was started for.
    asked: Arc<Instance>,
    image: Option<Hash>,
    /// Never read: that it is there keeps the image.
    _hold: Option<Hold>,
    stop_signal: u8,
    /// Readable once its supervisor has ended. None: it has.
    supervisor: Option<OwnedFd>,
    number: NonZeroU16,
    /// Whether what is sent to the instance comes to it.
    receives: bool,
    /// When another took that over.
    given_way: Option<Instant>,
    /// Whether the last look found every port answering.
    ready: bool,
    was_ready: bool,
    /// Whether the report names the ports that are silent.
    named: bool,
    look_at: Instant,
    pause: Duration,
    ending: Option<Ending>,
}

/// Whether a new execution may run beside the ones there are.
enum Beside {
    Now,
    /// Once one that is ending has ended.
    Later,
    /// The one before has to stop first.
    Never,
}

/// It is to end.
struct Ending {
    /// When its signal is due, and its grace begins.
    since: Instant,
    /// Its signal has been sent.
    asked: bool,
}

/// An execution that has ended and has a record.
struct Over {
    id: ExecId,
    generation: u64,
    exit: Exit,
    ended_at_ms: i64,
    /// It was ready for so long that the ends before it count no more.
    lasted: bool,
    /// It had run for a while when it was lost with its machine, which says nothing against it.
    no_failure: bool,
}

/// An execution that is over, or has to be, and of which something is still on the machine.
struct Left {
    id: ExecId,
    /// It ran, and its end is not told yet. None: it did not start, or cannot be read.
    ran: Option<Running>,
    /// When to try again, and the wait after that.
    at: Instant,
    pause: Duration,
}

/// Something that an execution needs and that may still be on its way.
enum Need<T> {
    Waiting(Receiver<Result<T, Fault>>),
    Here(T),
}

impl<T> Need<T> {
    /// Whether it is here now.
    fn is_here(&mut self) -> Result<bool, Fault> {
        if let Need::Waiting(answer) = self {
            match answer.try_recv() {
                Ok(got) => *self = Need::Here(got?),
                Err(TryRecvError::Empty) => return Ok(false),
                Err(TryRecvError::Disconnected) => return Err(Fault::internal("nobody fetches it any more")),
            }
        }
        Ok(true)
    }

    fn here(self) -> Result<T, Fault> {
        match self {
            Need::Here(t) => Ok(t),
            Need::Waiting(_) => Err(Fault::internal("it is not here yet")),
        }
    }
}

/// An execution that is about to run.
struct Coming {
    id: ExecId,
    asked: Arc<Instance>,
    image: Need<Ready>,
    /// The declared files, in their order.
    files: Vec<Need<PathBuf>>,
    /// Its volumes, asked for once the others are here, so that they were looked at just before.
    volumes: Option<Need<()>>,
    /// Its secrets, once all is here and it was judged that it can be put in place. None: not yet.
    whole: Option<(Vec<Mount>, Vec<SecretField>)>,
    /// The wait before the next try, if this one fails.
    pause: Duration,
}

impl Coming {
    /// Looks whether all of it is here now, and whether it can be put in place then.
    fn look(&mut self, node: &Node, stores: &Stores, waker: &Waker) -> Result<(), Fault> {
        let mut here = self.image.is_here()?;
        for f in &mut self.files {
            here &= f.is_here()?;
        }
        if !here || self.whole.is_some() || !self.volumes.get_or_insert_with(|| Need::Waiting(stores.volumes.ask(&self.asked, waker))).is_here()? {
            return Ok(());
        }
        let Need::Here(image) = &self.image else { return Ok(()) };
        let user = user(&self.asked, image);
        let secrets = stores.secrets.of(&self.asked, user)?;
        ng_sandbox::possible(user, &secrets.0, &secrets.1)?;
        let volumes: Vec<Mount> = self.asked.mounts.iter().map(|m| volume(m, PathBuf::new())).collect();
        ng_sandbox::possible(user, &volumes, &[])?;
        node.knows_ranges()?;
        self.whole = Some(secrets);
        Ok(())
    }
}

/// The user an instance starts as.
fn user(w: &Instance, image: &Ready) -> User {
    w.user.unwrap_or(image.built.config.user)
}

fn volume(at: &MountAt, from: PathBuf) -> Mount {
    Mount::Volume { from, to: at.path.clone(), read_only: false }
}

enum Next {
    Nothing,
    Coming(Box<Coming>),
    /// A start failed before the application ran, and is tried again.
    Failed { id: ExecId, generation: u64, at: Instant, pause: Duration },
}

/// When a generation may be started.
enum May {
    Now,
    At(Instant),
    /// Not before something else happens, which wakes the worker.
    NotYet,
}

struct Worker {
    instance: Id,
    node: Arc<Node>,
    stores: Arc<Stores>,
    waker: Waker,
    /// None: not told yet, since the agent has started and had no set.
    want: Option<Option<Arc<Instance>>>,
    /// What the newest execution here was started for, unless the set had let it go: what the node
    /// goes by until it is told.
    recorded: Option<Arc<Instance>>,
    /// At most two, the older generation first.
    running: Vec<Running>,
    next: Next,
    /// While there is one, nothing starts.
    left: Vec<Left>,
    /// Every execution of this instance that has a record and has ended, oldest first.
    over: Vec<Over>,
    /// The manifest of the newest generation here. One whose image is a tag is started again from the
    /// same, whatever the tag has come to mean.
    image: Option<(u64, Hash, Hold)>,
}

/// Starts the worker of an instance, with what was found on the machine of it: also what was set aside,
/// with its generation and why.
pub fn start(
    instance: Id,
    node: Arc<Node>,
    stores: Arc<Stores>,
    found: Vec<Found>,
    aside: Vec<(ExecId, u64, String)>,
) -> Result<Handle, String> {
    let (orders, inbox) = channel();
    let waker = Waker::new()?;
    if !found.is_empty() || !aside.is_empty() {
        node.will_look(instance);
    }
    let mut w = Worker {
        instance,
        node,
        stores,
        waker: waker.clone(),
        want: None,
        recorded: None,
        running: Vec::new(),
        next: Next::Nothing,
        left: Vec::new(),
        over: Vec::new(),
        image: None,
    };
    let run = move || {
        for (id, generation, why) in aside {
            w.node.show(id, instance, generation, None, Now::Failed(Fault::internal(&why)));
            w.left.push(Left { id, ran: None, at: Instant::now() + AGAIN_FIRST, pause: AGAIN_FIRST });
        }
        w.take_back(found);
        w.run(&inbox);
    };
    let thread = std::thread::Builder::new().name("instance".to_owned()).stack_size(256 << 10).spawn(run).map_err(|e| format!("a thread: {e}"))?;
    Ok(Handle { orders, waker, thread })
}

fn watch(supervisor: u32) -> Option<OwnedFd> {
    pidfd_open(Pid::from_raw(supervisor.cast_signed())?, PidfdFlags::empty()).ok()
}

/// Of the executions of one instance that run, the one that gets what is sent to it: the newest that
/// was ready, or the oldest. The newer one of two was ready before it was given that.
pub fn receiver(found: &[Found]) -> Option<ExecId> {
    let mut live: Vec<&Found> = found.iter().filter(|f| f.running.is_some()).collect();
    live.sort_by_key(|f| (f.asked.generation, f.id));
    live.iter().rev().find(|f| f.was_ready).or(live.first()).map(|f| f.id)
}

/// The generation of an instance that this node goes by until it is told: that of its newest
/// execution, unless the set had let it go.
pub fn recorded(found: &[Found]) -> Option<&Instance> {
    let newest = found.iter().max_by_key(|f| (f.asked.generation, f.id))?;
    (!newest.let_go).then_some(&newest.asked)
}

/// The earliest of the times given.
fn sooner(at: &mut Option<Instant>, than: Instant) {
    *at = Some(at.map_or(than, |a| a.min(than)));
}

impl Worker {
    fn say(&self, what: &str) {
        eprintln!("ng-agent: instance {}: {what}", self.instance.0.iter().map(|b| format!("{b:02x}")).collect::<String>());
    }

    /// Goes on from what the machine has of this instance: what runs is watched as if this agent had
    /// started it, and what ended while no agent was there is told.
    fn take_back(&mut self, mut found: Vec<Found>) {
        let receiver = receiver(&found);
        self.recorded = recorded(&found).cloned().map(Arc::new);
        // The generation goes before the identity, whose time is the machine's clock, which may have
        // been set back.
        found.sort_by_key(|f| (f.asked.generation, f.id));
        for f in found {
            let runs = if f.running.is_some() { "running" } else { "ended" };
            self.say(&format!("generation {} is here, {runs}", f.asked.generation));
            self.node.runs_in(f.id, &f.runtime);
            let hold = f.image.map(|m| self.stores.images.hold(m));
            if let (Some(manifest), Some(hold)) = (f.image, &hold) {
                self.image = Some((f.asked.generation, manifest, Arc::clone(hold)));
            }
            let r = Running {
                id: f.id,
                supervisor: f.running.as_ref().and_then(|s| watch(s.supervisor)),
                asked: Arc::new(f.asked),
                image: f.image,
                _hold: hold,
                stop_signal: f.stop_signal,
                number: number(f.range),
                receives: receiver == Some(f.id),
                given_way: None,
                ready: false,
                was_ready: f.was_ready,
                named: false,
                look_at: Instant::now(),
                pause: LOOK_FIRST,
                // The agent before this one was stopping it.
                ending: f.let_go.then(|| Ending { since: Instant::now(), asked: false }),
            };
            if r.supervisor.is_none() {
                self.has_ended(r);
                continue;
            }
            if let Err(e) = ng_sandbox::note_kept(r.id, &self.node.dirs) {
                self.say(&format!("{e:?}"));
            }
            // No agent of ours leaves two of one generation. The older one goes.
            while let Some(n) = self.running.iter().position(|o| o.asked.generation == r.asked.generation) {
                self.kill(n);
            }
            self.node.follows(r.id, String::new());
            let now = if r.ending.is_some() { Now::Stopping } else { Now::NotReady(Vec::new()) };
            self.node.show(r.id, self.instance, r.asked.generation, r.image, now);
            self.running.push(r);
        }
        // The first look is made before the node reports, so that an agent that starts again never
        // says of a page that answers that it does not.
        for n in 0..self.running.len() {
            if self.running[n].ending.is_none() {
                self.look(n);
            }
        }
        self.node.looked(self.instance);
    }

    fn run(&mut self, inbox: &Receiver<Order>) {
        loop {
            loop {
                match inbox.try_recv() {
                    Ok(Order::Want(w)) => self.want = Some(w),
                    Ok(Order::Forget(id)) => {
                        self.forget(id);
                    }
                    Ok(Order::Renew(id)) => self.renew(id),
                    Err(TryRecvError::Empty) => break,
                    Err(TryRecvError::Disconnected) => return,
                }
            }
            let until = self.step();
            let watched: Vec<_> = self.running.iter().filter_map(|r| Some((r.id, r.supervisor.as_ref()?))).collect();
            let others: Vec<_> = watched.iter().map(|(_, s)| (*s as &dyn AsFd, PollFlags::IN)).collect();
            match self.waker.wait(&others, until) {
                Ok(flags) => {
                    let over: Vec<ExecId> = watched.iter().zip(flags).filter(|(_, f)| !f.is_empty()).map(|((id, _), _)| *id).collect();
                    for id in over {
                        if let Some(n) = self.running.iter().position(|r| r.id == id) {
                            let r = self.running.remove(n);
                            self.has_ended(r);
                        }
                    }
                }
                Err(e) => {
                    self.say(&e);
                    std::thread::sleep(AGAIN_FIRST);
                }
            }
        }
    }

    /// One step toward what is wanted. When to take the next, if nothing wakes the worker first.
    fn step(&mut self) -> Option<Instant> {
        let mut next = None;
        // One that ended before it could be watched.
        while let Some(n) = self.running.iter().position(|r| r.supervisor.is_none()) {
            let r = self.running.remove(n);
            self.has_ended(r);
        }
        let told = self.want.is_some();
        let want = self.want.clone().unwrap_or_else(|| self.recorded.clone());
        if let (true, Some(w)) = (told, &want) {
            for r in &mut self.running {
                // The grace is the instance's as it is declared now, whatever the generation. The drain
                // of a shutdown finds it in the record, with nobody to ask.
                if r.asked.stop_grace_ms != w.stop_grace_ms {
                    if let Err(e) = ng_sandbox::note_grace(r.id, w.stop_grace_ms, &self.node.dirs) {
                        eprintln!("ng-agent: {e:?}");
                    }
                    Arc::make_mut(&mut r.asked).stop_grace_ms = w.stop_grace_ms;
                }
                if r.asked.generation == w.generation {
                    r.asked = Arc::clone(w);
                }
            }
        }

        self.give_back(&mut next);
        if self.left.is_empty() {
            self.prepare(want.as_ref(), told, &mut next);
        }

        let whole = self.left.is_empty() && matches!(&self.next, Next::Coming(c) if c.whole.is_some());
        let answers = |g: u64| self.running.iter().any(|r| r.asked.generation == g && r.ready && r.receives);
        let gives_way = match &want {
            None => told,
            Some(w) => answers(w.generation) || (whole && matches!(self.beside(w), Beside::Never)),
        };
        for n in 0..self.running.len() {
            let r = &self.running[n];
            // One that never came to receive is of no use to anyone once another is wanted.
            let of_use = r.receives && !gives_way || want.is_none() && !told;
            if !of_use && r.ending.is_none() && want.as_ref().is_none_or(|w| w.generation != r.asked.generation) {
                self.let_go(n);
            }
        }

        let grace = want.as_ref().map(|w| w.stop_grace_ms);
        for id in self.running.iter().map(|r| r.id).collect::<Vec<_>>() {
            let Some(n) = self.running.iter().position(|r| r.id == id) else { continue };
            if self.running[n].ending.is_some() {
                self.press(n, grace, &mut next);
                continue;
            }
            if self.running[n].look_at <= Instant::now() {
                let was = self.running[n].ready;
                self.look(n);
                if self.running[n].ready != was {
                    // The one before may go now.
                    sooner(&mut next, Instant::now());
                }
            }
            sooner(&mut next, self.running[n].look_at);
        }
        next
    }

    // ---- What is to run. ----

    /// Brings the wanted generation one step nearer to running.
    fn prepare(&mut self, want: Option<&Arc<Instance>>, told: bool, next: &mut Option<Instant>) {
        let of = match &self.next {
            Next::Nothing => None,
            Next::Coming(c) => Some((c.id, c.asked.generation)),
            Next::Failed { id, generation, .. } => Some((*id, *generation)),
        };
        if let Some((id, generation)) = of
            && want.is_none_or(|w| w.generation != generation)
        {
            self.node.unshow(id);
            self.next = Next::Nothing;
        }
        let Some(w) = want else { return };
        match &self.next {
            Next::Coming(_) => {
                self.go_on(w);
                if let Next::Failed { at, .. } = &self.next {
                    sooner(next, *at);
                }
            }
            Next::Failed { at, .. } if *at > Instant::now() => sooner(next, *at),
            Next::Failed { .. } | Next::Nothing => {
                if self.running.iter().all(|r| r.asked.generation != w.generation) {
                    match self.may_start(w, told) {
                        May::Now => {
                            self.begin(w);
                            sooner(next, Instant::now());
                        }
                        May::At(at) => sooner(next, at),
                        May::NotYet => {}
                    }
                }
            }
        }
    }

    /// Whether this generation may be started now. One that has ended here is started again only by a
    /// node on its own, and never a job that did its work.
    fn may_start(&self, w: &Instance, told: bool) -> May {
        let ends: Vec<&Over> = self.over.iter().rev().filter(|o| o.generation == w.generation).collect();
        let on_its_own = self.node.on_its_own();
        let Some(last) = ends.first() else {
            return match on_its_own {
                _ if told => May::Now,
                Some(at) if at <= Instant::now() => May::Now,
                Some(at) => May::At(at),
                None => May::NotYet,
            };
        };
        let Some(at) = on_its_own else { return May::NotYet };
        if w.lifecycle == Lifecycle::Job && last.exit == Exit::Code(0) {
            return May::NotYet;
        }
        let since_lasted = ends.iter().position(|o| o.lasted).map_or(ends.len(), |n| n + 1);
        let failures = ends[..since_lasted].iter().filter(|o| !o.no_failure).count();
        let no_wait = last.no_failure || failures == 1 && last.exit == Exit::Lost;
        let wait = if no_wait { Duration::ZERO } else { spread(backoff(failures), self.instance) };
        let since = Duration::from_millis(u64::try_from(now_ms().saturating_sub(last.ended_at_ms)).unwrap_or(0));
        let at = at.max(Instant::now() + wait.saturating_sub(since));
        if at <= Instant::now() { May::Now } else { May::At(at) }
    }

    /// Begins a new execution of the instance: asks for all it needs.
    fn begin(&mut self, w: &Arc<Instance>) {
        let (failed, pause) = match self.next {
            Next::Failed { id, pause, .. } => (Some(id), (pause * 2).min(AGAIN_LAST)),
            Next::Nothing | Next::Coming(_) => (None, AGAIN_FIRST),
        };
        let id = match fresh() {
            Ok(id) => ExecId(id),
            Err(e) => {
                self.say(&e);
                std::thread::sleep(AGAIN_FIRST);
                return;
            }
        };
        if !self.node.starts(id, self.instance, w.generation, failed) {
            // The set has gone on, and what it says of this instance is on its way here.
            self.want = None;
            return;
        }
        let mut image = w.image.clone();
        if let Some((generation, manifest, _)) = &self.image
            && *generation == w.generation
        {
            let Image::Oci { at, .. } = &mut image;
            if matches!(at, At::Tag(_)) {
                *at = At::Digest(*manifest);
            }
        }
        let ask = Ask { image, private: w.private, login: w.login.clone() };
        let image = Need::Waiting(self.stores.images.get(&ask, |l| self.stores.secrets.login(l), &self.waker));
        let files = w.files.iter().map(|f| Need::Waiting(self.stores.bulk.file(f, &self.waker))).collect();
        self.next = Next::Coming(Box::new(Coming { id, asked: Arc::clone(w), image, files, volumes: None, whole: None, pause }));
    }

    /// Runs what is about to, once it has all it needs and the one before is out of its way.
    fn go_on(&mut self, w: &Arc<Instance>) {
        let Next::Coming(c) = &mut self.next else { return };
        if let Err(fault) = c.look(&self.node, &self.stores, &self.waker) {
            let (id, pause) = (c.id, c.pause);
            self.failed(id, w.generation, pause, fault);
        } else if c.whole.is_some()
            && matches!(self.beside(w), Beside::Now)
            && let Next::Coming(mut c) = std::mem::replace(&mut self.next, Next::Nothing)
        {
            c.asked = Arc::clone(w);
            self.launch(*c);
        }
    }

    fn failed(&mut self, id: ExecId, generation: u64, pause: Duration, fault: Fault) {
        let detail = fault.detail.as_ref().map(ToString::to_string).unwrap_or_default();
        self.say(&format!("generation {generation} did not start: {:?} {detail}", fault.reason));
        self.node.show(id, self.instance, generation, None, Now::Failed(fault));
        self.next = Next::Failed { id, generation, at: Instant::now() + pause, pause };
    }

    /// Whether an execution of this generation may run beside what runs.
    fn beside(&self, w: &Instance) -> Beside {
        let can = |i: &Instance| i.lifecycle == Lifecycle::Service && !i.ports.is_empty() && i.mounts.is_empty();
        let (ending, stays): (Vec<_>, Vec<_>) = self.running.iter().partition(|r| r.ending.is_some());
        if self.running.is_empty() || can(w) && self.running.iter().all(|r| can(&r.asked)) && memory_available() >= w.limit.saturating_add(MEMORY_FREE) {
            return Beside::Now;
        }
        // What is ending gives back its memory, and leaves what the two may not have at once.
        if ending.is_empty() || !stays.is_empty() && !(can(w) && stays.iter().all(|r| can(&r.asked))) { Beside::Never } else { Beside::Later }
    }

    fn launch(&mut self, c: Coming) {
        let (id, w, pause) = (c.id, Arc::clone(&c.asked), c.pause);
        if !self.node.launches(id, self.instance, w.generation) {
            self.node.unshow(id);
            self.want = None;
            return;
        }
        self.keep_newest_ends();
        let since = Instant::now();
        match self.run_it(c) {
            Ok(running) => {
                self.say(&format!("generation {} started in {} ms", w.generation, since.elapsed().as_millis()));
                self.node.show(id, self.instance, w.generation, running.image, Now::NotReady(Vec::new()));
                self.running.push(running);
                self.recorded = Some(w);
            }
            Err(fault) => {
                self.failed(id, w.generation, pause, fault);
                self.discard(id, AGAIN_FIRST);
            }
        }
    }

    fn run_it(&mut self, c: Coming) -> Result<Running, Fault> {
        let (id, w) = (c.id, c.asked);
        let image = c.image.here()?;
        let files = c.files.into_iter().map(Need::here).collect::<Result<Vec<_>, _>>()?;
        let user = user(&w, &image);
        let secrets = c.whole.ok_or_else(|| Fault::internal("it is not here yet"))?;
        let receives = self.running.is_empty();
        let range = self.node.take_range(id)?;
        let netns = self.node.attach(id, &w, range, receives)?;
        let volumes = self.stores.volumes.take(id, &w, user)?;
        let (hosts, resolver) = self.node.names_for(self.instance);
        let (manifest, stop_signal) = (image.built.manifest, image.built.config.stop_signal);
        let e = execution(id, &w, &image, user, files, secrets, &volumes, range, netns, (hosts.clone(), resolver))?;
        let mut started = ng_sandbox::start(&e, &self.node.dirs, &self.node.lock);
        if let Err(Fault { reason: Reason::NoRoom { of: Room::Disk, need, .. }, .. }) = &started
            && self.stores.images.make_room(*need).is_ok_and(|(_, removed)| removed)
        {
            started = ng_sandbox::start(&e, &self.node.dirs, &self.node.lock);
        }
        let started = started?;
        self.node.runs_in(id, &self.node.dirs.runtime);
        self.node.follows(id, hosts);
        let hold = self.stores.images.hold(manifest);
        self.image = Some((w.generation, manifest, Arc::clone(&hold)));
        Ok(Running {
            id,
            asked: w,
            image: Some(manifest),
            _hold: Some(hold),
            stop_signal,
            supervisor: watch(started.supervisor),
            number: number(range),
            receives,
            given_way: None,
            ready: false,
            was_ready: false,
            named: false,
            look_at: Instant::now(),
            pause: LOOK_FIRST,
            ending: None,
        })
    }

    // ---- What runs. ----

    /// Looks whether every declared port answers, and says so when that changed. Each execution is
    /// asked over its own link, and one that does not receive yet does once it answers there. A port that
    /// is relayed is asked where the relay asks it, on IPv4.
    fn look(&mut self, n: usize) {
        let r = &mut self.running[n];
        let on_ipv4 = |port| ng_nodenet::answers_ipv4(r.number, port, ANSWER_WITHIN);
        let silent: Vec<PortState> = r.asked.ports.iter().filter_map(|p| {
            let answers = if p.ipv4 { self.node.has_relay() && on_ipv4(p.port) } else { ng_nodenet::answers(r.id, r.asked.address, p.port, ANSWER_WITHIN) };
            let instead = if !answers && !p.ipv4 && on_ipv4(p.port) { Answers::OnlyIpv4 } else { Answers::Nowhere };
            (!answers).then_some(PortState { port: p.port, answers: instead })
        }).collect();
        let mut ready = silent.is_empty();
        if ready && !r.was_ready {
            // Written down before it receives: an agent that starts again gives it that by this.
            r.was_ready = true;
            if let Err(e) = ng_sandbox::note_ready(r.id, &self.node.dirs) {
                eprintln!("ng-agent: {e:?}");
            }
        }
        if ready && !r.receives {
            match self.node.receive(r.id, self.instance) {
                Ok(()) => {
                    let id = r.id;
                    for r in &mut self.running {
                        if r.receives && r.id != id {
                            r.given_way = Some(Instant::now());
                        }
                        r.receives = r.id == id;
                    }
                }
                Err(e) => {
                    eprintln!("ng-agent: {e:?}");
                    ready = false;
                }
            }
        }
        let r = &mut self.running[n];
        if ready != r.ready {
            r.pause = LOOK_FIRST;
        }
        // An application that has just started is given a moment before its ports are named.
        let slow = !ready && !r.named && r.pause == LOOK_AT_LEAST;
        if ready != r.ready || slow {
            let now = if ready { Now::Ready(Instant::now()) } else { Now::NotReady(silent) };
            self.node.show(r.id, self.instance, r.asked.generation, r.image, now);
            r.named = !ready;
        }
        r.ready = ready;
        r.look_at = Instant::now() + if ready { LOOK_WHEN_READY } else { r.pause };
        r.pause = (r.pause * 2).min(LOOK_AT_LEAST);
    }

    /// The set asks for this one no longer: it is to end.
    fn let_go(&mut self, n: usize) {
        let r = &mut self.running[n];
        let now = Instant::now();
        r.ending = Some(Ending { since: r.given_way.map_or(now, |at| now.max(at + LAST_WORDS)), asked: false });
        if self.recorded.as_ref().is_some_and(|i| i.generation == r.asked.generation) {
            self.recorded = None;
        }
        // Before it is asked: an agent that starts later with no control plane goes by this.
        if let Err(e) = ng_sandbox::note_let_go(r.id, &self.node.dirs) {
            eprintln!("ng-agent: {e:?}");
        }
        self.node.show(r.id, self.instance, r.asked.generation, r.image, Now::Stopping);
    }

    /// Its end is to be told as its machine's, and not as its application's. That it is still asked for
    /// stays so.
    fn renew(&mut self, id: ExecId) {
        let Some(r) = self.running.iter_mut().find(|r| r.id == id && r.ending.is_none()) else { return };
        if let Err(e) = ng_sandbox::note_drained(id, &self.node.dirs) {
            // It would count against the application.
            eprintln!("ng-agent: {e:?}");
            return;
        }
        r.ending = Some(Ending { since: Instant::now(), asked: false });
        self.node.show(id, self.instance, r.asked.generation, r.image, Now::Stopping);
    }

    /// Asks one that is to end to do so, and ends it when its grace has passed: the grace as it is
    /// declared now, which may have changed since it was asked.
    fn press(&mut self, n: usize, grace: Option<u32>, next: &mut Option<Instant>) {
        let r = &mut self.running[n];
        let Some(ending) = &mut r.ending else { return };
        if ending.since > Instant::now() {
            sooner(next, ending.since);
            return;
        }
        let end = ending.since + Duration::from_millis(grace.unwrap_or(r.asked.stop_grace_ms).into());
        if end <= Instant::now() {
            self.kill(n);
            sooner(next, Instant::now());
            return;
        }
        sooner(next, end);
        if !ending.asked {
            ending.asked = ng_sandbox::ask(r.id, r.stop_signal, &self.node.dirs);
            if !ending.asked {
                sooner(next, Instant::now() + ASK_EACH);
            }
        }
    }

    /// Ends one now, and takes its end.
    fn kill(&mut self, n: usize) {
        let r = self.running.remove(n);
        while let Err(e) = ng_sandbox::kill(r.id, &self.node.dirs) {
            // Nothing else may start while this may still run.
            self.say(&format!("does not stop: {e:?}"));
            std::thread::sleep(AGAIN_FIRST);
        }
        self.has_ended(r);
    }

    // ---- What has ended. ----

    /// Keeps an execution of which something is left, for another try after this time.
    fn leave(&mut self, id: ExecId, ran: Option<Running>, pause: Duration) {
        self.stores.volumes.is_left(id);
        self.left.push(Left { id, ran, at: Instant::now() + pause, pause });
    }

    /// Tries again to give back what executions that are over have left.
    fn give_back(&mut self, next: &mut Option<Instant>) {
        for l in std::mem::take(&mut self.left) {
            let pause = (l.pause * 2).min(LEFT_LAST);
            match l.ran {
                ran if l.at > Instant::now() => self.left.push(Left { ran, ..l }),
                Some(r) => self.take_end(r, pause),
                None => self.discard(l.id, pause),
            }
        }
        for l in &self.left {
            sooner(next, l.at);
        }
    }

    /// Removes one that did not start or cannot be read, and gives back its network, its volumes and its
    /// range. What was to be a start stays on the board as the failure it is, until the next one. Its network goes
    /// first, as in [`Worker::take_end`], and each is tried whether or not the other can be given back.
    fn discard(&mut self, id: ExecId, pause: Duration) {
        let apart = self.node.detach(id);
        let gone = ng_sandbox::discard(id, &self.node.dirs).and_then(|()| self.stores.volumes.release(id)).and(apart);
        if let Err(e) = gone {
            self.say(&format!("something of an execution that is over is left: {e:?}"));
            self.leave(id, None, pause);
            return;
        }
        self.node.free_range(id);
        if !matches!(&self.next, Next::Failed { id: of, .. } if *of == id) {
            self.node.unshow(id);
        }
    }

    /// Its supervisor has gone.
    fn has_ended(&mut self, r: Running) {
        self.take_end(r, AGAIN_FIRST);
    }

    /// Takes the end of an execution whose supervisor has gone, and gives back its network, its volumes
    /// and its range. The network goes first: the end may not be to be had for a while, and nothing is open to
    /// the execution meanwhile, nor does anything reach it.
    fn take_end(&mut self, r: Running, pause: Duration) {
        while let Err(e) = self.node.detach(r.id) {
            self.say(&format!("its network was not removed: {e:?}"));
            std::thread::sleep(AGAIN_FIRST);
        }
        // What is left alone gets what is sent to the instance, ready or not.
        if let [left] = self.running.as_mut_slice()
            && !left.receives
        {
            match self.node.receive(left.id, self.instance) {
                Ok(()) => left.receives = true,
                Err(e) => eprintln!("ng-agent: {e:?}"),
            }
        }
        let end = loop {
            match ng_sandbox::ended(r.id, &self.node.dirs) {
                // Its process is over, and the lock goes with it.
                Ok(None) => std::thread::sleep(Duration::from_millis(5)),
                Ok(Some(end)) => break self.stores.volumes.release(r.id).map(|()| end),
                Err(fault) if matches!(fault.reason, Reason::Tool { .. }) => {
                    self.say(&format!("generation {} never started: {fault:?}", r.asked.generation));
                    if let Some(supervisor) = &r.supervisor {
                        ng_sandbox::reap(supervisor);
                    }
                    // It has no record any more, but may have its volumes.
                    return self.discard(r.id, pause);
                }
                Err(fault) => break Err(fault),
            }
        };
        let mut end = match end {
            Ok(end) => end,
            Err(fault) => {
                self.say(&format!("its end cannot be taken: {fault:?}"));
                if pause == AGAIN_FIRST {
                    self.node.show(r.id, self.instance, r.asked.generation, r.image, Now::Stopping);
                }
                return self.leave(r.id, Some(r), pause);
            }
        };
        if let Some(supervisor) = &r.supervisor {
            ng_sandbox::reap(supervisor);
        }
        self.node.free_range(r.id);
        let generation = r.asked.generation;
        let drained = if end.drained { ", for its machine's sake" } else { "" };
        self.say(&format!("generation {generation} ended: {:?} after {} ms{drained}", end.exit, end.ran.as_millis()));
        if end.drained {
            end.exit = Exit::Lost;
        }
        let lasted = r.was_ready && end.ran >= RESET_AFTER;
        let no_failure = end.exit == Exit::Lost && end.ran >= SETTLE;
        self.over.push(Over { id: r.id, generation, exit: end.exit, ended_at_ms: end.ended_at_ms, lasted, no_failure });
        self.node.has_ended(told(&r, end));
        self.node.show(r.id, self.instance, generation, r.image, Now::Ended);
        runtimes::sweep(&self.node.dirs);
    }

    /// Keeps the newest ends of the instance. The one after those that go says how many went.
    fn keep_newest_ends(&mut self) {
        while self.over.len() >= ENDS_KEPT {
            let dirs = &self.node.dirs;
            let oldest = self.over[0].id;
            let before = ng_sandbox::ended(oldest, dirs).ok().flatten().map_or(0, |e| e.not_kept) + 1;
            if let Some(next) = self.over.get(1).map(|o| o.id) {
                let already = ng_sandbox::ended(next, dirs).ok().flatten().map_or(0, |e| e.not_kept);
                let noted = ng_sandbox::note_not_kept(next, before + already, dirs);
                self.node.not_kept(next, before + already);
                if let Err(e) = noted {
                    self.say(&format!("{e:?}"));
                }
            }
            if !self.forget(oldest) {
                return;
            }
        }
    }

    fn forget(&mut self, id: ExecId) -> bool {
        let Some(n) = self.over.iter().position(|o| o.id == id) else { return true };
        if let Err(e) = ng_sandbox::forget(id, self.instance, self.over[n].generation, &self.node.dirs) {
            self.say(&format!("a record was not removed: {e:?}"));
            return false;
        }
        self.over.remove(n);
        self.node.unshow(id);
        true
    }
}

fn now_ms() -> i64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map_or(0, |d| i64::try_from(d.as_millis()).unwrap_or(i64::MAX))
}

/// The wait after so many ends in a row.
fn backoff(failures: usize) -> Duration {
    let doubled = u32::try_from(failures - 1).ok().and_then(|n| 2u32.checked_pow(n)).and_then(|n| BACKOFF_FIRST.checked_mul(n));
    doubled.map_or(BACKOFF_LAST, |d| d.min(BACKOFF_LAST))
}

/// A wait made up to a quarter longer, by the instance's identity.
fn spread(wait: Duration, instance: Id) -> Duration {
    let part = u16::from_be_bytes([instance.0[14], instance.0[15]]);
    wait + wait * u32::from(part) / (4 * u32::from(u16::MAX))
}

/// The memory a new program could have on the node now.
fn memory_available() -> u64 {
    let text = std::fs::read_to_string("/proc/meminfo").unwrap_or_default();
    let kib = text.lines().find_map(|l| l.strip_prefix("MemAvailable:")?.trim().strip_suffix("kB")?.trim().parse::<u64>().ok());
    kib.unwrap_or(0) << 10
}

fn told(r: &Running, end: EndRecord) -> End {
    End {
        id: r.id,
        instance: r.asked.id,
        generation: r.asked.generation,
        exit: end.exit,
        ended_at_ms: end.ended_at_ms,
        ran_ms: u64::try_from(end.ran.as_millis()).unwrap_or(u64::MAX),
        was_ready: r.was_ready,
        out_of_memory: end.out_of_memory,
        process_limit: end.process_limit,
        memory_peak: end.memory_peak,
        last_output: Bytes::new(end.last_output).unwrap_or_else(|| Bytes::new(Vec::new()).expect("none is within the limit")),
        not_kept: end.not_kept,
    }
}

/// What the instance asks for and what its image says, as one start.
#[expect(clippy::too_many_arguments, reason = "each is one part of a start, and it is called once")]
fn execution(
    id: ExecId,
    w: &Instance,
    image: &Ready,
    user: User,
    files: Vec<PathBuf>,
    (secrets, secret_env): (Vec<Mount>, Vec<SecretField>),
    volumes: &BTreeMap<Id, PathBuf>,
    range: UserRange,
    netns: PathBuf,
    (hosts, resolver): (String, String),
) -> Result<Execution, Fault> {
    let config = &image.built.config;
    let root = User { uid: UpTo::new(0).expect("0 is a user"), gid: UpTo::new(0).expect("0 is a group") };
    let folder = |to: &str, owner, mode| Mount::Memory { to: to.to_owned(), most: w.memory / FOLDER_PART, owner, mode };
    let mut mounts: Vec<Mount> = w.scratch.iter().map(|to| folder(to, user, 0o755)).collect();
    if config.tmp_is_empty && w.scratch.iter().all(|to| to != "/tmp") {
        mounts.push(folder("/tmp", root, 0o1777));
    }
    let files = w.files.iter().zip(files);
    mounts.extend(files.map(|(f, from)| Mount::File { from, to: f.path.clone(), owner: owned(f.owner, user), mode: f.mode.get() }));
    mounts.extend(secrets);
    for m in &w.mounts {
        mounts.push(volume(m, volumes.get(&m.volume).cloned().ok_or_else(|| Fault::internal("a volume of it is not mounted"))?));
    }
    // What is put inside another comes after it.
    mounts.sort_by(|a, b| a.to().cmp(b.to()));
    // The image's own variables, less those the instance sets.
    let set = |name: &str| w.env.iter().any(|v| v.name == name) || secret_env.iter().any(|v| v.name == name);
    let own = config.env.iter().filter(|v| !set(&v.name)).cloned();
    let env = own.chain(w.env.iter().cloned()).collect();
    Ok(Execution {
        id,
        asked: w.clone(),
        image: image.file.clone(),
        manifest: Some(image.built.manifest),
        argv: if w.command.is_empty() { config.command.clone() } else { w.command.clone() },
        env,
        secret_env,
        folder: config.folder.clone(),
        user,
        // The image's groups are those of the image's user.
        groups: if w.user.is_none() { config.groups.clone() } else { Vec::new() },
        stop_signal: config.stop_signal,
        range,
        limits: Limits { memory: w.limit, processes: PROCESSES, cpu: Cpu { weight: WEIGHT, most: None }, overlay: w.root_bytes },
        mounts,
        hosts,
        // The resolver answers everyone, and at once: to one that declares no name, none exists.
        resolver,
        netns,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The waits are the control plane's own, so that a node on its own is neither more eager nor
    /// slower.
    #[test]
    fn the_waits_double_to_the_last() {
        let waits: Vec<u64> = (1..=9).map(|n| backoff(n).as_secs()).collect();
        assert_eq!(waits, [5, 10, 20, 40, 80, 160, 300, 300, 300]);
        assert_eq!(backoff(1000), BACKOFF_LAST);
        let spread = |n, a, b| spread(backoff(n), Id([1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, a, b])).as_millis();
        assert_eq!([spread(1, 0, 0), spread(1, 0x80, 0), spread(7, 0x12, 0x34), spread(7, 0xff, 0xff)], [5_000, 5_625, 305_333, 375_000]);
    }
}
