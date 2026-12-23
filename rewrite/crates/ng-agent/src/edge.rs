//! The gateway's program, `ng-edge gateway`, on a node that has a gateway or an instance with a port
//! on IPv4 alone, which it relays: started with no privilege, given its listening sockets and what to
//! serve, and started again when it ends.
//!
//! The agent opens the ports and keeps its own copies of the sockets, so a connection made while
//! the program starts again waits. The program outlives the agent. One that starts finds it at
//! work: it cannot open the ports a second time, sends what to serve without sockets, and the
//! program goes on with those it has.

use crate::confined::{Confined, EDGE, folder, remove};
use crate::node::{Node, Relays};
use crate::wake::Waker;
use ng_model::Id;
use ng_nodeproto::frame::{Decoder, MAX_FRAME, decode, encode};
use ng_nodenet::RELAY;
use ng_nodeproto::local::{EdgeItem, FromEdge, Relay, ToEdge};
use ng_nodeproto::v1::{Fault, GatewayPhase, GatewayState, Item, ItemId};
use ng_sandbox::group;
use rustix::event::PollFlags;
use rustix::net::{SendAncillaryBuffer, SendAncillaryMessage, SendFlags, listen, sendmsg};
use std::collections::BTreeMap;
use std::fs;
use std::io::{self, IoSlice, Read, Write};
use std::mem::MaybeUninit;
use std::net::{IpAddr, Ipv6Addr, TcpListener};
use std::num::NonZeroU32;
use std::os::fd::{AsFd, BorrowedFd};
use std::os::unix::fs::lchown;
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::PathBuf;
use std::process::{Child, Stdio};
use std::sync::{Arc, Mutex, PoisonError};
use std::time::{Duration, Instant};

const GROUP: &str = "edge";
/// What 10,000 connections need, and as much again.
const MEMORY: u64 = 256 << 20;
const PROCESSES: u32 = 64;
/// What `ng-edge` asks for, and some.
const FILES: u32 = 32_768;
const WEIGHT: NonZeroU32 = NonZeroU32::new(200).expect("not zero");
const SOCKET: &str = "agent.sock";
/// The program reads as it runs, so a write that waits longer has met one that does not.
const WRITE_WITHIN: Duration = Duration::from_secs(5);
/// Between two starts of a program that ends: doubling from the first to the second.
const AGAIN_FIRST: Duration = Duration::from_secs(1);
const AGAIN_LAST: Duration = Duration::from_secs(30);
/// Between two looks at a program that has not dialed yet, and two tries to open a port.
const LOOK: Duration = Duration::from_secs(1);
const PORTS: [u16; 2] = [443, 80];
/// Connections that wait for the relay: one socket has those of every caller.
const WAITING: i32 = 4096;

type Items = BTreeMap<ItemId, EdgeItem>;
/// None: no set has come yet, and a program that an earlier agent started goes on as it is.
type Wanted = Arc<Mutex<Option<Arc<Items>>>>;

/// What the link's thread has of it.
pub struct Edge {
    wanted: Wanted,
    waker: Waker,
}

fn name(item: &EdgeItem) -> ItemId {
    match item {
        EdgeItem::Gateway(g) => ItemId::Gateway(g.id),
        EdgeItem::Route(r) => ItemId::Route(r.id),
        EdgeItem::Certificate(c) => ItemId::Certificate(c.id),
        EdgeItem::SignIn(s) => ItemId::SignIn(s.gateway),
        EdgeItem::LiveSignIn(l) => ItemId::LiveSignIn(l.id),
    }
}

