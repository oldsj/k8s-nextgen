//! What the link's thread, the workers and the gateway's thread share: what each execution is
//! doing, the ends not stored yet, the network, the user ranges, and since when there is no session.

use crate::backups::Backups;
use crate::bulk::Bulk;
use crate::identity::Network;
use crate::images::Images;
use crate::reach::{self, Answers, Reaches};
use crate::resolver::Resolver;
use crate::runtimes;
use crate::secrets::Secrets;
use crate::volumes::Volumes;
use crate::wake::Waker;
use ng_model::{Hash, Id};
use ng_nodenet::{Attached, NetPlan};
use ng_nodeproto::bounded::Host;
use ng_nodeproto::local::{Lookups, Relay};
use ng_nodeproto::v1::{End, ExecId, ExecState, Fault, GatewayState, Instance, MemoryUse, Phase, PortState, Readiness};
use ng_sandbox::{Dirs, UserRange};
use std::collections::{BTreeMap, BTreeSet};
use std::fs::File;
use std::net::{Ipv4Addr, Ipv6Addr, SocketAddr};
use std::num::NonZeroU16;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::{Duration, Instant};

/// How long the node has had no session when it starts again itself what ends. A restart of the
/// control plane takes less, so by itself it starts nothing (ADR 0033).
const CUT_OFF: Duration = Duration::from_secs(30);

fn ms(since: Instant) -> u64 {
    u64::try_from(since.elapsed().as_millis()).unwrap_or(u64::MAX)
}

/// An execution's phase, with moments where the report has lengths of time.
#[derive(Clone, Debug)]
pub enum Now {
    /// Its image, or a file declared for it, is on its way.
    Fetching,
    Starting,
    Ready(Instant),
    NotReady(Vec<PortState>),
    Stopping,
    Ended,
    Failed(Fault),
}

struct Shown {
    instance: Id,
    generation: u64,
    image: Option<Hash>,
    since: Instant,
    now: Now,
}

/// An execution whose application runs, for whoever may have it started again.
pub struct Runs {
    pub exec: ExecId,
    pub instance: Id,
    pub generation: u64,
    pub ready: bool,
    /// Since when it is so.
    pub since: Instant,
    /// The folder of the runtime that started it.
    pub runtime: PathBuf,
}

struct Unstored {
    end: End,
    /// Sent in this session. A new session sends it again.
    sent: bool,
    stored: bool,
}

#[derive(Default)]
struct Board {
    /// The instances the set in force asks for, each at its generation.
    wanted: BTreeMap<Id, u64>,
    executions: BTreeMap<ExecId, Shown>,
    ends: BTreeMap<ExecId, Unstored>,
    /// The folder of the runtime that started each execution.
    runtimes: BTreeMap<ExecId, PathBuf>,
    /// Workers that took an execution back from the machine and have not looked at it yet.
    looking: BTreeSet<Id>,
    /// What the gateway last said of itself.
    gateways: Vec<GatewayState>,
    signed_out: Vec<Id>,
    /// Something changed that a report says.
    changed: bool,
}

/// The node's network as it is to be.
struct Net {
    network: Option<Network>,
    executions: BTreeMap<ExecId, Attached>,
    reaches: Reaches,
    answers: Answers,
    servers: Vec<SocketAddr>,
    /// The port that instances ask names on is the resolver's.
    resolves: bool,
    /// It is so: the last call put it in place.
    holds: bool,
    /// The hosts file of each execution that runs, as it was last written.
    hosts: BTreeMap<ExecId, String>,
}

impl Net {
    fn running(&self) -> BTreeSet<Id> {
        self.executions.values().map(|a| a.instance).collect()
    }
}

/// The number of the execution that has this range: 0 marks no connection.
pub fn number(range: UserRange) -> NonZeroU16 {
    u16::try_from(range.slot()).ok().and_then(|s| NonZeroU16::MIN.checked_add(s)).expect("a node has fewer ranges than 16 bits count")
}

/// The place in the network of an execution of this instance.
pub fn attached(exec: ExecId, of: &Instance, range: UserRange, receives: bool) -> Attached {
    let relayed = of.ports.iter().filter(|p| p.ipv4).map(|p| p.port).collect();
    Attached { exec, instance: of.id, tenant: of.tenant, number: number(range), address: of.address, receives, relayed }
}

