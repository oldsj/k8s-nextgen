//! The node's end of the link (ADR 0033): one thread that owns the connection, keeps the set and
//! hands it to the workers. A lost connection changes nothing on the node.

use crate::bulk::{Session, Wanted};
use crate::edge::{Edge, served};
use crate::facts;
use crate::identity::{Identity, Network, sha256};
use crate::images::Ask;
use crate::node::{Node, Stores};
use crate::reach::Reaches;
use crate::renew::Renewal;
use crate::resolver::Resolver;
use crate::wake::Waker;
use crate::worker::{self, Handle, Order};
use ng_crypto::{ClientStream, ClientTls};
use ng_model::raise::RELEASE;
use ng_model::{Hash, Id};
use ng_nodeproto::LINK;
use ng_nodeproto::bounded::{AtMost, Bytes};
use ng_nodeproto::frame::{Decoder, Frame, MAX_FRAME, decode, encode};
use ng_nodeproto::v1::{Delivers, Hello, HelloBody, Item, ItemId, Opening, PROTOCOL, Refusal, Report, SessionNo, Space, ToControl, ToNode, record_may_go, set_transcript, transcript};
use rustix::event::PollFlags;
use std::collections::{BTreeMap, BTreeSet};
use std::io::{ErrorKind, Read, Write};
use std::net::{TcpStream, ToSocketAddrs};
use std::sync::Arc;
use std::time::{Duration, Instant};

/// How long the control plane has for each step until the session is open.
const OPEN_WITHIN: Duration = Duration::from_secs(10);
/// Between two tries to reach it: doubling from the first to the second.
const AGAIN_FIRST: Duration = Duration::from_millis(250);
const AGAIN_LAST: Duration = Duration::from_secs(15);
/// Between two reports: at most five a second.
const REPORT_EACH: Duration = Duration::from_millis(200);
const ENDS_AT_ONCE: usize = 100;
/// Between two tries to put a set's rules in place.
const SETTLE_AGAIN: Duration = Duration::from_secs(1);
/// How long the workers have to look at what they took back, and the volumes' thread at its group,
/// before the node reports without them.
const LOOK_WITHIN: Duration = Duration::from_secs(3);

type Set = BTreeMap<ItemId, Item>;

/// How a try to have a session ended.
enum Over {
    /// Try again after a pause, which is longer after each try. The control plane may say for how
    /// long at most.
    Lost { why: String, most: Option<Duration> },
    /// This machine is no node of the cluster any more. Nothing may run here.
    Out(Refusal),
}

/// A set on its way in.
struct Coming {
    version: u64,
    items: Set,
    hashes: BTreeMap<ItemId, Hash>,
}

pub struct Link {
    identity: Identity,
    node: Arc<Node>,
    stores: Arc<Stores>,
    edge: Edge,
    resolver: Resolver,
    waker: Waker,
    run: Id,
    boot: Id,
    workers: BTreeMap<Id, Handle>,
    /// The version of the last set whose rules are in place: what a report calls applied.
    applied: Option<u64>,
    /// When to try again to put the rules of the set in place. None: they are.
    unsettled: Option<Instant>,
    /// The last set that was whole, with each item's hash. None: none since the agent started.
    set: Option<(u64, Set, BTreeMap<ItemId, Hash>)>,
    /// What the control plane was told last of the facts that change.
    told: Option<(Vec<Delivers>, Option<Space>)>,
    /// Whether output is kept of an instance that is not here any more.
    output_left: bool,
    renewal: Renewal,
}

impl Link {
    #[expect(clippy::too_many_arguments, reason = "each is one part of the node, and it is called once")]
    pub fn new(
        identity: Identity,
        node: Arc<Node>,
        stores: Arc<Stores>,
        edge: Edge,
        resolver: Resolver,
        waker: Waker,
        run: Id,
        boot: Id,
        workers: BTreeMap<Id, Handle>,
        renewal: Renewal,
    ) -> Link {
        Link { identity, node, stores, edge, resolver, waker, run, boot, workers, applied: None, unsettled: None, set: None, told: None, output_left: true, renewal }
    }

