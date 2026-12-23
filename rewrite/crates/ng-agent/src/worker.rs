//! One instance on this node: a thread that makes what runs what the set asks for. It alone starts
//! and stops the instance's executions, one after another, so no two starts of an instance can
//! cross.

use crate::identity::fresh;
use crate::node::{Node, Now};
use crate::wake::Waker;
use ng_model::Id;
use ng_nodeproto::bounded::{Bytes, UpTo};
use ng_nodeproto::local::Built;
use ng_nodeproto::v1::{Answers, At, End, ExecId, Fault, Image, Instance, PortState, Reason, User};
use ng_sandbox::{Cpu, EndRecord, Execution, Found, Limits, Mount, UserRange};
use rustix::event::PollFlags;
use rustix::process::{Pid, PidfdFlags, pidfd_open};
use std::fs;
use std::net::{SocketAddr, TcpStream};
use std::num::{NonZeroU16, NonZeroU32};
use std::os::fd::{AsFd, OwnedFd};
use std::path::PathBuf;
use std::sync::Arc;
use std::sync::mpsc::{Receiver, Sender, TryRecvError, channel};
use std::thread::JoinHandle;
use std::time::{Duration, Instant};

/// How long a port has to accept a connection.
const ANSWER_WITHIN: Duration = Duration::from_secs(1);
/// Between two looks at the ports: from the first, doubling to the second, until all answer; then
/// the third.
const LOOK_FIRST: Duration = Duration::from_millis(10);
const LOOK_AT_LEAST: Duration = Duration::from_millis(500);
const LOOK_WHEN_READY: Duration = Duration::from_secs(5);
/// Between two tries of a start that failed: doubling from the first to the second.
const AGAIN_FIRST: Duration = Duration::from_secs(1);
const AGAIN_LAST: Duration = Duration::from_secs(60);

const PROCESSES: u32 = 1024;
const WEIGHT: NonZeroU32 = NonZeroU32::new(100).expect("not zero");
/// Of an instance's memory, the part a folder in memory may have.
const FOLDER_PART: u64 = 4;
/// The ends of one instance that a node keeps until they are stored.
const ENDS_KEPT: usize = 20;

/// What the link's thread tells a worker.
pub enum Order {
    /// The instance as the set has it now, or that the set has it no longer.
    Want(Option<Arc<Instance>>),
    /// This execution's record may go (`record_may_go`).
    Forget(ExecId),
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

    /// Ends a worker that has nothing left to do.
    pub fn end(self) {
        let Handle { orders, waker, thread } = self;
        drop(orders);
        waker.wake();
        let _ = thread.join();
    }
}

/// The execution that runs.
struct Running {
    id: ExecId,
    asked: Arc<Instance>,
    /// Readable once its supervisor has ended. None: it has.
    supervisor: Option<OwnedFd>,
    /// Whether the last look found every port answering.
    ready: bool,
    was_ready: bool,
    /// Whether the report names the ports that are silent.
    named: bool,
    look_at: Instant,
    pause: Duration,
}

enum State {
    /// Nothing runs, and nothing was tried.
    Idle,
    Running(Box<Running>),
    /// Its generation has ended here. It is not started again: the control plane decides that, by
    /// asking for the next.
    Ended { generation: u64 },
    /// A start failed before the application ran, and is tried again.
    Failed { id: ExecId, generation: u64, at: Instant, pause: Duration },
}

struct Worker {
    instance: Id,
    node: Arc<Node>,
    waker: Waker,
    /// None: not told yet, since the agent has started and had no set.
    want: Option<Option<Arc<Instance>>>,
    state: State,
    /// Every execution of this instance that has a record and has ended, oldest first.
    ended: Vec<ExecId>,
}

/// Starts the worker of an instance, with what was found on the machine of it.
pub fn start(instance: Id, node: Arc<Node>, found: Vec<Found>) -> Result<Handle, String> {
    let (orders, inbox) = channel();
    let waker = Waker::new()?;
    if !found.is_empty() {
        node.will_look(instance);
    }
    let mut w = Worker { instance, node, waker: waker.clone(), want: None, state: State::Idle, ended: Vec::new() };
    let run = move || {
        w.take_back(found);
        w.run(&inbox);
    };
    let thread = std::thread::Builder::new().name("instance".to_owned()).stack_size(256 << 10).spawn(run).map_err(|e| format!("a thread: {e}"))?;
    Ok(Handle { orders, waker, thread })
}

fn watch(supervisor: u32) -> Option<OwnedFd> {
    pidfd_open(Pid::from_raw(supervisor.cast_signed())?, PidfdFlags::empty()).ok()
}