/// The node's address, and the executions with a port that is relayed.
pub type Relays = Option<(Ipv6Addr, Vec<Relay>)>;

/// What this node keeps for its instances: images, declared files, secrets and volumes.
pub struct Stores {
    pub images: Arc<Images>,
    pub bulk: Bulk,
    pub secrets: Secrets,
    pub volumes: Arc<Volumes>,
    pub backups: Backups,
}

pub struct Node {
    pub dirs: Dirs,
    /// The lock of the state, which every tool this agent starts holds with it.
    pub lock: File,
    board: Mutex<Board>,
    net: Mutex<Net>,
    /// As the network in place has them.
    relays: Mutex<Relays>,
    /// The relay cannot be had: no port that needs it answers.
    no_relay: AtomicBool,
    /// The slot of the range each execution has. After a restart of the agent an ended one and one
    /// that runs can have the same: the record keeps the slot, and the range was given out again. None:
    /// an execution set aside, of which nobody knows the range nor the instance.
    ranges: Mutex<BTreeMap<ExecId, Option<u32>>>,
    /// Since when there is no session. None: there is one.
    alone: Mutex<Option<Instant>>,
    /// Wakes the link's thread.
    link: Waker,
    /// Wakes the gateway's thread.
    edge: Waker,
    /// Wakes the relay's thread.
    relay: Waker,
    /// Wakes the resolver's thread.
    names: Waker,
}

fn lock<T>(m: &Mutex<T>) -> MutexGuard<'_, T> {
    m.lock().unwrap_or_else(PoisonError::into_inner)
}

impl Node {
    pub fn new(dirs: Dirs, lock: File, network: Option<Network>, link: Waker, edge: Waker, relay: Waker, names: Waker) -> Node {
        let net = Mutex::new(Net {
            network,
            executions: BTreeMap::new(),
            reaches: Reaches::load(&dirs),
            answers: Answers::load(&dirs),
            servers: reach::servers(),
            // One that an earlier agent started has it, and answers on.
            resolves: Resolver::runs(),
            holds: false,
            hosts: BTreeMap::new(),
        });
        Node { dirs, lock, board: Mutex::default(), net, relays: Mutex::default(), no_relay: AtomicBool::new(false), ranges: Mutex::default(), alone: Mutex::new(Some(Instant::now())), link, edge, relay, names }
    }

    // ---- The session. ----

    /// There is a session from now on, or none. `nextgen` reads in the file, which names this process,
    /// that this run of the agent has one.
    pub fn in_session(&self, is: bool) {
        let mut alone = lock(&self.alone);
        *alone = if is { None } else { alone.or_else(|| Some(Instant::now())) };
        let file = self.dirs.run.join("session");
        let told = if is { std::fs::write(&file, std::process::id().to_string()) } else { std::fs::remove_file(&file) };
        if let Err(e) = told {
            eprintln!("ng-agent: {}: {e}", file.display());
        }
    }

    /// The control plane has just said that another holds this node's session. It may be a machine that
    /// this one is a copy of, and runs the work now, so this node does not count as cut off: it is, when
    /// it has been told nothing for as long as any other.
    pub fn is_held(&self) {
        *lock(&self.alone) = Some(Instant::now());
    }

    /// From when on this node starts again itself what ends. None: it has a session, and the control
    /// plane decides.
    pub fn on_its_own(&self) -> Option<Instant> {
        lock(&self.alone).map(|since| since + CUT_OFF)
    }

    // ---- What may start. Nothing starts that the set in force does not ask for, and that is judged
    // under the board's lock. So no execution starts after its worker was ended, and no report that
    // names a set leaves out a start that is still to come from the one before. ----

    /// The instances the set in force asks for, each at its generation. Called before a worker is
    /// told of the set and before a report names it.
    pub fn asks(&self, wanted: BTreeMap<Id, u64>) {
        lock(&self.board).wanted = wanted;
    }

    /// Puts a new execution on the board as `Fetching`, in place of the one that failed. False, and
    /// nothing changes: the set in force does not ask for that generation.
    pub fn starts(&self, exec: ExecId, instance: Id, generation: u64, instead_of: Option<ExecId>) -> bool {
        let mut b = lock(&self.board);
        if b.wanted.get(&instance) != Some(&generation) {
            return false;
        }
        if let Some(failed) = instead_of {
            b.executions.remove(&failed);
        }
        b.executions.insert(exec, Shown { instance, generation, image: None, since: Instant::now(), now: Now::Fetching });
        b.changed = true;
        self.link.wake();
        true
    }

