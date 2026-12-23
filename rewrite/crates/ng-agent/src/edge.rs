//! The gateway's program, `ng-edge gateway`, on a node that has a gateway or an instance with a port
//! on IPv4 alone, which it relays: started with no privilege, given its listening sockets and what to
//! serve, and started again when it ends.
//!
//! The agent opens the ports and keeps its own copies of the sockets, so a connection made while
//! the program starts again waits. The program outlives the agent. One that starts finds it at
//! work: it cannot open the ports a second time, sends what to serve without sockets, and the
//! program goes on with those it has.
//!
//! It dials two sockets, one for the gateway and one for the relay, so that the relay can become a
//! process of its own with no message changed.

use crate::confined::{self, Came, EDGE, Program};
use crate::node::{Node, Relays};
use crate::wake::Waker;
use ng_model::Id;
use ng_nodenet::RELAY as RELAY_PORT;
use ng_nodeproto::bounded::Detail;
use ng_nodeproto::frame::decode;
use ng_nodeproto::local::{EdgeItem, FromEdge, FromRelay, Relay, Serves, ToEdge, ToRelay};
use ng_nodeproto::v1::{Exchanged, Fault, GatewayPhase, GatewayState, Item, ItemId, Reason};
use ng_sandbox::group;
use rustix::net::listen;
use std::collections::BTreeMap;
use std::io;
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr, TcpListener};
use std::num::{NonZeroU16, NonZeroU32};
use std::os::fd::{AsFd, BorrowedFd};
use std::sync::{Arc, Mutex, PoisonError};
use std::time::{Duration, Instant};

