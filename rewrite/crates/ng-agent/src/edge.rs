//! The gateway's program, `ng-edge gateway`, on a node that has a gateway: started with no privilege,
//! given its listening sockets and what to serve, and started again when it ends.
//!
//! The agent opens the ports and keeps its own copies of the sockets, so a connection made while
//! the program starts again waits. The program outlives the agent. One that starts finds it at
//! work: it cannot open the ports a second time, sends what to serve without sockets, and the
//! program goes on with those it has.

use crate::confined::{self, Came, EDGE, Program};
use crate::node::Node;
use crate::relay::Relayer;
use crate::wake::Waker;
use ng_model::Id;
use ng_nodeproto::bounded::Detail;
use ng_nodeproto::frame::decode;
use ng_nodeproto::local::{EdgeItem, FromEdge, Serves, ToEdge};
use ng_nodeproto::v1::{Exchange, Exchanged, Fault, GatewayPhase, GatewayState, Item, ItemId, Reason};
use ng_sandbox::group;
use std::collections::{BTreeMap, BTreeSet};
use std::io;
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr, TcpListener};
use std::num::{NonZeroU16, NonZeroU32};
use std::os::fd::{AsFd, BorrowedFd};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::{Duration, Instant};

const PROGRAM: Program = Program {
    name: "the gateway",
    group: "edge",
    user: EDGE,
    role: "gateway",
    // What 10,000 connections need, and as much again.
    memory: 256 << 20,
    processes: 64,
    weight: NonZeroU32::new(200).expect("not zero"),
    // What `ng-edge` asks for, and some.
    files: 32_768,
    again_first: Duration::from_secs(1),
};
/// Between two looks at a program that has not dialed yet, and two tries to open a port.
const LOOK: Duration = Duration::from_secs(1);
const PORTS: [u16; 2] = [443, 80];
/// Of a node's addresses, how many are told of a gateway whose address is none of them.
const ADDRESSES: usize = 16;

type Items = BTreeMap<ItemId, EdgeItem>;
/// None: no set has come yet, and a program that an earlier agent started goes on as it is.
type Wanted = Arc<Mutex<Option<Arc<Items>>>>;

/// How many sign-ins by an identity provider are at the control plane at once, and for how long one is
/// waited for.
const EXCHANGES: usize = 64;
const EXCHANGE_WITHIN: Duration = Duration::from_secs(30);

/// The sign-ins that the gateway has exchanged at a provider, on their way to the control plane and
/// back. Each has a number of the agent's own there, never used again: a gateway that starts again
/// counts from the start, and an answer to the one before must not reach another's browser.
#[derive(Default)]
struct Asks {
    /// None: there is no session, and none is taken.
    out: Option<Vec<Exchange>>,
    last: u64,
    /// By that number: the gateway's own, and since when.
    waits: BTreeMap<u64, (u64, Instant)>,
    /// By the gateway's number.
    back: Vec<(u64, Exchanged)>,
}

impl Asks {
    /// Takes one, or says at once why not.
    fn ask(&mut self, mut asked: Exchange, serves: bool) {
        self.waits.retain(|_, (_, since)| since.elapsed() < EXCHANGE_WITHIN);
        let no = match &self.out {
            _ if !serves => "that gateway is not served here",
            None => "the control plane cannot be reached from here",
            Some(_) if self.waits.len() >= EXCHANGES => "too many sign-ins are under way here; try again in a moment",
            Some(_) => "",
        };
        if let Some(out) = self.out.as_mut().filter(|_| no.is_empty()) {
            self.last += 1;
            self.waits.insert(self.last, (asked.ask, Instant::now()));
            asked.ask = self.last;
            out.push(asked);
        } else {
            self.back.push((asked.ask, Exchanged::No(Fault::internal(no))));
        }
    }

    /// One that is waited for no longer is let go of.
    fn answer(&mut self, ask: u64, said: Exchanged) {
        if let Some((theirs, _)) = self.waits.remove(&ask) {
            self.back.push((theirs, said));
        }
    }

    /// What was asked in the session before has no answer any more.
    fn session(&mut self, is: bool) {
        self.out = is.then(Vec::new);
        for (theirs, _) in std::mem::take(&mut self.waits).into_values() {
            self.back.push((theirs, Exchanged::No(Fault::internal("the control plane went away meanwhile"))));
        }
    }

    /// The gateway is another process, which waits for nothing yet.
    fn forget(&mut self) {
        self.waits.clear();
        self.back.clear();
    }
}