    /// The same for one that has all it needs, right before it runs: it is `Starting` from now on.
    pub fn launches(&self, exec: ExecId, instance: Id, generation: u64) -> bool {
        let mut b = lock(&self.board);
        if b.wanted.get(&instance) != Some(&generation) {
            return false;
        }
        b.executions.insert(exec, Shown { instance, generation, image: None, since: Instant::now(), now: Now::Starting });
        b.changed = true;
        self.link.wake();
        true
    }

    /// Whether the worker of an instance has nothing left to do: the set in force does not ask for
    /// it, and the board has nothing of it. It then starts nothing any more.
    pub fn is_done(&self, instance: Id) -> bool {
        let b = lock(&self.board);
        !b.wanted.contains_key(&instance) && b.executions.values().all(|e| e.instance != instance)
    }

    // ---- What the workers say. ----

    /// The execution is in this phase from now on.
    pub fn show(&self, exec: ExecId, instance: Id, generation: u64, image: Option<Hash>, now: Now) {
        let mut b = lock(&self.board);
        b.executions.insert(exec, Shown { instance, generation, image, since: Instant::now(), now });
        b.changed = true;
        self.link.wake();
        self.edge.wake();
    }

    /// The runtime that it was started with.
    pub fn runs_in(&self, exec: ExecId, runtime: &Path) {
        lock(&self.board).runtimes.insert(exec, runtime.to_owned());
    }

    /// It is not, or no longer, on the node.
    pub fn unshow(&self, exec: ExecId) {
        let mut b = lock(&self.board);
        b.executions.remove(&exec);
        b.ends.remove(&exec);
        b.runtimes.remove(&exec);
        b.changed = true;
        self.link.wake();
    }

    pub fn has_ended(&self, end: End) {
        lock(&self.board).ends.insert(end.id, Unstored { end, sent: false, stored: false });
        self.link.wake();
    }

    /// So many ends of its instance just before this one were removed unsent.
    pub fn not_kept(&self, exec: ExecId, count: u32) {
        if let Some(e) = lock(&self.board).ends.get_mut(&exec) {
            e.end.not_kept = count;
        }
    }

    /// The worker will look at what it took back before the node reports.
    pub fn will_look(&self, instance: Id) {
        lock(&self.board).looking.insert(instance);
    }

    pub fn looked(&self, instance: Id) {
        if lock(&self.board).looking.remove(&instance) {
            self.link.wake();
        }
    }

    // ---- What the link takes. ----

    pub fn all_looked(&self) -> bool {
        lock(&self.board).looking.is_empty()
    }

    /// Something that a report says and that is not on the board is another than it was.
    pub fn changed(&self) {
        lock(&self.board).changed = true;
        self.link.wake();
    }

    /// The link has something to send that is in no report.
    pub fn wake_link(&self) {
        self.link.wake();
    }

    pub fn report_due(&self) -> bool {
        lock(&self.board).changed
    }

    /// Every execution as it is now, for a report.
    pub fn states(&self) -> Vec<ExecState> {
        let mut b = lock(&self.board);
        b.changed = false;
        let Board { executions, runtimes, .. } = &*b;
        let one = |(id, s): (&ExecId, &Shown)| {
            let runtime = runtimes.get(id).and_then(|r| runtimes::of(r).ok());
            let running = |readiness| {
                let (used, peak, killed) = ng_sandbox::memory(*id, &self.dirs);
                Phase::Running { readiness, memory: MemoryUse { used, peak, killed } }
            };
            let phase = match &s.now {
                Now::Fetching => Phase::Fetching,
                Now::Starting => Phase::Starting,
                Now::Ready(since) => running(Readiness::Ready { for_ms: ms(*since) }),
                Now::NotReady(ports) => running(Readiness::NotReady { ports: ports.clone() }),
                Now::Stopping => Phase::Stopping,
                Now::Ended => Phase::Ended,
                Now::Failed(fault) => Phase::Failed(fault.clone()),
            };
            ExecState { id: *id, instance: s.instance, generation: s.generation, image: s.image, runtime, for_ms: ms(s.since), phase }
        };
        executions.iter().map(one).collect()
    }