impl Edge {
    pub fn start(node: Arc<Node>, waker: Waker) -> Result<Edge, String> {
        let wanted = Wanted::default();
        let mut keeper = Keeper {
            node,
            waker: waker.clone(),
            wanted: Arc::clone(&wanted),
            listener: None,
            child: None,
            link: None,
            sockets: BTreeMap::new(),
            closed: BTreeMap::new(),
            relay: None,
            no_relay: None,
            said: Vec::new(),
            start_at: Instant::now(),
            pause: AGAIN_FIRST,
        };
        std::thread::Builder::new()
            .name("gateway".to_owned())
            .stack_size(256 << 10)
            .spawn(move || {
                loop {
                    if let Err(e) = keeper.turn() {
                        eprintln!("ng-agent: the gateway: {e}");
                        keeper.link = None;
                        std::thread::sleep(LOOK);
                    }
                }
            })
            .map_err(|e| format!("a thread: {e}"))?;
        Ok(Edge { wanted, waker })
    }

    /// What the gateways of this node serve from now on. With no gateway among them and nothing to relay,
    /// none runs.
    pub fn want(&self, items: Vec<EdgeItem>) {
        let items = Arc::new(items.into_iter().map(|i| (name(&i), i)).collect());
        *self.wanted.lock().unwrap_or_else(PoisonError::into_inner) = Some(items);
        self.waker.wake();
    }

    /// Ends the program now, on a machine that is no node any more.
    pub fn end(&self) -> io::Result<()> {
        self.want(Vec::new());
        group::end(GROUP)
    }
}

/// A connection of the program, and what it was told on it.
struct Link {
    stream: UnixStream,
    decoder: Decoder,
    /// Each item as it was sent.
    sent: BTreeMap<ItemId, Vec<u8>>,
    ready: Option<Vec<Id>>,
    relays: Option<Vec<Relay>>,
    /// The relay's socket went with them.
    has_relay: bool,
    acted: bool,
}

struct Keeper {
    node: Arc<Node>,
    waker: Waker,
    wanted: Wanted,
    listener: Option<UnixListener>,
    /// The program, if this agent started it.
    child: Option<Child>,
    link: Option<Link>,
    /// The ports of each gateway, with its address.
    sockets: BTreeMap<Id, (IpAddr, [TcpListener; 2])>,
    /// Why the ports of a gateway could not be opened, and when that was tried.
    closed: BTreeMap<Id, (Instant, String)>,
    /// The relay's port, at the node's address. It is kept for as long as the program runs.
    relay: Option<(Ipv6Addr, TcpListener)>,
    /// Why that could not be opened, and when it was tried.
    no_relay: Option<(Instant, String)>,
    /// What the program last said of itself, as it came.
    said: Vec<u8>,
    start_at: Instant,
    pause: Duration,
}

impl Keeper {
    fn folder(&self) -> PathBuf {
        self.node.dirs.run.join("edge")
    }

    /// Does what there is to do, and waits for the next.
    fn turn(&mut self) -> Result<(), String> {
        let wanted = self.wanted.lock().unwrap_or_else(PoisonError::into_inner).clone();
        let relays = self.node.relays();
        let has_gateway = |w: &Arc<Items>| w.keys().any(|i| matches!(i, ItemId::Gateway(_)));
        if relays.is_none() && !wanted.as_ref().is_some_and(has_gateway) {
            if wanted.is_some() {
                self.end()?;
            }
            return self.waker.wait(&[], None).map(|_| ());
        }
        self.serve(wanted.as_deref(), relays)?;

        let mut others: Vec<(&dyn AsFd, PollFlags)> = Vec::new();
        others.extend(self.listener.as_ref().map(|l| (l as &dyn AsFd, PollFlags::IN)));
        others.extend(self.link.as_ref().map(|l| (&l.stream as &dyn AsFd, PollFlags::IN)));
        // While it is connected, all that can happen wakes this thread.
        let quiet = self.link.is_some() && self.closed.is_empty() && self.no_relay.is_none();
        let ready = self.waker.wait(&others, (!quiet).then(|| Instant::now() + LOOK))?;
        if ready.first().is_some_and(|f| !f.is_empty()) {
            self.accept()?;
        } else if ready.get(1).is_some_and(|f| !f.is_empty()) {
            self.hear();
        }
        Ok(())
    }