const PROGRAM: Program<2> = Program {
    name: "the gateway",
    group: "edge",
    user: EDGE,
    args: &["gateway", "--socket", "agent.sock", "--relay", "relay.sock"],
    sockets: ["agent.sock", "relay.sock"],
    // What 10,000 connections need, and as much again.
    memory: 256 << 20,
    processes: 64,
    weight: NonZeroU32::new(200).expect("not zero"),
    // What `ng-edge` asks for, and some.
    files: 32_768,
    again_first: Duration::from_secs(1),
};
/// The places of its sockets.
const GATEWAY: usize = 0;
const RELAY: usize = 1;
/// Between two looks at a program that has not dialed yet, and two tries to open a port.
const LOOK: Duration = Duration::from_secs(1);
const PORTS: [u16; 2] = [443, 80];
/// Of a node's addresses, how many are told of a gateway whose address is none of them.
const ADDRESSES: usize = 16;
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
            program: confined::Keeper::new(PROGRAM, node.dirs.clone()),
            node,
            waker: waker.clone(),
            wanted: Arc::clone(&wanted),
            told: Told::default(),
            told_relay: ToldRelay::default(),
            sockets: BTreeMap::new(),
            closed: BTreeMap::new(),
            relay: None,
            no_relay: None,
            said: Vec::new(),
            says: Serves { gateways: Vec::new(), signed_out: Vec::new() },
        };
        std::thread::Builder::new()
            .name("gateway".to_owned())
            .stack_size(256 << 10)
            .spawn(move || {
                loop {
                    if let Err(e) = keeper.turn() {
                        eprintln!("ng-agent: the gateway: {e}");
                        keeper.program.hang_up();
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
        group::end(PROGRAM.group)
    }
}

/// What the gateway was told on its connection.
#[derive(Default)]
struct Told {
    /// Each item as it was sent.
    sent: BTreeMap<ItemId, Vec<u8>>,
    ready: Option<Vec<Id>>,
    acted: bool,
}

/// What the relay was told on its own.
#[derive(Default)]
struct ToldRelay {
    relays: Option<Vec<Relay>>,
    /// Its socket went with them.
    has_socket: bool,
}

struct Keeper {
    node: Arc<Node>,
    waker: Waker,
    wanted: Wanted,
    program: confined::Keeper<2>,
    told: Told,
    told_relay: ToldRelay,
    /// The ports of each gateway, with its address.
    sockets: BTreeMap<Id, (IpAddr, [TcpListener; 2])>,
    /// Why the ports of a gateway could not be opened, and when that was tried.
    closed: BTreeMap<Id, (Instant, Fault)>,
    /// The relay's port, at the node's address. It is kept for as long as the program runs.
    relay: Option<(Ipv6Addr, TcpListener)>,
    /// Why that could not be opened, and when it was tried.
    no_relay: Option<(Instant, String)>,
    /// What the gateway last said of itself, as it came.
    said: Vec<u8>,
    /// And what of it the node was told, but for why ports are not open.
    says: Serves,
}

/// Opens a gateway's port, or says why it cannot be.
fn bind(address: IpAddr, port: u16) -> Result<TcpListener, Fault> {
    TcpListener::bind((address, port)).map_err(|e| {
        let reason = match (e.kind(), NonZeroU16::new(port)) {
            (io::ErrorKind::AddrNotAvailable, _) => Reason::AddressMissing { addresses: addresses() },
            (io::ErrorKind::AddrInUse, Some(port)) => Reason::PortTaken { port },
            _ => Reason::Internal,
        };
        Fault { reason, detail: Some(Detail::new(&format!("port {port} of {address}: {e}"))) }
    })
}

/// The addresses of this node that a gateway could be declared at, as the kernel lists them. Those
/// that the agent gave it for the instances here (`ng-nodenet`) are none.
fn addresses() -> Vec<IpAddr> {
    let read = |file: &str| std::fs::read_to_string(file).unwrap_or_default();
    let mut all: Vec<IpAddr> = v4(&read("/proc/net/fib_trie")).into_iter().map(IpAddr::V4).chain(v6(&read("/proc/net/if_inet6")).into_iter().map(IpAddr::V6)).collect();
    all.sort();
    all.dedup();
    all.truncate(ADDRESSES);
    all
}

/// The routing table names each address, and on the line below it that the address is the node's own.
fn v4(table: &str) -> Vec<Ipv4Addr> {
    let (mut out, mut last) = (Vec::new(), None);
    for line in table.lines().map(str::trim) {
        if let Some(address) = line.strip_prefix("|-- ") {
            last = address.parse::<Ipv4Addr>().ok();
        } else if line == "/32 host LOCAL" {
            out.extend(last.filter(|a| !a.is_loopback() && !a.is_link_local() && !matches!(a.octets(), [198, 18 | 19, ..])));
        }
    }
    out
}

/// One address a line, in hex, and its link at the end.
fn v6(table: &str) -> Vec<Ipv6Addr> {
    let all = table.lines().filter(|line| !line.ends_with(" nextgen0")).filter_map(|line| u128::from_str_radix(line.split_whitespace().next()?, 16).ok()).map(Ipv6Addr::from);
    all.filter(|a| !a.is_loopback() && !a.is_unicast_link_local()).collect()
}

impl Keeper {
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

        // While it is connected, all that can happen wakes this thread.
        let connected = [GATEWAY, RELAY].iter().all(|n| self.program.is_connected(*n));
        let quiet = connected && self.closed.is_empty() && self.no_relay.is_none();
        let (_, came) = self.program.wait(&self.waker, None, (!quiet).then(|| Instant::now() + LOOK))?;
        for one in came {
            let (from, heard) = match one {
                Came::Connected(GATEWAY) => {
                    self.told = Told::default();
                    continue;
                }
                Came::Connected(_) => {
                    self.told_relay = ToldRelay::default();
                    continue;
                }
                Came::Said(GATEWAY, payload) => (GATEWAY, self.hear(payload)),
                Came::Said(other, payload) => (other, self.hear_relay(&payload)),
            };
            if let Err(e) = heard {
                self.program.cut(from, &e);
            }
        }
        Ok(())
    }

    /// With no gateway on this node and nothing to relay, no program runs and no port is open.
    fn end(&mut self) -> Result<(), String> {
        self.sockets.clear();
        self.closed.clear();
        (self.relay, self.no_relay) = (None, None);
        self.node.relay_is(true);
        self.program.end()?;
        if !std::mem::take(&mut self.said).is_empty() {
            self.says = Serves { gateways: Vec::new(), signed_out: Vec::new() };
            self.node.gateway_says(Vec::new(), Vec::new());
        }
        Ok(())
    }

    /// `wanted`: none has come yet, so the gateways stay as they are.
    fn serve(&mut self, wanted: Option<&Items>, relays: Relays) -> Result<(), String> {
        self.program.run()?;
        if let Some(wanted) = wanted {
            self.open(wanted);
        }
        let relays = relays.map_or_else(Vec::new, |(address, relays)| {
            self.open_relay(address);
            relays
        });
        if self.program.is_connected(RELAY)
            && let Err(e) = self.tell_relay(relays)
        {
            self.program.cut(RELAY, &e);
        }
        if self.program.is_connected(GATEWAY)
            && let Err(e) = self.tell(wanted)
        {
            self.program.cut(GATEWAY, &e);
        }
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
            match PORTS.map(|port| bind(address, port)) {
                [Ok(https), Ok(http)] => {
                    self.sockets.insert(id, (address, [https, http]));
                    self.closed.remove(&id);
                    // It is told of the gateway again, with them.
                    self.told.sent.remove(&ItemId::Gateway(id));
                }
                [Err(why), _] | [_, Err(why)] => {
                    let other = self.closed.get(&id).is_none_or(|(_, was)| was.reason != why.reason);
                    self.closed.insert(id, (Instant::now(), why));
                    // The program has no sockets, as before, and says nothing new.
                    if other {
                        self.tell_node();
                    }
                }
            }
        }
    }

    /// Opens the relay's port, if it is not. An earlier agent's program has it open.
    fn open_relay(&mut self, address: Ipv6Addr) {
        if self.relay.as_ref().is_some_and(|(at, _)| *at == address) || self.no_relay.as_ref().is_some_and(|(then, _)| then.elapsed() < LOOK) {
            return;
        }
        let socket = TcpListener::bind((address, RELAY_PORT)).and_then(|s| Ok(listen(&s, WAITING).map(|()| s)?));
        match socket {
            Ok(socket) => {
                (self.relay, self.no_relay) = (Some((address, socket)), None);
                self.told_relay.has_socket = false;
            }
            Err(e) => self.no_relay = Some((Instant::now(), format!("port {RELAY_PORT} of {address}: {e}"))),
        }
    }

    /// Reads what the gateway says of itself.
    fn hear(&mut self, payload: Vec<u8>) -> Result<(), String> {
        if payload == self.said {
            return Ok(());
        }
        let serves = match decode(&payload).map_err(|e| e.to_string())? {
            FromEdge::Says(serves) => serves,
            FromEdge::Exchange(asked) => {
                let said = Exchanged::No(Fault::not_built());
                return self.program.send(GATEWAY, &ToEdge::Exchanged { ask: asked.ask, said }, &[]).map_err(|e| e.to_string());
            }
        };
        self.said = payload;
        // Serving on what an earlier agent opened: there is nothing to try again.
        for g in serves.gateways.iter().filter(|g| matches!(g.phase, GatewayPhase::Serving)) {
            self.closed.remove(&g.gateway);
        }
        self.says = serves;
        self.tell_node();
        Ok(())
    }

    /// Tells the node what its gateways say. One without sockets says no more than that, and only the
    /// agent knows why.
    fn tell_node(&self) {
        let Serves { gateways, signed_out } = self.says.clone();
        let state = |g: GatewayState| match self.closed.get(&g.gateway) {
            Some((_, why)) if matches!(g.phase, GatewayPhase::Failed(_)) => GatewayState { gateway: g.gateway, phase: GatewayPhase::Failed(why.clone()) },
            Some(_) | None => g,
        };
        self.node.gateway_says(gateways.into_iter().map(state).collect(), signed_out);
    }

    /// Reads whether the relay has its socket.
    fn hear_relay(&mut self, payload: &[u8]) -> Result<(), String> {
        let FromRelay { serves } = decode(payload).map_err(|e| e.to_string())?;
        let why = self.no_relay.as_ref().filter(|_| !serves);
        if let Some((_, why)) = why {
            eprintln!("ng-agent: no port on IPv4 alone can be reached: {why}");
        }
        self.node.relay_is(why.is_none());
        Ok(())
    }

    /// Tells the relay what it takes, which holds at once.
    fn tell_relay(&mut self, relays: Vec<Relay>) -> io::Result<()> {
        let with = self.relay.as_ref().map(|(_, socket)| socket).filter(|_| !self.told_relay.has_socket);
        if with.is_some() || self.told_relay.relays.as_ref() != Some(&relays) {
            let fds: Vec<_> = with.iter().map(|s| s.as_fd()).collect();
            self.program.send(RELAY, &ToRelay::Relays(relays.clone()), &fds)?;
            self.told_relay.has_socket |= with.is_some();
            self.told_relay.relays = Some(relays);
        }
        Ok(())
    }

    /// Tells the gateway what is not on this connection yet. It holds from one message on, at once.
    fn tell(&mut self, wanted: Option<&Items>) -> io::Result<()> {
        if let Some(wanted) = wanted {
            self.items(wanted)?;
        }
        let answering = self.node.answering();
        if self.told.ready.as_ref() != Some(&answering) {
            self.program.send(GATEWAY, &ToEdge::Ready(answering.clone()), &[])?;
            self.told.ready = Some(answering);
        }
        Ok(())
    }

    fn items(&mut self, wanted: &Items) -> io::Result<()> {
        let (told, mut news) = (&mut self.told, false);
        for id in told.sent.keys().filter(|id| !wanted.contains_key(id)).copied().collect::<Vec<_>>() {
            self.program.send(GATEWAY, &ToEdge::Drop(id), &[])?;
            told.sent.remove(&id);
            news = true;
        }
        for (id, item) in wanted {
            let text = serde_json::to_vec(item)?;
            if told.sent.get(id) == Some(&text) {
                continue;
            }
            let with = if let ItemId::Gateway(g) = id { self.sockets.get(g).map(|(_, s)| s) } else { None };
            let fds: Vec<BorrowedFd<'_>> = with.into_iter().flatten().map(AsFd::as_fd).collect();
            self.program.send(GATEWAY, &ToEdge::Put(item.clone()), &fds)?;
            told.sent.insert(*id, text);
            news = true;
        }
        if news || !told.acted {
            self.program.send(GATEWAY, &ToEdge::Act, &[])?;
            told.acted = true;
        }
        Ok(())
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

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_nodes_addresses_are_those_it_has_itself() {
        let table = "Main:
  +-- 0.0.0.0/0 3 0 5
     |-- 0.0.0.0
        /0 universe UNICAST
     +-- 192.0.2.0/24 2 0 2
        |-- 192.0.2.0
           /24 link UNICAST
Local:
  +-- 0.0.0.0/0 3 0 5
     |-- 127.0.0.1
        /32 host LOCAL
     |-- 192.0.2.7
        /32 host LOCAL
     |-- 192.0.2.255
        /32 link BROADCAST
     |-- 198.18.255.254
        /32 host LOCAL
";
        assert_eq!(v4(table), [Ipv4Addr::new(192, 0, 2, 7)]);
        let table = "00000000000000000000000000000001 01 80 10 80       lo
fe800000000000000000000000000007 02 40 20 80     eth0
20010db8000000000000000000000007 02 40 00 00     eth0
fd000000000000000000000000000007 03 80 00 80 nextgen0
";
        assert_eq!(v6(table), [Ipv6Addr::new(0x2001, 0xdb8, 0, 0, 0, 0, 0, 7)]);
    }
}