    pub fn running(&self) -> Vec<Runs> {
        let b = lock(&self.board);
        let live = b.executions.iter().filter(|(_, s)| matches!(s.now, Now::Ready(_) | Now::NotReady(_)));
        live.filter_map(|(id, s)| Some(Runs { exec: *id, instance: s.instance, generation: s.generation, ready: matches!(s.now, Now::Ready(_)), since: s.since, runtime: b.runtimes.get(id)?.clone() })).collect()
    }

    /// The instances that have an execution which answers.
    pub fn answering(&self) -> Vec<Id> {
        let b = lock(&self.board);
        let ready = b.executions.values().filter(|e| matches!(e.now, Now::Ready(_))).map(|e| e.instance);
        ready.collect::<BTreeSet<Id>>().into_iter().collect()
    }

    /// What the gateway says of itself from now on.
    pub fn gateway_says(&self, gateways: Vec<GatewayState>, signed_out: Vec<Id>) {
        let mut b = lock(&self.board);
        (b.gateways, b.signed_out) = (gateways, signed_out);
        b.changed = true;
        self.link.wake();
    }

    pub fn gateways(&self) -> (Vec<GatewayState>, Vec<Id>) {
        let b = lock(&self.board);
        (b.gateways.clone(), b.signed_out.clone())
    }

    pub fn new_session(&self) {
        for e in lock(&self.board).ends.values_mut() {
            e.sent = false;
        }
    }

    /// The oldest ends that are neither stored nor sent in this session, so that at most so many
    /// are out at a time.
    pub fn ends_to_send(&self, most: usize) -> Vec<End> {
        let mut b = lock(&self.board);
        let out = b.ends.values().filter(|e| e.sent && !e.stored).count();
        // An execution's identity begins with its time, so theirs is the order of the ends' starts.
        let oldest = b.ends.values_mut().filter(|e| !e.sent && !e.stored).take(most.saturating_sub(out));
        oldest.map(|e| {
            e.sent = true;
            e.end.clone()
        }).collect()
    }

    pub fn ends_stored(&self, ids: &[ExecId]) {
        let mut b = lock(&self.board);
        for id in ids {
            if let Some(e) = b.ends.get_mut(id) {
                e.stored = true;
            }
        }
    }

    /// Every execution that has ended, with its instance, its generation and whether its end is
    /// stored.
    pub fn over(&self) -> Vec<(ExecId, Id, u64, bool)> {
        lock(&self.board).ends.values().map(|e| (e.end.id, e.end.instance, e.end.generation, e.stored)).collect()
    }

    pub fn is_empty(&self) -> bool {
        lock(&self.board).executions.is_empty()
    }

    // ---- The network. ----

    pub fn network(&self) -> Option<Network> {
        lock(&self.net).network
    }

    pub fn set_network(&self, network: Network) -> Result<(), Fault> {
        let mut net = lock(&self.net);
        if net.network == Some(network) {
            return Ok(());
        }
        net.network = Some(network);
        self.put(&mut net).map(|_| ())
    }

    fn put(&self, net: &mut Net) -> Result<BTreeMap<ExecId, PathBuf>, Fault> {
        net.holds = false;
        let Some(n) = net.network else { return Err(Fault::internal("the node has no address yet")) };
        net.reaches.sweep(&net.running());
        let executions = net.executions.values().cloned().collect();
        let mut plan = NetPlan { address: n.address, prefix: n.prefix, executions, calls: Vec::new(), outside: Vec::new(), opened: Vec::new(), resolves: net.resolves, programs: None };
        net.reaches.plan(&mut plan, &net.servers);
        net.answers.sweep(&net.reaches, &self.dirs).map_err(|e| Fault::internal(&format!("what is open is not written down: {e}")))?;
        net.answers.plan(&mut plan);
        let state = ng_nodenet::apply(&plan, &self.dirs.run.join("net"), &self.lock)?;
        net.holds = true;
        let relayed = plan.executions.into_iter().filter(|a| !a.relayed.is_empty());
        let relays: Vec<Relay> = relayed.map(|a| Relay { address: a.address, to: ng_nodenet::address4(a.number), receives: a.receives, ports: a.relayed }).collect();
        *lock(&self.relays) = (!relays.is_empty()).then_some((n.address, relays));
        self.relay.wake();
        Ok(state.netns)
    }

