//! The resolver's program, `ng-edge resolve`, on a node that has something to run: started with no
//! privilege, given its two sockets and the names it may answer, and started again when it ends.
//!
//! The agent keeps its own copies of the sockets, so a question asked while the program starts again
//! waits, but for one that came in the moment before the agent saw it end; and the program outlives the
//! agent. It reads what strangers write, so each connection of it
//! gets sockets that no program had before: one that was taken leaves nothing to the next. New ones
//! are opened beside those before (`SO_REUSEPORT`, which the kernel grants to one user alone), so the
//! port is never closed in between, nor when another agent begins. The rules let instances
//! ask on that port only while it is held here.
//!
//! Before the program answers with an address, the agent opens that address to the instance that asked,
//! and to no other.
//!
//! This thread also sees to what else on the machine decides about the network: its name servers, rules
//! of other programs that drop what instances send, and whether ours are still there.

use crate::confined::{self, Came, Program, RESOLVER};
use crate::node::Node;
use crate::reach;
use crate::wake::Waker;
use ng_model::Id;
use ng_nodeproto::frame::decode;
use ng_nodeproto::local::{FromResolver, Lookups, ToResolver};
use ng_nodeproto::v1::Fault;
use ng_nodenet::Watch;
use ng_sandbox::group;
use rustix::net::{AddressFamily, SocketFlags, SocketType, bind, listen, socket_with, sockopt};
use std::collections::BTreeMap;
use std::io::{self, ErrorKind};
use std::net::{Ipv6Addr, SocketAddr, SocketAddrV6};
use std::num::NonZeroU32;
use std::os::fd::{AsFd, OwnedFd};
use std::sync::Arc;
use std::time::{Duration, Instant};

const PROGRAM: Program<1> = Program {
    name: "the resolver",
    group: "resolver",
    user: RESOLVER,
    args: &["resolve", "--socket", "agent.sock"],
    sockets: ["agent.sock"],
    memory: 64 << 20,
    processes: 16,
    weight: NonZeroU32::new(100).expect("not zero"),
    files: 1024,
    again_first: Duration::from_millis(100),
};
const PORT: u16 = 53;
/// Between two looks at a program that has not dialed yet, and two tries to open the port.
const LOOK: Duration = Duration::from_secs(1);
/// Between two looks at the machine's name servers, and at the rules of others.
const LOOK_AROUND: Duration = Duration::from_secs(10);
const LOOK_AT_RULES: Duration = Duration::from_secs(120);

/// What the link's thread has of it.
pub struct Resolver {
    waker: Waker,
}

impl Resolver {
    pub fn start(node: Arc<Node>, waker: Waker) -> Result<Resolver, String> {
        let mut keeper = Keeper {
            program: confined::Keeper::new(PROGRAM, node.dirs.clone()),
            node,
            waker: waker.clone(),
            told: Told::default(),
            sockets: None,
            closed: String::new(),
            servers: reach::servers(),
            looked: Instant::now(),
            rules_at: Instant::now(),
            others: Vec::new(),
            watch: Watch::new().map_err(|e| format!("a watch of the machine's rules: {e}"))?,
            unsettled: false,
        };
        let run = move || {
            loop {
                if let Err(e) = keeper.turn() {
                    eprintln!("ng-agent: the resolver's thread: {e}");
                    std::thread::sleep(LOOK);
                }
            }
        };
        std::thread::Builder::new().name("resolver".to_owned()).stack_size(256 << 10).spawn(run).map_err(|e| format!("a thread: {e}"))?;
        Ok(Resolver { waker })
    }

    /// Whether one runs, of this agent or of an earlier one.
    pub fn runs() -> bool {
        group::is_populated(PROGRAM.group)
    }

    /// Ends the program now, on a machine that is no node any more.
    pub fn end(&self) -> io::Result<()> {
        self.waker.wake();
        group::end(PROGRAM.group)
    }
}

/// What the program was told on its connection.
#[derive(Default)]
struct Told {
    /// Whether the sockets went with it, and the name servers.
    servers: Option<(bool, Vec<SocketAddr>)>,
    /// Each instance's names, as they were sent.
    sent: BTreeMap<Id, Vec<u8>>,
}