    /// With no gateway on this node and nothing to relay, no program runs and no port is open.
    fn end(&mut self) -> Result<(), String> {
        let words = |e: io::Error| format!("ending it: {e}");
        (self.link, self.listener) = (None, None);
        self.sockets.clear();
        self.closed.clear();
        (self.relay, self.no_relay) = (None, None);
        self.node.relay_is(true);
        group::end(GROUP).map_err(words)?;
        if let Some(mut child) = self.child.take() {
            child.wait().map_err(words)?;
        }
        remove(&self.folder()).map_err(words)?;
        if !std::mem::take(&mut self.said).is_empty() {
            self.node.gateway_says(Vec::new(), Vec::new());
        }
        Ok(())
    }

    /// `wanted`: none has come yet, so the gateways stay as they are.
    fn serve(&mut self, wanted: Option<&Items>, relays: Relays) -> Result<(), String> {
        if self.listener.is_none() {
            // One that an earlier agent started dials the same path in the same folder, so the folder
            // stays as it is.
            let at = self.folder();
            if !group::is_populated(GROUP) || !at.exists() {
                group::end(GROUP).map_err(|e| format!("ending an earlier one: {e}"))?;
                folder(&at, EDGE).map_err(|e| format!("its folder: {e}"))?;
            }
            let path = at.join(SOCKET);
            let _ = fs::remove_file(&path);
            let listener = UnixListener::bind(&path).map_err(|e| format!("its socket: {e}"))?;
            lchown(&path, Some(EDGE), Some(EDGE)).map_err(|e| format!("its socket's owner: {e}"))?;
            self.listener = Some(listener);
        }
        if let Some(child) = &mut self.child
            && let Ok(Some(status)) = child.try_wait()
        {
            self.child = None;
            self.start_at = Instant::now() + self.pause;
            eprintln!("ng-agent: the gateway ended: {status}; it starts again in {} ms", self.pause.as_millis());
            self.pause = (self.pause * 2).min(AGAIN_LAST);
        }
        if self.link.is_none() && self.start_at <= Instant::now() && !group::is_populated(GROUP) {
            self.start().map_err(|e| format!("starting it: {e}"))?;
        }
        if let Some(wanted) = wanted {
            self.open(wanted);
        }
        let relays = relays.map_or_else(Vec::new, |(address, relays)| {
            self.open_relay(address);
            relays
        });
        let relay = self.relay.as_ref().map(|(_, socket)| socket);
        if let Some(link) = &mut self.link
            && let Err(e) = link.relay(relays, relay).and_then(|()| link.tell(wanted, &self.sockets, self.node.answering()))
        {
            eprintln!("ng-agent: the gateway takes nothing: {e}");
            self.link = None;
        }
        Ok(())
    }

    fn start(&mut self) -> io::Result<()> {
        group::end(GROUP)?;
        let at = self.folder();
        let how = Confined {
            group: GROUP,
            user: EDGE,
            folder: &at,
            memory: MEMORY,
            processes: PROCESSES,
            weight: WEIGHT,
            files: FILES,
            ends_first: false,
            network: true,
            apart: None,
            stays: true,
        };
        // By a path in the folder it stands in: it can enter none above.
        let mut command = how.command(&self.node.dirs.programs, "ng-edge", &["gateway", "--socket", SOCKET])?;
        self.child = Some(command.stdin(Stdio::null()).stdout(Stdio::null()).spawn()?);
        Ok(())
    }