    /// What the relay takes connections for. None: it is not needed.
    pub fn relays(&self) -> Relays {
        lock(&self.relays).clone()
    }

    /// Whether the relay can be had.
    pub fn relay_is(&self, there: bool) {
        self.no_relay.store(!there, Ordering::Relaxed);
    }

    pub fn has_relay(&self) -> bool {
        !self.no_relay.load(Ordering::Relaxed)
    }

    /// What was on the machine when the agent started, and nothing else.
    pub fn take_back(&self, executions: impl Iterator<Item = Attached>) -> Result<(), Fault> {
        let mut net = lock(&self.net);
        net.executions = executions.map(|a| (a.exec, a)).collect();
        // A node that never had an address never had an instance.
        if net.network.is_some() { self.put(&mut net).map(|_| ()) } else { Ok(()) }
    }

    /// What the set in force says that instances may reach. [`Node::settle`] puts it in place.
    pub fn reaches(&self, mut reaches: Reaches) {
        let mut net = lock(&self.net);
        reaches.keep(&net.reaches, &net.running());
        if reaches.same(&net.reaches) {
            return;
        }
        if let Err(e) = reaches.save(&self.dirs) {
            eprintln!("ng-agent: what the instances may reach is not on the disk: {e}");
        }
        (net.reaches, net.holds) = (reaches, false);
    }

    /// Puts the network in place, unless it is: the rules, and then the names in the hosts files.
    /// With no worker and no restart, whatever changed.
    pub fn settle(&self) -> Result<(), Fault> {
        let mut net = lock(&self.net);
        if !net.holds && (net.network.is_some() || !net.executions.is_empty()) {
            self.put(&mut net)?;
        }
        self.write_hosts(&mut net);
        self.names.wake();
        Ok(())
    }

    /// Another program took our rules away. Until this has put them back, what the machine forwards is
    /// open to instances, so one that fails is tried again, with [`Node::settle`].
    pub fn is_open(&self) -> Result<(), Fault> {
        let mut net = lock(&self.net);
        if net.network.is_some() && (net.reaches.serves() || !net.executions.is_empty()) {
            eprintln!("ng-agent: another program removed the node's rules; they are put back");
            self.put(&mut net)?;
        }
        Ok(())
    }

    fn write_hosts(&self, net: &mut Net) {
        for (exec, written) in &mut net.hosts {
            let Some(a) = net.executions.get(exec) else { continue };
            let text = net.reaches.hosts(a.instance);
            if *written != text {
                match ng_sandbox::set_hosts(*exec, &text, &self.dirs) {
                    Ok(()) => *written = text,
                    Err(e) => eprintln!("ng-agent: {e:?}"),
                }
            }
        }
    }

    /// The texts that the hosts file and the resolver file of a new execution begin with.
    pub fn names_for(&self, instance: Id) -> (String, String) {
        let net = lock(&self.net);
        let resolver = net.network.map(|n| format!("nameserver {}\noptions timeout:2 attempts:3\n", n.address));
        (net.reaches.hosts(instance), resolver.unwrap_or_default())
    }

    /// The execution runs, with this text in its hosts file. From now on it follows the set.
    pub fn follows(&self, exec: ExecId, hosts: String) {
        let mut net = lock(&self.net);
        net.hosts.insert(exec, hosts);
        self.write_hosts(&mut net);
    }

    /// The names that instances may look up, and the address they ask. None: no resolver is to run.
    pub fn lookups(&self) -> Option<(Ipv6Addr, Vec<Lookups>)> {
        let net = lock(&self.net);
        Some((net.network?.address, net.reaches.lookups()?))
    }

    /// The machine's name servers, for the programs that may ask them. Whether these are others than
    /// before, so that [`Node::settle`] has to put the rules in place.
    pub fn servers_are(&self, servers: &[SocketAddr]) -> bool {
        let mut net = lock(&self.net);
        if net.servers == servers {
            return false;
        }
        (net.servers, net.holds) = (servers.to_vec(), false);
        true
    }

    /// Whether port 53 of the node's address is held for the resolver. The rules follow.
    pub fn resolves(&self, is: bool) -> Result<(), Fault> {
        {
            let mut net = lock(&self.net);
            if net.resolves == is {
                return Ok(());
            }
            (net.resolves, net.holds) = (is, false);
        }
        self.settle()
    }