    /// Has a session for as long as this machine is a node. Returns the refusal that ends that,
    /// once nothing runs here. The key of one that was removed goes last, so that an agent which is
    /// cut off before then is told again. Volumes stay as they are.
    pub fn run(mut self) -> Result<Refusal, String> {
        let until = Instant::now() + LOOK_WITHIN;
        while !(self.node.all_looked() && self.stores.volumes.looked()) && Instant::now() < until {
            self.waker.wait(&[], Some(until))?;
        }
        let mut pause = AGAIN_FIRST;
        loop {
            let began = Instant::now();
            let (why, after) = match self.session() {
                Over::Lost { why, most } => {
                    // Each session is written in the store, so only one that lasted starts over.
                    if began.elapsed() > pause * 4 {
                        pause = AGAIN_FIRST;
                    }
                    let after = most.map_or(pause, |m| m.min(pause));
                    pause = (pause * 2).min(AGAIN_LAST);
                    (why, after)
                }
                Over::Out(refusal) => {
                    self.set = Some((0, Set::new(), BTreeMap::new()));
                    self.act(Set::new());
                    while !self.node.is_empty() || self.unsettled.is_some() {
                        // No one stores an end of this machine any more, so none is waited for.
                        let over: Vec<_> = self.node.over().into_iter().map(|(exec, ..)| exec).collect();
                        self.node.ends_stored(&over);
                        self.forget();
                        self.waker.wait(&[], Some(Instant::now() + Duration::from_secs(1)))?;
                    }
                    // What the last of them wrote.
                    self.forget();
                    // Nothing else of ours may stay either.
                    let ended = self.edge.end().and_then(|()| self.resolver.end()).and_then(|()| self.stores.images.end());
                    ended.map_err(|e| format!("ending the gateway, the resolver and the fetchers: {e}"))?;
                    if refusal == Refusal::Removed {
                        self.identity.removed()?;
                    }
                    return Ok(refusal);
                }
            };
            eprintln!("ng-agent: no session: {why}; the next try in {} ms", after.as_millis());
            let next = Instant::now() + after;
            while Instant::now() < next {
                self.waker.wait(&[], Some(next))?;
                self.forget();
            }
        }
    }

    /// One session, from its connection to its end.
    fn session(&mut self) -> Over {
        let (mut wire, session, expires) = match self.open() {
            Ok(opened) => opened,
            Err(over) => return over,
        };
        eprintln!("ng-agent: session {session}");
        self.node.in_session(true);
        self.edge.in_session(true);
        let over = self.talk(&mut wire, session, expires);
        self.stores.bulk.session(None);
        self.edge.in_session(false);
        self.node.in_session(false);
        // Each of them counts from now when it may start again itself what ends.
        self.workers.values().for_each(Handle::wake);
        match over {
            Ok(refusal) => refused(refusal),
            Err(why) => Over::Lost { why, most: None },
        }
    }

    fn open(&mut self) -> Result<(Wire, SessionNo, Duration), Over> {
        let lost = |why: String| Over::Lost { why, most: None };
        let server = self.identity.server();
        let address = server.to_socket_addrs().ok().and_then(|mut a| a.next()).ok_or_else(|| lost(format!("{server} is no address")))?;
        let tls = ClientTls::new(self.identity.pins.clone(), LINK).map_err(|e| lost(e.to_string()))?;
        let socket = TcpStream::connect_timeout(&address, OPEN_WITHIN).map_err(|e| lost(e.to_string()))?;
        let limits = socket.set_nodelay(true).and_then(|()| socket.set_read_timeout(Some(OPEN_WITHIN))).and_then(|()| socket.set_write_timeout(Some(OPEN_WITHIN)));
        limits.map_err(|e| lost(e.to_string()))?;
        let mut stream = ClientStream::connect(socket, &tls).map_err(|e| lost(e.to_string()))?;

        let hello = self.hello(&stream).map_err(lost)?;
        stream.write_all(&hello).and_then(|()| stream.flush()).map_err(|e| lost(e.to_string()))?;
        let mut decoder = Decoder::new(MAX_FRAME);
        let opening = loop {
            let n = stream.read(decoder.space()).map_err(|e| lost(format!("no answer to the hello: {e}")))?;
            if n == 0 {
                return Err(lost("the control plane closed the connection at the hello".to_owned()));
            }
            if let Some(payload) = decoder.filled(n).map_err(|e| lost(e.to_string()))? {
                break decode::<Opening>(&payload).map_err(|e| lost(e.to_string()))?;
            }
        };
        let welcome = match opening {
            Opening::Welcome(w) => w,
            Opening::Refused(refusal) => {
                if matches!(refusal, Refusal::Held { .. }) {
                    self.node.is_held();
                }
                return Err(refused(refusal));
            }
        };
        let network = Network { address: welcome.address, prefix: welcome.prefix };
        self.identity.welcomed(network).map_err(lost)?;
        self.node.set_network(network).map_err(|e| lost(format!("the node's network: {e:?}")))?;
        stream.socket().set_nonblocking(true).map_err(|e| lost(e.to_string()))?;
        let bulk = Session { server: self.identity.server().to_owned(), pins: self.identity.pins.clone(), no: welcome.session, key: welcome.bulk_key };
        self.stores.bulk.session(Some(bulk));
        Ok((Wire { stream, decoder, out: Vec::new() }, welcome.session, Duration::from_millis(welcome.expires_ms.get().into())))
    }