impl Worker {
    fn say(&self, what: &str) {
        eprintln!("ng-agent: instance {}: {what}", self.instance.0.iter().map(|b| format!("{b:02x}")).collect::<String>());
    }

    /// Goes on from what the machine has of this instance: what runs is watched as if this agent had
    /// started it, and what ended while no agent was there is told.
    fn take_back(&mut self, found: Vec<Found>) {
        let taken = found.into_iter().map(|f| {
            let running = Running {
                id: f.id,
                supervisor: f.running.as_ref().and_then(|s| watch(s.supervisor)),
                asked: Arc::new(f.asked),
                ready: false,
                was_ready: f.was_ready,
                named: false,
                look_at: Instant::now(),
                pause: LOOK_FIRST,
            };
            (running, f.image)
        });
        let mut taken: Vec<_> = taken.collect();
        // What runs comes last, so that no record of an ended one takes its place. The generation
        // goes before the identity, whose time is the machine's clock, which may have been set back.
        taken.sort_by_key(|(r, _)| (r.supervisor.is_some(), r.asked.generation, r.id));
        for (r, image) in taken {
            self.say(&format!("generation {} is here, {}", r.asked.generation, if r.supervisor.is_some() { "running" } else { "ended" }));
            if let State::Running(older) = std::mem::replace(&mut self.state, State::Idle) {
                // No agent of ours leaves two running. The older one goes.
                self.finish(*older, Duration::ZERO);
            }
            if r.supervisor.is_some() {
                self.node.show(r.id, self.instance, r.asked.generation, image, Now::NotReady(Vec::new()));
                self.state = State::Running(Box::new(r));
            } else {
                self.has_ended(&r);
            }
        }
        // The first look is made before the node reports, so that an agent that starts again never
        // says of a page that answers that it does not.
        if let State::Running(_) = self.state {
            self.look();
        }
        self.node.looked(self.instance);
    }

    fn run(&mut self, inbox: &Receiver<Order>) {
        loop {
            loop {
                match inbox.try_recv() {
                    Ok(Order::Want(w)) => self.want = Some(w),
                    Ok(Order::Forget(id)) => self.forget(id),
                    Err(TryRecvError::Empty) => break,
                    Err(TryRecvError::Disconnected) => return,
                }
            }
            let until = self.step();
            let waited = match &self.state {
                State::Running(r) => {
                    let process = r.supervisor.as_ref().map(|p| (p as &dyn AsFd, PollFlags::IN));
                    self.waker.wait(process, until)
                }
                State::Idle | State::Ended { .. } | State::Failed { .. } => self.waker.wait(None, until),
            };
            match waited {
                Ok(flags) if !flags.is_empty() => {
                    if let State::Running(r) = std::mem::replace(&mut self.state, State::Idle) {
                        self.has_ended(&r);
                    }
                }
                Ok(_) => {}
                Err(e) => {
                    self.say(&e);
                    std::thread::sleep(AGAIN_FIRST);
                }
            }
        }
    }

    /// One step toward what is wanted. When to take the next, if nothing wakes the worker first.
    fn step(&mut self) -> Option<Instant> {
        let want = self.want.clone();
        let same = |generation: u64| match &want {
            None => true,
            Some(None) => false,
            Some(Some(w)) => w.generation == generation,
        };
        match &mut self.state {
            State::Running(r) if r.supervisor.is_none() => {
                // It ended before it could be watched.
                if let State::Running(r) = std::mem::replace(&mut self.state, State::Idle) {
                    self.has_ended(&r);
                }
                Some(Instant::now())
            }
            State::Running(r) if same(r.asked.generation) => {
                if r.look_at <= Instant::now() {
                    self.look();
                }
                match &self.state {
                    State::Running(r) => return Some(r.look_at),
                    State::Idle | State::Ended { .. } | State::Failed { .. } => {}
                }
                None
            }
            State::Running(_) => {
                if let State::Running(r) = std::mem::replace(&mut self.state, State::Idle) {
                    let grace = Duration::from_millis(r.asked.stop_grace_ms.into());
                    self.finish(*r, grace);
                }
                Some(Instant::now())
            }
            State::Ended { generation } if same(*generation) => None,
            State::Failed { generation, at, .. } if same(*generation) && *at > Instant::now() => Some(*at),
            State::Ended { .. } | State::Idle | State::Failed { .. } => match want {
                Some(Some(w)) => {
                    self.begin(&w);
                    Some(Instant::now())
                }
                Some(None) | None => {
                    if let State::Failed { id, .. } = self.state {
                        self.node.unshow(id);
                    }
                    self.state = State::Idle;
                    None
                }
            },
        }
    }