    /// A name was looked up for an instance. Those of its addresses that it may be told, each open to
    /// it by now.
    pub fn open(&self, instance: Id, name: &Host, addresses: &[Ipv4Addr], holds: Duration) -> Result<Vec<Ipv4Addr>, Fault> {
        let mut net = lock(&self.net);
        let found = net.answers.looked_up(&net.reaches, instance, name, addresses, holds);
        if !found.new.is_empty() {
            let executions: Vec<ExecId> = net.executions.values().filter(|a| a.instance == instance).map(|a| a.exec).collect();
            ng_nodenet::open(&executions, &found.new, found.within, &found.gone, &self.lock)?;
            if let Err(e) = net.answers.opened(instance, name, &found, &self.dirs) {
                eprintln!("ng-agent: what is open is not written down: {e}");
            }
        }
        Ok(found.may)
    }

    /// A place in the network for an execution, which has its range. `receives`: what is sent to its
    /// instance comes to it at once, and not to another execution before [`Node::receive`].
    pub fn attach(&self, exec: ExecId, of: &Instance, range: UserRange, receives: bool) -> Result<PathBuf, Fault> {
        let mut net = lock(&self.net);
        net.executions.insert(exec, attached(exec, of, range, receives));
        self.put(&mut net)?.remove(&exec).ok_or_else(|| Fault::internal("no network namespace was made"))
    }

    /// From now on this one of its instance's executions gets what is sent to the instance.
    pub fn receive(&self, exec: ExecId, instance: Id) -> Result<(), Fault> {
        let mut net = lock(&self.net);
        for a in net.executions.values_mut().filter(|a| a.instance == instance) {
            a.receives = a.exec == exec;
        }
        self.put(&mut net).map(|_| ())
    }

    pub fn detach(&self, exec: ExecId) -> Result<(), Fault> {
        let mut net = lock(&self.net);
        net.hosts.remove(&exec);
        if net.executions.remove(&exec).is_none() && net.holds {
            return Ok(());
        }
        let done = self.put(&mut net).map(|_| ());
        // With the last instance the resolver goes.
        self.names.wake();
        done
    }

    // ---- User ranges. ----

    /// `None`: it has one that nobody knows.
    pub fn hold_range(&self, exec: ExecId, range: Option<UserRange>) {
        lock(&self.ranges).insert(exec, range.map(UserRange::slot));
    }

    /// The execution has its range no longer. Another that has the same keeps it.
    pub fn free_range(&self, exec: ExecId) {
        lock(&self.ranges).remove(&exec);
    }

    /// Whether every range that an execution has is known, as [`Node::take_range`] needs it.
    pub fn knows_ranges(&self) -> Result<(), Fault> {
        known(&lock(&self.ranges))
    }

    /// The first range that no execution has, for this one. No execution starts without it, so none
    /// starts beside one that may be of any instance and have any range.
    pub fn take_range(&self, exec: ExecId) -> Result<UserRange, Fault> {
        let mut held = lock(&self.ranges);
        known(&held)?;
        let slot = (0..).find(|s| held.values().all(|h| *h != Some(*s))).unwrap_or(u32::MAX);
        let range = UserRange::at(slot).ok_or_else(|| Fault::internal("every user range is taken"))?;
        held.insert(exec, Some(slot));
        Ok(range)
    }
}

fn known(ranges: &BTreeMap<ExecId, Option<u32>>) -> Result<(), Fault> {
    let Some((ExecId(id), _)) = ranges.iter().find(|(_, slot)| slot.is_none()) else { return Ok(()) };
    let id: String = id.0.iter().map(|b| format!("{b:02x}")).collect();
    Err(Fault::internal(&format!("execution {id} can be neither read nor removed, so its user range and its instance are not known")))
}

#[cfg(test)]
mod tests {
    use super::*;
    use ng_nodeproto::bounded::Bytes;
    use ng_nodeproto::v1::Exit;

    fn node() -> Node {
        let dirs = Dirs { state: PathBuf::new(), run: PathBuf::new(), programs: PathBuf::new(), runtime: PathBuf::new() };
        let lock = File::open("/dev/null").expect("a file");
        let waker = || Waker::new().expect("a waker");
        Node::new(dirs, lock, None, waker(), waker(), waker(), waker())
    }