    fn hello(&mut self, stream: &ClientStream) -> Result<Vec<u8>, String> {
        let text = |e: &dyn std::fmt::Display| e.to_string();
        let changing = facts::changing(&self.stores);
        self.told = Some(changing.clone());
        let body = HelloBody {
            protocol: PROTOCOL,
            release: RELEASE,
            node: self.identity.node().clone(),
            incarnation: self.identity.incarnation(),
            boot: self.boot,
            run: self.run,
            key: Bytes::new(self.identity.key.public()).ok_or("the node's key has another length")?,
            enroll: self.identity.token().cloned(),
            facts: facts::now(&self.node.dirs, changing)?,
        };
        let exporter = stream.exporter().map_err(|e| text(&e))?;
        let signed = transcript(&exporter, &body).map_err(|e| text(&e))?;
        let proof = self.identity.key.sign(&signed).map_err(|e| text(&e))?;
        encode(&Hello { body, proof: Bytes::new(proof).ok_or("the proof has another length")? }).map_err(|e| text(&e))
    }

    /// Reports, sends ends and takes the set, until the connection or the session is over.
    fn talk(&mut self, wire: &mut Wire, session: SessionNo, expires: Duration) -> Result<Refusal, String> {
        self.node.new_session();
        let mut seq = 0;
        // When the last report was sent, and the set it named.
        let mut reported: Option<(Instant, Option<u64>)> = None;
        let mut heard = Instant::now();
        let mut coming: Option<Coming> = None;
        loop {
            let due = self.report_at(reported);
            let now = Instant::now();
            if due.is_some_and(|at| at <= now) {
                let applied = self.applied;
                seq += 1;
                let (gateways, signed_out) = self.node.gateways();
                // Before the group's room, so that a report which says that a volume is gone has the
                // room it left.
                let volumes = self.stores.volumes.states();
                let changing = Some(facts::changing(&self.stores));
                let facts = if changing == self.told { None } else { changing.clone().map(|c| facts::now(&self.node.dirs, c)).transpose()? };
                self.told = changing;
                let report = Report {
                    session,
                    seq,
                    applied,
                    executions: self.node.states(),
                    volumes,
                    gateways,
                    signed_out,
                    backups: self.stores.backups.states(),
                    facts,
                };
                wire.queue(&ToControl::Report(report))?;
                reported = Some((now, applied));
            }
            if let Some(ends) = AtMost::new(self.node.ends_to_send(ENDS_AT_ONCE)).filter(|e| !e.as_slice().is_empty()) {
                wire.queue(&ToControl::Ends(ends))?;
            }
            for ask in self.edge.asks() {
                wire.queue(&ToControl::Exchange(ask))?;
            }
            while let Some(payload) = wire.next()? {
                heard = Instant::now();
                match decode::<ToNode>(&payload).map_err(|e| e.to_string())? {
                    ToNode::Ping(n) => wire.queue(&ToControl::Pong(n))?,
                    ToNode::EndsStored(ids) => self.node.ends_stored(&ids),
                    ToNode::Refused(refusal) => return Ok(refusal),
                    ToNode::SetBegin { version, from } => coming = Some(self.begin(version, from)?),
                    ToNode::Put(item) => {
                        let c = coming.as_mut().ok_or("an item outside a set")?;
                        c.hashes.insert(item.id(), sha256(&item.json().map_err(|e| e.to_string())?));
                        c.items.insert(item.id(), item);
                    }
                    ToNode::Drop(id) => {
                        let c = coming.as_mut().ok_or("an item outside a set")?;
                        c.hashes.remove(&id);
                        c.items.remove(&id);
                    }
                    ToNode::SetEnd { version, digest } => {
                        let c = coming.take().filter(|c| c.version == version).ok_or("the end of another set")?;
                        if sha256(&set_transcript(&c.hashes).map_err(|e| e.to_string())?) != digest {
                            return Err("the set is not the one the control plane means".to_owned());
                        }
                        self.set = Some((version, c.items.clone(), c.hashes));
                        self.act(c.items);
                    }
                    ToNode::Exchanged { ask, said } => self.edge.answer(ask, said),
                    ToNode::OutputWanted { ask, exec, from, most } => self.stores.bulk.output(Wanted { ask, exec, from, most: most.get() }),
                }
            }
            self.forget();
            if let Some((_, set, _)) = &self.set {
                self.renewal.go_on(&self.node, set, &self.workers);
            }
            wire.send()?;

            let expiry = heard + expires;
            if Instant::now() >= expiry {
                return Err("the control plane has said nothing".to_owned());
            }
            let next = [self.report_at(reported), self.unsettled].into_iter().flatten().fold(expiry, Instant::min);
            let watch = if wire.waits() { PollFlags::IN | PollFlags::OUT } else { PollFlags::IN };
            self.waker.wait(&[(wire.stream.socket(), watch)], Some(next))?;
        }
    }