    /// Opens the ports of every gateway that has none open.
    fn open(&mut self, wanted: &Items) {
        let gateways: BTreeMap<Id, IpAddr> =
            wanted.values().filter_map(|i| if let EdgeItem::Gateway(g) = i { Some((g.id, g.address)) } else { None }).collect();
        self.sockets.retain(|id, (address, _)| gateways.get(id) == Some(address));
        self.closed.retain(|id, _| gateways.contains_key(id));
        for (id, address) in gateways {
            if self.sockets.contains_key(&id) || self.closed.get(&id).is_some_and(|(then, _)| then.elapsed() < LOOK) {
                continue;
            }
            let bind = |port| TcpListener::bind((address, port)).map_err(|e| format!("port {port} of {address}: {e}"));
            match PORTS.map(bind) {
                [Ok(https), Ok(http)] => {
                    self.sockets.insert(id, (address, [https, http]));
                    self.closed.remove(&id);
                    // It is told of the gateway again, with them.
                    if let Some(link) = &mut self.link {
                        link.sent.remove(&ItemId::Gateway(id));
                    }
                }
                [Err(e), _] | [_, Err(e)] => {
                    self.closed.insert(id, (Instant::now(), e));
                }
            }
        }
    }

    /// Opens the relay's port, if it is not. An earlier agent's program has it open.
    fn open_relay(&mut self, address: Ipv6Addr) {
        if self.relay.as_ref().is_some_and(|(at, _)| *at == address) || self.no_relay.as_ref().is_some_and(|(then, _)| then.elapsed() < LOOK) {
            return;
        }
        let socket = TcpListener::bind((address, RELAY)).and_then(|s| Ok(listen(&s, WAITING).map(|()| s)?));
        match socket {
            Ok(socket) => {
                (self.relay, self.no_relay) = (Some((address, socket)), None);
                if let Some(link) = &mut self.link {
                    link.has_relay = false;
                }
            }
            Err(e) => self.no_relay = Some((Instant::now(), format!("port {RELAY} of {address}: {e}"))),
        }
    }

    fn accept(&mut self) -> Result<(), String> {
        let Some(listener) = &self.listener else { return Ok(()) };
        let (stream, _) = listener.accept().map_err(|e| format!("its connection: {e}"))?;
        stream.set_write_timeout(Some(WRITE_WITHIN)).and_then(|()| stream.set_read_timeout(Some(WRITE_WITHIN))).map_err(|e| e.to_string())?;
        self.link = Some(Link { stream, decoder: Decoder::new(MAX_FRAME), sent: BTreeMap::new(), ready: None, relays: None, has_relay: false, acted: false });
        self.pause = AGAIN_FIRST;
        Ok(())
    }

    /// Reads what the program says of itself.
    fn hear(&mut self) {
        let Some(link) = &mut self.link else { return };
        let read = link.stream.read(link.decoder.space()).map_err(|e| e.to_string());
        let frame = read.and_then(|n| if n == 0 { Err("it closed the connection".to_owned()) } else { link.decoder.filled(n).map_err(|e| e.to_string()) });
        let said = match frame {
            Ok(None) => return,
            Ok(Some(payload)) if payload == self.said => return,
            Ok(Some(payload)) => decode::<FromEdge>(&payload).map(|m| (m, payload)).map_err(|e| e.to_string()),
            Err(e) => Err(e),
        };
        match said {
            Ok((FromEdge { gateways, signed_out, relays }, payload)) => {
                self.said = payload;
                let why = self.no_relay.as_ref().filter(|_| !relays);
                if let Some((_, why)) = why {
                    eprintln!("ng-agent: no port on IPv4 alone can be reached: {why}");
                }
                self.node.relay_is(why.is_none());
                // Serving on what an earlier agent opened: there is nothing to try again.
                for g in gateways.iter().filter(|g| matches!(g.phase, GatewayPhase::Serving)) {
                    self.closed.remove(&g.gateway);
                }
                // It says that it has no sockets, and only the agent knows why.
                let state = |g: GatewayState| match self.closed.get(&g.gateway) {
                    Some((_, why)) if matches!(g.phase, GatewayPhase::Failed(_)) => {
                        GatewayState { gateway: g.gateway, phase: GatewayPhase::Failed(Fault::internal(why)) }
                    }
                    Some(_) | None => g,
                };
                self.node.gateway_says(gateways.into_iter().map(state).collect(), signed_out);
            }
            Err(e) => {
                eprintln!("ng-agent: the gateway's connection: {e}");
                self.link = None;
            }
        }
    }
}