/// What the link's thread has of the gateway and of the relay.
pub struct Edge {
    wanted: Wanted,
    asks: Arc<Mutex<Asks>>,
    waker: Waker,
    relay: Relayer,
}

fn locked(asks: &Mutex<Asks>) -> MutexGuard<'_, Asks> {
    asks.lock().unwrap_or_else(PoisonError::into_inner)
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
    pub fn start(node: Arc<Node>, waker: Waker, relay: Relayer) -> Result<Edge, String> {
        let (wanted, asks) = (Wanted::default(), Arc::<Mutex<Asks>>::default());
        let mut keeper = Keeper {
            program: confined::Keeper::new(PROGRAM, node.dirs.clone()),
            node,
            waker: waker.clone(),
            wanted: Arc::clone(&wanted),
            asks: Arc::clone(&asks),
            told: Told::default(),
            sockets: BTreeMap::new(),
            closed: BTreeMap::new(),
            said: Vec::new(),
            says: Says::default(),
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
        Ok(Edge { wanted, asks, waker, relay })
    }

    /// Whether there is a session, in which the control plane can be asked.
    pub fn in_session(&self, is: bool) {
        locked(&self.asks).session(is);
        self.waker.wake();
    }

    /// What the gateway wants exchanged at a provider, to be sent.
    pub fn asks(&self) -> Vec<Exchange> {
        locked(&self.asks).out.as_mut().map(std::mem::take).unwrap_or_default()
    }

    pub fn answer(&self, ask: u64, said: Exchanged) {
        locked(&self.asks).answer(ask, said);
        self.waker.wake();
    }

    /// What the gateways of this node serve from now on. With no gateway among them, none runs.
    pub fn want(&self, items: Vec<EdgeItem>) {
        let items = Arc::new(items.into_iter().map(|i| (name(&i), i)).collect());
        *self.wanted.lock().unwrap_or_else(PoisonError::into_inner) = Some(items);
        self.waker.wake();
    }

    /// Ends both programs now, on a machine that is no node any more.
    pub fn end(&self) -> io::Result<()> {
        self.want(Vec::new());
        group::end(PROGRAM.group)?;
        self.relay.end()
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

struct Keeper {
    node: Arc<Node>,
    waker: Waker,
    wanted: Wanted,
    asks: Arc<Mutex<Asks>>,
    program: confined::Keeper,
    told: Told,
    /// The ports of each gateway, with its address.
    sockets: BTreeMap<Id, (IpAddr, [TcpListener; 2])>,
    /// Why the ports of a gateway could not be opened, and when that was tried.
    closed: BTreeMap<Id, (Instant, Fault)>,
    /// What the gateway last said of itself, as it came.
    said: Vec<u8>,
    /// And what of it the node was told, but for why ports are not open.
    says: Says,
}

/// What the gateway said, of what it was sent and of nothing else. It reads what strangers send, and the
/// node's report has room for no more: with whatever it names in there, one that was taken could make
/// that report too long to be sent, and so cut its node off.
#[derive(Default)]
struct Says {
    gateways: BTreeMap<Id, GatewayPhase>,
    /// Kept for as long as the set has the sign-in, so that it stays ended when the program starts again.
    signed_out: BTreeSet<Id>,
}

impl Says {
    fn hear(&mut self, said: Serves, wanted: &Items) {
        let gateways = said.gateways.into_iter().filter(|g| wanted.contains_key(&ItemId::Gateway(g.gateway)));
        // A fault's reason can hold a list. Why its ports are not open the agent knows by itself, so the
        // program has none to give.
        let phase = |phase| match phase {
            GatewayPhase::Failed(why) => GatewayPhase::Failed(Fault { reason: Reason::Internal, detail: why.detail }),
            GatewayPhase::Serving => phase,
        };
        self.gateways = gateways.map(|g| (g.gateway, phase(g.phase))).collect();
        self.signed_out.extend(said.signed_out.into_iter().filter(|id| wanted.contains_key(&ItemId::LiveSignIn(*id))));
    }

    /// Lets go of what the set does not have any more, and says whether there was any.
    fn keep(&mut self, wanted: &Items) -> bool {
        let had = self.gateways.len() + self.signed_out.len();
        self.gateways.retain(|id, _| wanted.contains_key(&ItemId::Gateway(*id)));
        self.signed_out.retain(|id| wanted.contains_key(&ItemId::LiveSignIn(*id)));
        had != self.gateways.len() + self.signed_out.len()
    }

    /// Whether an item is a sign-in that was ended here. A program that has it knows that, and one that
    /// has not would let its browser in again.
    fn ended(&self, id: &ItemId) -> bool {
        matches!(id, ItemId::LiveSignIn(id) if self.signed_out.contains(id))
    }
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
        let Some(wanted) = wanted else { return self.waker.wait(&[], None).map(|_| ()) };
        if !wanted.keys().any(|i| matches!(i, ItemId::Gateway(_))) {
            self.end()?;
            return self.waker.wait(&[], None).map(|_| ());
        }
        self.serve(&wanted)?;

        // While it is connected, all that can happen wakes this thread.
        let quiet = self.program.is_connected() && self.closed.is_empty();
        let (_, came) = self.program.wait(&self.waker, None, (!quiet).then(|| Instant::now() + LOOK))?;
        match came {
            Some(Came::Connected) => {
                self.told = Told::default();
                locked(&self.asks).forget();
            }
            Some(Came::Said(payload)) => {
                if let Err(e) = self.hear(payload, &wanted) {
                    self.program.cut(&e);
                }
            }
            None => {}
        }
        Ok(())
    }

    /// With no gateway on this node, no program runs and no port is open.
    fn end(&mut self) -> Result<(), String> {
        self.sockets.clear();
        self.closed.clear();
        self.program.end()?;
        if !std::mem::take(&mut self.said).is_empty() {
            self.says = Says::default();
            self.node.gateway_says(Vec::new(), Vec::new());
        }
        Ok(())
    }

    fn serve(&mut self, wanted: &Items) -> Result<(), String> {
        self.program.run()?;
        if self.says.keep(wanted) {
            self.tell_node();
        }
        self.open(wanted);
        if self.program.is_connected()
            && let Err(e) = self.tell(wanted)
        {
            self.program.cut(&e);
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

    /// Reads what the gateway says of itself.
    fn hear(&mut self, payload: Vec<u8>, wanted: &Items) -> Result<(), String> {
        if payload == self.said {
            return Ok(());
        }
        let serves = match decode(&payload).map_err(|e| e.to_string())? {
            FromEdge::Says(serves) => serves,
            FromEdge::Exchange(asked) => {
                let serves = wanted.contains_key(&ItemId::SignIn(asked.gateway));
                locked(&self.asks).ask(asked, serves);
                self.node.wake_link();
                return Ok(());
            }
        };
        self.said = payload;
        // Serving on what an earlier agent opened: there is nothing to try again.
        self.says.hear(serves, wanted);
        for (id, _) in self.says.gateways.iter().filter(|(_, phase)| matches!(phase, GatewayPhase::Serving)) {
            self.closed.remove(id);
        }
        self.tell_node();
        Ok(())
    }

    /// Tells the node what its gateways say. One without sockets says no more than that, and only the
    /// agent knows why.
    fn tell_node(&self) {
        let state = |(id, phase): (&Id, &GatewayPhase)| match self.closed.get(id) {
            Some((_, why)) if matches!(phase, GatewayPhase::Failed(_)) => GatewayState { gateway: *id, phase: GatewayPhase::Failed(why.clone()) },
            Some(_) | None => GatewayState { gateway: *id, phase: phase.clone() },
        };
        self.node.gateway_says(self.says.gateways.iter().map(state).collect(), self.says.signed_out.iter().copied().collect());
    }

    /// Tells the gateway what is not on this connection yet. It holds from one message on, at once.
    fn tell(&mut self, wanted: &Items) -> io::Result<()> {
        self.items(wanted)?;
        let answering = self.node.answering();
        if self.told.ready.as_ref() != Some(&answering) {
            self.program.send(&ToEdge::Ready(answering.clone()), &[])?;
            self.told.ready = Some(answering);
        }
        let back = std::mem::take(&mut locked(&self.asks).back);
        for (ask, said) in back {
            self.program.send(&ToEdge::Exchanged { ask, said }, &[])?;
        }
        Ok(())
    }

    fn items(&mut self, wanted: &Items) -> io::Result<()> {
        let (told, mut news) = (&mut self.told, false);
        for id in told.sent.keys().filter(|id| !wanted.contains_key(id)).copied().collect::<Vec<_>>() {
            self.program.send(&ToEdge::Drop(id), &[])?;
            told.sent.remove(&id);
            news = true;
        }
        for (id, item) in wanted {
            let text = serde_json::to_vec(item)?;
            if told.sent.get(id) == Some(&text) || !told.sent.contains_key(id) && self.says.ended(id) {
                continue;
            }
            let with = if let ItemId::Gateway(g) = id { self.sockets.get(g).map(|(_, s)| s) } else { None };
            let fds: Vec<BorrowedFd<'_>> = with.into_iter().flatten().map(AsFd::as_fd).collect();
            self.program.send(&ToEdge::Put(item.clone()), &fds)?;
            told.sent.insert(*id, text);
            news = true;
        }
        if news || !told.acted {
            self.program.send(&ToEdge::Act, &[])?;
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
        Item::Instance(_) | Item::Call(_) | Item::Volume(_) | Item::SecretVersion(_) | Item::Backup(_) => None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use ng_nodeproto::bounded::Secret;
    use ng_nodeproto::v1::{Gateway, LiveSignIn};

    /// What one gateway's process asked is never answered to another's, whatever number it has.
    #[test]
    fn an_answer_goes_to_whoever_asked_or_to_nobody() {
        let secret = || vec![b'a'; 43];
        let asked = |ask| Exchange {
            ask,
            gateway: Id([1; 16]),
            provider: Id([2; 16]),
            code: Secret::new(secret()).expect("a code"),
            verifier: Secret::new(secret()).expect("a verifier"),
            nonce: Secret::new(secret()).expect("a nonce"),
        };
        let back = |a: &mut Asks| std::mem::take(&mut a.back).into_iter().map(|(ask, said)| (ask, matches!(said, Exchanged::In(_)))).collect::<Vec<_>>();
        let sent = |a: &mut Asks| a.out.as_mut().map(std::mem::take).unwrap_or_default().into_iter().map(|e| e.ask).collect::<Vec<_>>();
        let signed_in = || Exchanged::In(Id([3; 16]));
        let mut a = Asks::default();
        a.ask(asked(7), true);
        assert_eq!(back(&mut a), [(7, false)], "there is no session");
        a.session(true);
        a.ask(asked(7), false);
        assert_eq!(back(&mut a), [(7, false)], "the gateway is another node's");

        a.ask(asked(1), true);
        let first = sent(&mut a);
        a.forget();
        a.ask(asked(1), true);
        let second = sent(&mut a);
        assert_ne!(first, second);
        a.answer(first[0], signed_in());
        assert_eq!(back(&mut a), [], "another process asked that");
        a.answer(second[0], signed_in());
        a.answer(second[0], signed_in());
        assert_eq!(back(&mut a), [(1, true)], "once");

        for n in 0..=EXCHANGES as u64 {
            a.ask(asked(n), true);
        }
        assert_eq!((sent(&mut a).len(), back(&mut a)), (EXCHANGES, vec![(EXCHANGES as u64, false)]));
        a.session(false);
        assert_eq!((back(&mut a).len(), a.waits.len()), (EXCHANGES, 0));
    }

    /// A gateway that was taken names what it likes, as often as it likes. A sign-out that is true holds
    /// for the next program too, until the set has the sign-in no more.
    #[test]
    fn a_gateway_is_heard_of_what_it_was_sent_and_a_sign_out_stays() {
        let id = |n| Id([n; 16]);
        let items = |all: Vec<EdgeItem>| all.into_iter().map(|i| (name(&i), i)).collect::<Items>();
        let gateway = || EdgeItem::Gateway(Gateway { id: id(1), address: IpAddr::V4(Ipv4Addr::LOCALHOST), root: None });
        let live = |n| EdgeItem::LiveSignIn(LiveSignIn { id: id(n), person: Some(id(9)), name: "ann".into(), vouched: None, groups: Vec::new(), ends_ms: 1, code: None });
        let wanted = items(vec![gateway(), live(2), live(3)]);

        let long = || GatewayPhase::Failed(Fault { reason: Reason::AddressMissing { addresses: vec![IpAddr::V4(Ipv4Addr::LOCALHOST); 9] }, detail: None });
        let says = |n| GatewayState { gateway: id(n), phase: long() };
        let mut s = Says::default();
        s.hear(Serves { gateways: vec![says(1), says(1), says(2), says(7)], signed_out: vec![id(2), id(2), id(1), id(8)] }, &wanted);
        assert_eq!(s.gateways.keys().collect::<Vec<_>>(), [&id(1)]);
        assert!(matches!(&s.gateways[&id(1)], GatewayPhase::Failed(Fault { reason: Reason::Internal, .. })));
        assert_eq!(s.signed_out, BTreeSet::from([id(2)]));

        // The next program has not heard of it, and is not sent it.
        s.hear(Serves { gateways: Vec::new(), signed_out: Vec::new() }, &wanted);
        assert!(s.ended(&ItemId::LiveSignIn(id(2))) && !s.ended(&ItemId::LiveSignIn(id(3))));
        assert!(!s.keep(&wanted) && s.keep(&items(vec![gateway(), live(3)])));
        assert!(s.signed_out.is_empty());
    }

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