    /// When a report is due, after the last one of this session and the set it named. The first is,
    /// whether anything changed or not. So is one for a set that changes nothing here: a delete
    /// waits until the node says that it has the set without the instance.
    fn report_at(&self, last: Option<(Instant, Option<u64>)>) -> Option<Instant> {
        let Some((at, told)) = last else { return Some(Instant::now()) };
        (self.node.report_due() || told != self.applied).then_some(at + REPORT_EACH)
    }

    fn begin(&self, version: u64, from: Option<u64>) -> Result<Coming, String> {
        match (from, &self.set) {
            (None, _) => Ok(Coming { version, items: Set::new(), hashes: BTreeMap::new() }),
            (Some(from), Some((mine, items, hashes))) if from == *mine => Ok(Coming { version, items: items.clone(), hashes: hashes.clone() }),
            (Some(from), _) => Err(format!("a change of the set {from}, which is not here")),
        }
    }

    /// Puts the rules of the set in place, and the names that go with them. Until that is done the
    /// ones before stay, nothing new starts, since a start needs its own, and the set is not applied.
    fn settle(&mut self) {
        match self.node.settle() {
            Ok(()) => {
                self.unsettled = None;
                self.applied = self.set.as_ref().map(|(version, ..)| *version);
            }
            Err(e) => {
                eprintln!("ng-agent: the network of the set is not in place: {e:?}; it is tried again");
                self.unsettled = Some(Instant::now() + SETTLE_AGAIN);
            }
        }
    }

    /// Tells every worker what the set has for its instance, and starts those of new ones.
    fn act(&mut self, set: Set) {
        let wanted = set.values().filter_map(|item| if let Item::Instance(i) = item { Some((i.id, i.generation)) } else { None });
        self.node.asks(wanted.collect());
        self.give(&set);
        self.node.reaches(Reaches::of(set.values()));
        self.settle();
        for item in set.values() {
            match item {
                Item::Instance(i) => {
                    if !self.workers.contains_key(&i.id) {
                        match worker::start(i.id, Arc::clone(&self.node), Arc::clone(&self.stores), Vec::new(), Vec::new()) {
                            Ok(w) => {
                                self.workers.insert(i.id, w);
                            }
                            Err(e) => {
                                eprintln!("ng-agent: {e}");
                                continue;
                            }
                        }
                    }
                    self.workers[&i.id].tell(Order::Want(Some(Arc::new(i.clone()))));
                }
                // `give` and the network have these.
                Item::Volume(_) | Item::Call(_) | Item::SecretVersion(_) | Item::Gateway(_) | Item::Route(_) | Item::Certificate(_) | Item::SignIn(_) | Item::LiveSignIn(_) | Item::Backup(_) => {}
            }
        }
        for (id, worker) in &self.workers {
            if !set.contains_key(&ItemId::Instance(*id)) {
                worker.tell(Order::Want(None));
            }
        }
    }