impl Link {
    /// Tells it what the relay takes, which holds at once.
    fn relay(&mut self, relays: Vec<Relay>, socket: Option<&TcpListener>) -> io::Result<()> {
        let with = socket.filter(|_| !self.has_relay);
        if with.is_some() || self.relays.as_ref() != Some(&relays) {
            let fds: Vec<_> = with.iter().map(|s| s.as_fd()).collect();
            self.send(&ToEdge::Relays(relays.clone()), &fds)?;
            self.has_relay |= with.is_some();
            self.relays = Some(relays);
        }
        Ok(())
    }

    /// Tells it what is not on this connection yet. It holds from one message on, at once.
    fn tell(&mut self, wanted: Option<&Items>, sockets: &BTreeMap<Id, (IpAddr, [TcpListener; 2])>, answering: Vec<Id>) -> io::Result<()> {
        if let Some(wanted) = wanted {
            self.items(wanted, sockets)?;
        }
        if self.ready.as_ref() != Some(&answering) {
            self.send(&ToEdge::Ready(answering.clone()), &[])?;
            self.ready = Some(answering);
        }
        Ok(())
    }

    fn items(&mut self, wanted: &Items, sockets: &BTreeMap<Id, (IpAddr, [TcpListener; 2])>) -> io::Result<()> {
        let mut news = false;
        for id in self.sent.keys().filter(|id| !wanted.contains_key(id)).copied().collect::<Vec<_>>() {
            self.send(&ToEdge::Drop(id), &[])?;
            self.sent.remove(&id);
            news = true;
        }
        for (id, item) in wanted {
            let text = serde_json::to_vec(item)?;
            if self.sent.get(id) == Some(&text) {
                continue;
            }
            let with = if let ItemId::Gateway(g) = id { sockets.get(g).map(|(_, s)| s) } else { None };
            let fds: Vec<_> = with.into_iter().flatten().map(AsFd::as_fd).collect();
            self.send(&ToEdge::Put(item.clone()), &fds)?;
            self.sent.insert(*id, text);
            news = true;
        }
        if news || !self.acted {
            self.send(&ToEdge::Act, &[])?;
            self.acted = true;
        }
        Ok(())
    }

    /// `fds`: two at most.
    fn send(&mut self, message: &ToEdge, fds: &[BorrowedFd<'_>]) -> io::Result<()> {
        let frame = encode(message).map_err(io::Error::other)?;
        let mut sent = 0;
        if !fds.is_empty() {
            let mut room = [MaybeUninit::uninit(); rustix::cmsg_space!(ScmRights(2))];
            let mut control = SendAncillaryBuffer::new(&mut room);
            if !control.push(SendAncillaryMessage::ScmRights(fds)) {
                return Err(io::Error::other("no room for its sockets"));
            }
            sent = sendmsg(&self.stream, &[IoSlice::new(&frame)], &mut control, SendFlags::NOSIGNAL)?;
        }
        self.stream.write_all(&frame[sent..])
    }
}

/// The items of a set that a gateway serves.
pub fn served(item: &Item) -> Option<EdgeItem> {
    match item {
        Item::Gateway(g) => Some(EdgeItem::Gateway(g.clone())),
        Item::Route(r) => Some(EdgeItem::Route(r.clone())),
        Item::Certificate(c) => Some(EdgeItem::Certificate(c.clone())),
        Item::SignIn(s) => Some(EdgeItem::SignIn(s.clone())),
        Item::LiveSignIn(l) => Some(EdgeItem::LiveSignIn(l.clone())),
        Item::Instance(_) | Item::Call(_) | Item::Volume(_) | Item::SecretVersion(_) => None,
    }
}