/// Its port, for datagrams and for connections.
struct Sockets {
    at: Ipv6Addr,
    udp: OwnedFd,
    tcp: OwnedFd,
    /// A program has them.
    given: bool,
}

impl Sockets {
    fn open(at: Ipv6Addr) -> io::Result<Sockets> {
        let one = |kind| {
            let socket = socket_with(AddressFamily::INET6, kind, SocketFlags::CLOEXEC, None)?;
            sockopt::set_socket_reuseport(&socket, true)?;
            sockopt::set_socket_reuseaddr(&socket, kind == SocketType::STREAM)?;
            bind(&socket, &SocketAddrV6::new(at, PORT, 0, 0))?;
            Ok::<_, io::Error>(socket)
        };
        let (udp, tcp) = (one(SocketType::DGRAM)?, one(SocketType::STREAM)?);
        listen(&tcp, 128)?;
        Ok(Sockets { at, udp, tcp, given: false })
    }
}

struct Keeper {
    node: Arc<Node>,
    waker: Waker,
    program: confined::Keeper<1>,
    told: Told,
    sockets: Option<Sockets>,
    /// Why that could not be opened, as last said.
    closed: String,
    servers: Vec<SocketAddr>,
    looked: Instant,
    rules_at: Instant,
    /// The chains of other programs that drop, as last said.
    others: Vec<String>,
    watch: Watch,
    /// The rules are not as they should be: this thread tried, and tries again.
    unsettled: bool,
}

impl Keeper {
    /// Does what there is to do, and waits for the next. A resolver that cannot be started keeps nobody
    /// from hearing that the rules are gone.
    fn turn(&mut self) -> Result<(), String> {
        let lookups = self.node.lookups();
        let runs = lookups.is_some() || self.unsettled;
        self.look_around();
        let done = if let Some((address, names)) = lookups { self.serve(address, names) } else { self.end() };
        if let Err(e) = &done {
            eprintln!("ng-agent: the resolver: {e}");
            self.program.hang_up();
        }

        let quiet = self.program.is_connected(0) && self.told.servers.is_some() && self.sockets.is_some();
        let again = if done.is_err() || self.unsettled { LOOK } else if quiet { LOOK_AROUND } else { LOOK.min(self.program.pause()) };
        let (rules, came) = self.program.wait(&self.waker, Some(&self.watch), (runs || done.is_err()).then(|| Instant::now() + again))?;
        if rules && self.watch.is_gone().map_err(|e| format!("the machine's rules: {e:?}"))? {
            let done = self.node.is_open();
            self.settled(done);
        }
        for one in came {
            match one {
                Came::Connected(_) => self.told = Told::default(),
                Came::Said(_, payload) => {
                    if let Err(e) = self.hear(&payload) {
                        self.program.cut(0, &e);
                    }
                }
            }
        }
        Ok(())
    }

    /// With nothing to run on this node, no program runs and no port is open.
    fn end(&mut self) -> Result<(), String> {
        self.sockets = None;
        self.admit();
        self.program.end()
    }

    fn settled(&mut self, done: Result<(), Fault>) {
        if let Err(e) = &done {
            eprintln!("ng-agent: the node's rules are not in place: {e:?}; it is tried again");
        }
        self.unsettled = done.is_err();
    }

    fn look_around(&mut self) {
        if self.looked.elapsed() >= LOOK_AROUND {
            self.looked = Instant::now();
            self.servers = reach::servers();
            self.unsettled |= self.node.servers_are(&self.servers);
        }
        if self.unsettled {
            let done = self.node.settle();
            self.settled(done);
        }
        if self.rules_at <= Instant::now() {
            self.rules_at = Instant::now() + LOOK_AT_RULES;
            match ng_nodenet::others_that_drop() {
                Ok(found) if found != self.others => {
                    for chain in &found {
                        eprintln!("ng-agent: another program's rules, {chain}, drop what they do not name: calls and destinations that this node allows may not get through them");
                    }
                    self.others = found;
                }
                Ok(_) => {}
                Err(e) => eprintln!("ng-agent: the rules of other programs: {e:?}"),
            }
        }
    }