    /// Hands on what is not an instance, and what the stores keep for the instances, before any
    /// worker acts on the set.
    fn give(&mut self, set: &Set) {
        let secrets = set.values().filter_map(|item| if let Item::SecretVersion(s) = item { Some(s) } else { None });
        self.stores.secrets.set(secrets);
        let volumes = set.values().filter_map(|item| if let Item::Volume(v) = item { Some(v) } else { None });
        let instances = || set.values().filter_map(|item| if let Item::Instance(i) = item { Some(i) } else { None });
        self.stores.images.name(instances().map(|i| Ask { image: i.image.clone(), private: i.private, login: i.login.clone() }).collect());
        let files: BTreeSet<Hash> = instances().flat_map(|i| i.files.iter().map(|f| f.sha256)).collect();
        if let Err(e) = self.stores.bulk.keep(&files) {
            eprintln!("ng-agent: the declared files: {e}");
        }
        self.stores.volumes.set(volumes, &instances().map(|i| i.id).collect());
        self.stores.backups.set(set.values().filter_map(|item| if let Item::Backup(b) = item { Some(b) } else { None }));
        self.edge.want(set.values().filter_map(served).collect());
    }

    /// Lets the records go that may, and the workers that have nothing left.
    fn forget(&mut self) {
        if self.unsettled.is_some_and(|at| at <= Instant::now()) {
            self.settle();
        }
        self.stores.secrets.copy_again();
        let set = self.set.as_ref().map(|(_, items, _)| items);
        for (exec, instance, generation, stored) in self.node.over() {
            if record_may_go(instance, generation, stored, set)
                && let Some(w) = self.workers.get(&instance)
            {
                w.tell(Order::Forget(exec));
            }
        }
        // Until a set has come, what was taken back goes on.
        if set.is_none() {
            return;
        }
        let done: Vec<Id> = self.workers.keys().filter(|id| self.node.is_done(**id)).copied().collect();
        for id in done {
            if let Some(w) = self.workers.remove(&id) {
                w.end();
                self.output_left = true;
            }
        }
        if self.output_left {
            // What an instance wrote goes with it. The first time, that is of those that went while no
            // agent was here.
            let here = self.workers.keys().copied().collect();
            match ng_sandbox::keep_output_of(&here, &self.node.dirs) {
                Ok(()) => self.output_left = false,
                Err(e) => eprintln!("ng-agent: {e:?}"),
            }
        }
    }
}

fn refused(refusal: Refusal) -> Over {
    let why = format!("refused: {refusal:?}");
    match refusal {
        Refusal::Removed | Refusal::Replaced => Over::Out(refusal),
        Refusal::Held { for_ms: most } | Refusal::NotReady { retry_ms: most } => Over::Lost { why, most: Some(Duration::from_millis(most.into())) },
        Refusal::Protocol { .. } | Refusal::Release { .. } | Refusal::NotAdmitted | Refusal::EnrollmentEnded | Refusal::EnrollmentUsed => {
            Over::Lost { why, most: None }
        }
    }
}

/// The open connection, which never blocks.
struct Wire {
    stream: ClientStream,
    decoder: Decoder,
    /// Bytes that wait for room.
    out: Vec<u8>,
}

impl Wire {
    fn queue(&mut self, message: &impl Frame) -> Result<(), String> {
        self.out.extend(encode(message).map_err(|e| e.to_string())?);
        Ok(())
    }

    fn waits(&self) -> bool {
        !self.out.is_empty() || self.stream.wants_write()
    }

    fn send(&mut self) -> Result<(), String> {
        while !self.out.is_empty() {
            match self.stream.write(&self.out) {
                Ok(n) => drop(self.out.drain(..n)),
                Err(e) if e.kind() == ErrorKind::WouldBlock => return Ok(()),
                Err(e) if e.kind() == ErrorKind::Interrupted => {}
                Err(e) => return Err(e.to_string()),
            }
        }
        match self.stream.flush() {
            Err(e) if e.kind() != ErrorKind::WouldBlock => Err(e.to_string()),
            Ok(()) | Err(_) => Ok(()),
        }
    }

    /// The next frame's JSON. None: no whole one is here.
    fn next(&mut self) -> Result<Option<Vec<u8>>, String> {
        loop {
            match self.stream.read(self.decoder.space()) {
                Ok(0) => return Err("the control plane closed the connection".to_owned()),
                Ok(n) => {
                    if let Some(payload) = self.decoder.filled(n).map_err(|e| e.to_string())? {
                        return Ok(Some(payload));
                    }
                }
                Err(e) if e.kind() == ErrorKind::WouldBlock => return Ok(None),
                Err(e) if e.kind() == ErrorKind::Interrupted => {}
                Err(e) => return Err(e.to_string()),
            }
        }
    }
}