    /// Starts a new execution of the instance.
    fn begin(&mut self, w: &Arc<Instance>) {
        let (failed, pause) = match self.state {
            State::Failed { id, generation, pause, .. } if generation == w.generation => (Some(id), (pause * 2).min(AGAIN_LAST)),
            State::Failed { id, .. } => (Some(id), AGAIN_FIRST),
            State::Idle | State::Running(_) | State::Ended { .. } => (None, AGAIN_FIRST),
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
        self.state = State::Idle;
        self.make_room();
        let since = Instant::now();
        match self.launch(id, w) {
            Ok((running, image)) => {
                self.say(&format!("generation {} started in {} ms", w.generation, since.elapsed().as_millis()));
                self.node.show(id, self.instance, w.generation, image, Now::NotReady(Vec::new()));
                self.state = State::Running(Box::new(running));
            }
            Err(fault) => {
                let detail = fault.detail.as_ref().map(ToString::to_string).unwrap_or_default();
                self.say(&format!("generation {} did not start: {:?} {detail}", w.generation, fault.reason));
                if let Err(e) = self.node.detach(id) {
                    self.say(&format!("its network was not removed: {e:?}"));
                }
                self.node.show(id, self.instance, w.generation, None, Now::Failed(fault));
                self.state = State::Failed { id, generation: w.generation, at: Instant::now() + pause, pause };
            }
        }
    }

    fn launch(&self, id: ExecId, w: &Arc<Instance>) -> Result<(Running, Option<ng_model::Hash>), Fault> {
        let built = image(&self.node, &w.image)?;
        let manifest = Some(built.1.manifest);
        let range = self.node.take_range(id)?;
        let started = self
            .node
            .attach(id, self.instance, w.address)
            .and_then(|netns| ng_sandbox::start(&execution(id, w, built, range, netns), &self.node.dirs));
        match started {
            Ok(s) => Ok((
                Running {
                    id,
                    asked: Arc::clone(w),
                    supervisor: watch(s.supervisor),
                    ready: false,
                    was_ready: false,
                    named: false,
                    look_at: Instant::now(),
                    pause: LOOK_FIRST,
                },
                manifest,
            )),
            Err(fault) => {
                self.node.free_range(id);
                Err(fault)
            }
        }
    }

    /// Looks whether every declared port answers, and says so when that changed.
    fn look(&mut self) {
        let State::Running(r) = &mut self.state else { return };
        let answers = |port: NonZeroU16| TcpStream::connect_timeout(&SocketAddr::new(r.asked.address.into(), port.get()), ANSWER_WITHIN).is_ok();
        let silent: Vec<PortState> =
            r.asked.ports.iter().map(|p| p.port).filter(|p| !answers(*p)).map(|port| PortState { port, answers: Answers::Nowhere }).collect();
        let ready = silent.is_empty();
        if ready != r.ready {
            r.pause = LOOK_FIRST;
        }
        if ready && !r.was_ready {
            r.was_ready = true;
            if let Err(e) = ng_sandbox::note_ready(r.id, &self.node.dirs) {
                eprintln!("ng-agent: {e:?}");
            }
        }
        // An application that has just started is given a moment before its ports are named.
        let slow = !ready && !r.named && r.pause == LOOK_AT_LEAST;
        if ready != r.ready || slow {
            let now = if ready { Now::Ready(Instant::now()) } else { Now::NotReady(silent) };
            self.node.show(r.id, self.instance, r.asked.generation, manifest(&r.asked.image), now);
            r.named = !ready;
        }
        r.ready = ready;
        r.look_at = Instant::now() + if ready { LOOK_WHEN_READY } else { r.pause };
        r.pause = (r.pause * 2).min(LOOK_AT_LEAST);
    }

    /// Stops an execution and takes its end.
    fn finish(&mut self, r: Running, grace: Duration) {
        self.node.show(r.id, self.instance, r.asked.generation, manifest(&r.asked.image), Now::Stopping);
        while let Err(e) = ng_sandbox::stop(r.id, grace, &self.node.dirs) {
            // Nothing else may start while this may still run.
            self.say(&format!("does not stop: {e:?}"));
            std::thread::sleep(AGAIN_FIRST);
        }
        self.has_ended(&r);
    }

    /// Takes the end of an execution whose supervisor has gone, and gives back its network and its
    /// range.
    fn has_ended(&mut self, r: &Running) {
        let end = loop {
            match ng_sandbox::ended(r.id, &self.node.dirs) {
                Ok(Some(end)) => break Some(end),
                // Its process is over, and the lock goes with it.
                Ok(None) => std::thread::sleep(Duration::from_millis(5)),
                Err(fault) if matches!(fault.reason, Reason::Tool { .. }) => {
                    self.say(&format!("generation {} never started: {fault:?}", r.asked.generation));
                    break None;
                }
                Err(fault) => {
                    self.say(&format!("its end cannot be taken: {fault:?}"));
                    std::thread::sleep(AGAIN_FIRST);
                }
            }
        };
        while let Err(e) = self.node.detach(r.id) {
            self.say(&format!("its network was not removed: {e:?}"));
            std::thread::sleep(AGAIN_FIRST);
        }
        self.node.free_range(r.id);
        let generation = r.asked.generation;
        let Some(end) = end else {
            self.node.unshow(r.id);
            self.state = State::Idle;
            return;
        };
        self.say(&format!("generation {generation} ended: {:?} after {} ms", end.exit, end.ran.as_millis()));
        self.node.has_ended(told(r, end));
        self.node.show(r.id, self.instance, generation, manifest(&r.asked.image), Now::Ended);
        self.ended.push(r.id);
        self.state = State::Ended { generation };
    }

    /// Keeps the newest ends of the instance. The one after those that go says how many went.
    fn make_room(&mut self) {
        while self.ended.len() >= ENDS_KEPT {
            let oldest = self.ended.remove(0);
            let dirs = &self.node.dirs;
            let before = ng_sandbox::ended(oldest, dirs).ok().flatten().map_or(0, |e| e.not_kept) + 1;
            if let Some(next) = self.ended.first() {
                let already = ng_sandbox::ended(*next, dirs).ok().flatten().map_or(0, |e| e.not_kept);
                let noted = ng_sandbox::note_not_kept(*next, before + already, dirs);
                self.node.not_kept(*next, before + already);
                if let Err(e) = noted {
                    self.say(&format!("{e:?}"));
                }
            }
            self.forget(oldest);
        }
    }

    fn forget(&mut self, id: ExecId) {
        if let Err(e) = ng_sandbox::forget(id, &self.node.dirs) {
            self.say(&format!("a record was not removed: {e:?}"));
            return;
        }
        self.ended.retain(|e| *e != id);
        self.node.unshow(id);
    }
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
        memory_peak: end.memory_peak,
        last_output: Bytes::new(end.last_output).unwrap_or_else(|| Bytes::new(Vec::new()).expect("none is within the limit")),
        not_kept: end.not_kept,
    }
}