    fn serve(&mut self, address: Ipv6Addr, names: Vec<Lookups>) -> Result<(), String> {
        // First: what is asked before the new sockets are there is lost with those of a program that ended.
        self.open(address);
        self.program.run()?;
        if self.program.is_connected(0)
            && let Err(e) = self.tell(names)
        {
            self.program.cut(0, &e);
        }
        Ok(())
    }

    /// The rules follow what is held here.
    fn admit(&mut self) {
        if let Err(e) = self.node.resolves(self.sockets.is_some()) {
            self.settled(Err(e));
        }
    }

    /// Opens the port, unless it is, and anew once the program that has it hung up.
    fn open(&mut self, address: Ipv6Addr) {
        let theirs = self.program.is_connected(0) && self.told.servers.is_some();
        if self.sockets.as_ref().is_some_and(|s| s.at == address && (!s.given || theirs)) {
            return;
        }
        // Those before are closed once these are there.
        let new = Sockets::open(address);
        self.sockets = None;
        match new {
            Ok(new) => {
                self.sockets = Some(new);
                self.closed.clear();
                // It is told of them.
                self.told.servers = None;
            }
            // The node's network is not made yet.
            Err(e) if e.kind() == ErrorKind::AddrNotAvailable => {}
            Err(e) => {
                let why = format!("port {PORT} of {address}: {e}");
                if why != self.closed {
                    eprintln!("ng-agent: no name outside the cluster can be looked up here: {why}");
                    self.closed = why;
                }
            }
        }
        self.admit();
    }

    /// Does what it asks for.
    fn hear(&mut self, payload: &[u8]) -> Result<(), String> {
        let FromResolver::Open { ask, instance, name, addresses, for_ms } = decode(payload).map_err(|e| e.to_string())?;
        let addresses = match self.node.open(instance, &name, &addresses, Duration::from_millis(for_ms.into())) {
            Ok(may) => {
                if may.is_empty() && !addresses.is_empty() {
                    eprintln!("ng-agent: {name} is at {addresses:?}, where an instance that declares only the name does not get: it is told of no address");
                }
                Some(may)
            }
            Err(e) => {
                eprintln!("ng-agent: the addresses of {name} are not open: {e:?}");
                None
            }
        };
        self.program.send(0, &ToResolver::Opened { ask, addresses }, &[]).map_err(|e| e.to_string())
    }

    /// Tells it what is not on this connection yet. It holds from one message on, at once.
    fn tell(&mut self, names: Vec<Lookups>) -> io::Result<()> {
        let (program, told, mut news) = (&mut self.program, &mut self.told, false);
        if told.servers.as_ref().is_none_or(|(_, s)| *s != self.servers) {
            let has_them = told.servers.as_ref().is_some_and(|(with, _)| *with);
            let with = self.sockets.as_mut().filter(|_| !has_them);
            let fds = with.map(|s| {
                // Also when they do not arrive whole.
                s.given = true;
                [s.udp.as_fd(), s.tcp.as_fd()]
            });
            program.send(0, &ToResolver::Servers(self.servers.clone()), fds.as_ref().map_or(&[], |f| f.as_slice()))?;
            told.servers = Some((self.sockets.is_some(), self.servers.clone()));
            news = true;
        }
        let gone: Vec<Id> = told.sent.keys().filter(|id| names.iter().all(|n| n.instance != **id)).copied().collect();
        for id in gone {
            program.send(0, &ToResolver::Drop(id), &[])?;
            told.sent.remove(&id);
            news = true;
        }
        for one in names {
            let (id, text) = (one.instance, serde_json::to_vec(&one)?);
            if told.sent.get(&id) != Some(&text) {
                program.send(0, &ToResolver::Put(one), &[])?;
                told.sent.insert(id, text);
                news = true;
            }
        }
        if news { program.send(0, &ToResolver::Act, &[]) } else { Ok(()) }
    }
}