    fn exec(n: u8) -> ExecId {
        ExecId(Id([n; 16]))
    }

    /// Two instances with one range could act on each other's processes and files.
    #[test]
    fn an_ended_execution_does_not_free_the_range_of_one_that_runs() {
        let node = node();
        let range = node.take_range(exec(1)).expect("a range");
        // What an agent that starts again finds: a job that ended with this range, and the one that
        // was given it after that.
        node.hold_range(exec(0), Some(range));
        node.free_range(exec(0));
        assert_ne!(node.take_range(exec(2)).expect("a range").slot(), range.slot());
        node.free_range(exec(1));
        assert_eq!(node.take_range(exec(3)).expect("a range").slot(), range.slot());
        node.hold_range(exec(4), None);
        assert!(node.take_range(exec(5)).is_err(), "beside one whose range is not known");
        node.free_range(exec(4));
        assert!(node.take_range(exec(5)).is_ok());
    }

    /// The set without the instance comes first: the worker, which has not been told yet, starts
    /// nothing, so it can be ended.
    #[test]
    fn nothing_starts_once_the_set_has_gone_on() {
        let (node, instance) = (node(), Id([7; 16]));
        node.asks(BTreeMap::from([(instance, 1)]));
        assert!(node.starts(exec(1), instance, 1, None));
        node.show(exec(1), instance, 1, None, Now::Failed(Fault::internal("a try")));
        node.asks(BTreeMap::from([(instance, 2)]));
        assert!(!node.starts(exec(2), instance, 1, Some(exec(1))), "a generation of the set before");
        node.asks(BTreeMap::new());
        assert!(!node.starts(exec(2), instance, 1, Some(exec(1))));
        assert_eq!(node.states().iter().map(|e| e.id).collect::<Vec<_>>(), [exec(1)], "nothing changed");
        node.unshow(exec(1));
        assert!(node.is_done(instance) && !node.starts(exec(3), instance, 1, None));
    }

    /// The set goes on while the image is on its way.
    #[test]
    fn nothing_launches_once_the_set_has_gone_on() {
        let (node, instance) = (node(), Id([7; 16]));
        node.asks(BTreeMap::from([(instance, 1)]));
        assert!(node.starts(exec(1), instance, 1, None) && node.launches(exec(1), instance, 1));
        assert!(node.starts(exec(2), instance, 1, None));
        node.asks(BTreeMap::from([(instance, 2)]));
        assert!(!node.launches(exec(2), instance, 1));
    }

    /// The start comes first: the worker is kept, and the next report has the execution.
    #[test]
    fn a_start_keeps_its_worker_when_the_set_goes_on() {
        let (node, instance) = (node(), Id([7; 16]));
        node.asks(BTreeMap::from([(instance, 1)]));
        assert!(!node.is_done(instance), "asked for, and not started yet");
        assert!(node.starts(exec(1), instance, 1, None));
        node.asks(BTreeMap::new());
        assert!(!node.is_done(instance));
        assert_eq!(node.states().iter().map(|e| e.id).collect::<Vec<_>>(), [exec(1)]);
        node.unshow(exec(1));
        assert!(node.is_done(instance));
    }

    #[test]
    fn an_end_that_is_not_stored_holds_up_no_other() {
        let node = node();
        let ended = |n| {
            let last_output = Bytes::new(Vec::new()).expect("none is within the limit");
            let (id, instance) = (exec(n), exec(n).0);
            node.has_ended(End { id, instance, generation: 1, exit: Exit::Code(0), ended_at_ms: 0, ran_ms: 0, was_ready: false, out_of_memory: false, process_limit: false, memory_peak: 0, last_output, not_kept: 0 });
        };
        let sent = || node.ends_to_send(2).iter().map(|e| e.id).collect::<Vec<_>>();
        ended(1);
        assert_eq!(sent(), [exec(1)]);
        ended(2);
        ended(3);
        assert_eq!(sent(), [exec(2)]);
        assert_eq!(sent(), []);
        node.ends_stored(&[exec(2)]);
        assert_eq!(sent(), [exec(3)]);
        node.new_session();
        assert_eq!(sent(), [exec(1), exec(3)]);
    }
}