fn manifest(image: &Image) -> Option<ng_model::Hash> {
    let Image::Oci { at, .. } = image;
    match at {
        At::Digest(d) => Some(*d),
        At::Tag(_) => None,
    }
}

/// The image's file on this node and what it says about running it: `images/DIGEST.erofs` and
/// `.json`, the `Built` of `ng-fetch`. Until B2 joins it here, whoever sets up the machine puts
/// them there, and a tag is found nowhere.
fn image(node: &Node, image: &Image) -> Result<(PathBuf, Built), Fault> {
    let missing = || Fault { reason: Reason::ImageNotFound, detail: None };
    let digest = manifest(image).ok_or_else(missing)?;
    let name: String = digest.0.iter().map(|b| format!("{b:02x}")).collect();
    let folder = node.dirs.state.join("images");
    let text = fs::read(folder.join(format!("{name}.json"))).map_err(|_| missing())?;
    let built = serde_json::from_slice(&text).map_err(|e| Fault::internal(&format!("what the image says cannot be read: {e}")))?;
    let file = folder.join(format!("{name}.erofs"));
    if file.exists() { Ok((file, built)) } else { Err(missing()) }
}

/// What the instance asks for and what its image says, as one start.
fn execution(id: ExecId, w: &Arc<Instance>, (image, built): (PathBuf, Built), range: UserRange, netns: PathBuf) -> Execution {
    let root = User { uid: UpTo::new(0).expect("0 is a user"), gid: UpTo::new(0).expect("0 is a group") };
    let mut mounts = Vec::new();
    if built.config.tmp_is_empty {
        mounts.push(Mount::Memory { to: "/tmp".to_owned(), most: w.memory / FOLDER_PART, owner: root, mode: 0o1777 });
    }
    // The image's own variables, less those the instance sets.
    let own = built.config.env.into_iter().filter(|v| w.env.iter().all(|w| w.name != v.name));
    Execution {
        id,
        asked: Instance::clone(w),
        image,
        manifest: Some(built.manifest),
        argv: if w.command.is_empty() { built.config.command } else { w.command.clone() },
        env: own.chain(w.env.iter().cloned()).collect(),
        folder: built.config.folder,
        user: w.user.unwrap_or(built.config.user),
        range,
        limits: Limits { memory: w.memory, processes: PROCESSES, cpu: Cpu { weight: WEIGHT, most: None }, overlay: w.root_bytes },
        mounts,
        hosts: "127.0.0.1 localhost\n::1 localhost\n".to_owned(),
        netns,
    }
}
