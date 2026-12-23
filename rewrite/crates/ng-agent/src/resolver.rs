//! The resolver's program, `ng-edge resolve`, on a node that has something to run: started with no
//! privilege, given its two sockets and the names it may answer, and started again when it ends.
//!
//! As with the gateway ([`crate::edge`]), the agent keeps its own copies of the sockets, so a question
//! asked while the program starts again waits, and the program outlives the agent. Before it answers
//! with an address, the agent opens that address to the instance that asked, and to no other.
//!
//! This thread also sees to what else on the machine decides about the network: its name servers, rules
//! of other programs that drop what instances send, and whether ours are still there.

use crate::confined::{Confined, RESOLVER, folder, remove};
use crate::node::Node;
use crate::reach;
use crate::wake::Waker;
use ng_model::Id;
use ng_nodeproto::frame::{Decoder, MAX_FRAME, decode, encode};
use ng_nodeproto::local::{FromResolver, Lookups, ToResolver};
use ng_nodeproto::v1::Fault;
use ng_nodenet::Watch;
use ng_sandbox::group;
use rustix::event::PollFlags;
use rustix::net::{SendAncillaryBuffer, SendAncillaryMessage, SendFlags, sendmsg};
use std::collections::BTreeMap;
use std::fs;
use std::io::{self, ErrorKind, IoSlice, Read, Write};
use std::mem::MaybeUninit;
use std::net::{Ipv6Addr, SocketAddr, TcpListener, UdpSocket};
use std::num::NonZeroU32;
use std::os::fd::AsFd;
use std::os::unix::fs::lchown;
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::PathBuf;
use std::process::{Child, Stdio};
use std::sync::Arc;
use std::time::{Duration, Instant};

const GROUP: &str = "resolver";
const MEMORY: u64 = 64 << 20;
const PROCESSES: u32 = 16;
const FILES: u32 = 1024;
const WEIGHT: NonZeroU32 = NonZeroU32::new(100).expect("not zero");
const SOCKET: &str = "agent.sock";
const PORT: u16 = 53;
/// The program reads as it runs, so a write that waits longer has met one that does not.
const WRITE_WITHIN: Duration = Duration::from_secs(5);
/// Between two starts of a program that ends: doubling from the first to the second.
const AGAIN_FIRST: Duration = Duration::from_millis(100);
const AGAIN_LAST: Duration = Duration::from_secs(30);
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
            node,
            waker: waker.clone(),
            listener: None,
            child: None,
            link: None,
            sockets: None,
            closed: String::new(),
            start_at: Instant::now(),
            pause: AGAIN_FIRST,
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

    /// Ends the program now, on a machine that is no node any more.
    pub fn end(&self) -> io::Result<()> {
        self.waker.wake();
        group::end(GROUP)
    }
}

/// A connection of the program, and what it was told on it.
struct Link {
    stream: UnixStream,
    decoder: Decoder,
    /// Whether the sockets went with it, and the name servers.
    told: Option<(bool, Vec<SocketAddr>)>,
    /// Each instance's names, as they were sent.
    sent: BTreeMap<Id, Vec<u8>>,
}

struct Keeper {
    node: Arc<Node>,
    waker: Waker,
    listener: Option<UnixListener>,
    /// The program, if this agent started it.
    child: Option<Child>,
    link: Option<Link>,
    /// Its port, at the node's address.
    sockets: Option<(Ipv6Addr, UdpSocket, TcpListener)>,
    /// Why that could not be opened, as last said.
    closed: String,
    start_at: Instant,
    pause: Duration,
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
    fn folder(&self) -> PathBuf {
        self.node.dirs.run.join("resolver")
    }

    /// Does what there is to do, and waits for the next. A resolver that cannot be started keeps nobody
    /// from hearing that the rules are gone.
    fn turn(&mut self) -> Result<(), String> {
        let lookups = self.node.lookups();
        let runs = lookups.is_some() || self.unsettled;
        self.look_around();
        let done = if let Some((address, names)) = lookups { self.serve(address, names) } else { self.end() };
        if let Err(e) = &done {
            eprintln!("ng-agent: the resolver: {e}");
            self.link = None;
        }

        let mut others: Vec<(&dyn AsFd, PollFlags)> = vec![(&self.watch, PollFlags::IN)];
        others.extend(self.listener.as_ref().map(|l| (l as &dyn AsFd, PollFlags::IN)));
        others.extend(self.link.as_ref().map(|l| (&l.stream as &dyn AsFd, PollFlags::IN)));
        let quiet = self.link.as_ref().is_some_and(|l| l.told.is_some()) && (self.sockets.is_some() || self.child.is_none());
        let again = if done.is_err() || self.unsettled { LOOK } else if quiet { LOOK_AROUND } else { LOOK.min(self.pause) };
        let ready = self.waker.wait(&others, (runs || done.is_err()).then(|| Instant::now() + again))?;
        let is_ready = |n| ready.get(n).is_some_and(|f: &PollFlags| !f.is_empty());
        if is_ready(0) && self.watch.is_gone().map_err(|e| format!("the machine's rules: {e:?}"))? {
            let done = self.node.is_open();
            self.settled(done);
        }
        if is_ready(1) {
            self.accept()?;
        } else if is_ready(2) {
            self.hear();
        }
        Ok(())
    }

    /// With nothing to run on this node, no program runs and no port is open.
    fn end(&mut self) -> Result<(), String> {
        let words = |e: io::Error| format!("ending it: {e}");
        (self.link, self.listener, self.sockets) = (None, None, None);
        group::end(GROUP).map_err(words)?;
        if let Some(mut child) = self.child.take() {
            child.wait().map_err(words)?;
        }
        remove(&self.folder()).map_err(words)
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
        if self.listener.is_none() {
            // One that an earlier agent started dials the same path in the same folder, so the folder
            // stays as it is.
            let at = self.folder();
            if !group::is_populated(GROUP) || !at.exists() {
                group::end(GROUP).map_err(|e| format!("ending an earlier one: {e}"))?;
                folder(&at, RESOLVER).map_err(|e| format!("its folder: {e}"))?;
            }
            let path = at.join(SOCKET);
            let _ = fs::remove_file(&path);
            let listener = UnixListener::bind(&path).map_err(|e| format!("its socket: {e}"))?;
            lchown(&path, Some(RESOLVER), Some(RESOLVER)).map_err(|e| format!("its socket's owner: {e}"))?;
            self.listener = Some(listener);
        }
        if let Some(child) = &mut self.child
            && let Ok(Some(status)) = child.try_wait()
        {
            (self.child, self.link) = (None, None);
            self.start_at = Instant::now() + self.pause;
            eprintln!("ng-agent: the resolver ended: {status}; it starts again in {} ms", self.pause.as_millis());
            self.pause = (self.pause * 2).min(AGAIN_LAST);
        }
        if self.link.is_none() && self.start_at <= Instant::now() && !group::is_populated(GROUP) {
            self.start().map_err(|e| format!("starting it: {e}"))?;
        }
        self.open(address);
        if let Some(link) = &mut self.link
            && let Err(e) = link.tell(names, &self.servers, self.sockets.as_ref())
        {
            eprintln!("ng-agent: the resolver takes nothing: {e}");
            self.link = None;
        }
        Ok(())
    }

    fn start(&mut self) -> io::Result<()> {
        group::end(GROUP)?;
        let at = self.folder();
        let how = Confined {
            group: GROUP,
            user: RESOLVER,
            folder: &at,
            memory: MEMORY,
            processes: PROCESSES,
            weight: WEIGHT,
            files: FILES,
            ends_first: false,
            network: true,
            apart: Some(&self.node.dirs),
            stays: true,
        };
        // By a path in the folder it stands in: it can enter none above.
        let mut command = how.command(&self.node.dirs.programs, "ng-edge", &["resolve", "--socket", SOCKET])?;
        self.child = Some(command.stdin(Stdio::null()).stdout(Stdio::null()).spawn()?);
        Ok(())
    }

    /// Opens the port, unless it is.
    fn open(&mut self, address: Ipv6Addr) {
        if self.sockets.as_ref().is_some_and(|(at, ..)| *at == address) {
            return;
        }
        let both = UdpSocket::bind((address, PORT)).and_then(|udp| Ok((address, udp, TcpListener::bind((address, PORT))?)));
        match both {
            Ok(both) => {
                self.sockets = Some(both);
                self.closed.clear();
                // It is told of them.
                if let Some(link) = &mut self.link {
                    link.told = None;
                }
            }
            // The program that an earlier agent started has it.
            Err(_) if self.child.is_none() && group::is_populated(GROUP) => {}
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
    }

    fn accept(&mut self) -> Result<(), String> {
        let Some(listener) = &self.listener else { return Ok(()) };
        let (stream, _) = listener.accept().map_err(|e| format!("its connection: {e}"))?;
        stream.set_write_timeout(Some(WRITE_WITHIN)).and_then(|()| stream.set_read_timeout(Some(WRITE_WITHIN))).map_err(|e| e.to_string())?;
        self.link = Some(Link { stream, decoder: Decoder::new(MAX_FRAME), told: None, sent: BTreeMap::new() });
        self.pause = AGAIN_FIRST;
        Ok(())
    }

    /// Reads what it asks for, and does it.
    fn hear(&mut self) {
        let Some(link) = &mut self.link else { return };
        let read = link.stream.read(link.decoder.space()).map_err(|e| e.to_string());
        let frame = read.and_then(|n| if n == 0 { Err("it closed the connection".to_owned()) } else { link.decoder.filled(n).map_err(|e| e.to_string()) });
        let done = match frame {
            Ok(None) => return,
            Ok(Some(payload)) => decode::<FromResolver>(&payload).map_err(|e| e.to_string()).and_then(|FromResolver::Open { ask, instance, name, addresses, for_ms }| {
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
                link.send(&ToResolver::Opened { ask, addresses }, None).map_err(|e| e.to_string())
            }),
            Err(e) => Err(e),
        };
        if let Err(e) = done {
            eprintln!("ng-agent: the resolver's connection: {e}");
            self.link = None;
        }
    }
}

impl Link {
    /// Tells it what is not on this connection yet. It holds from one message on, at once.
    fn tell(&mut self, names: Vec<Lookups>, servers: &[SocketAddr], sockets: Option<&(Ipv6Addr, UdpSocket, TcpListener)>) -> io::Result<()> {
        let mut news = false;
        if self.told.as_ref().is_none_or(|(_, s)| s != servers) {
            let with = if self.told.as_ref().is_some_and(|(with, _)| *with) { None } else { sockets };
            self.send(&ToResolver::Servers(servers.to_vec()), with)?;
            self.told = Some((sockets.is_some(), servers.to_vec()));
            news = true;
        }
        let gone: Vec<Id> = self.sent.keys().filter(|id| names.iter().all(|n| n.instance != **id)).copied().collect();
        for id in gone {
            self.send(&ToResolver::Drop(id), None)?;
            self.sent.remove(&id);
            news = true;
        }
        for one in names {
            let (id, text) = (one.instance, serde_json::to_vec(&one)?);
            if self.sent.get(&id) != Some(&text) {
                self.send(&ToResolver::Put(one), None)?;
                self.sent.insert(id, text);
                news = true;
            }
        }
        if news { self.send(&ToResolver::Act, None) } else { Ok(()) }
    }

    fn send(&mut self, message: &ToResolver, with: Option<&(Ipv6Addr, UdpSocket, TcpListener)>) -> io::Result<()> {
        let frame = encode(message).map_err(io::Error::other)?;
        let mut sent = 0;
        if let Some((_, udp, tcp)) = with {
            let fds = [udp.as_fd(), tcp.as_fd()];
            let mut room = [MaybeUninit::uninit(); rustix::cmsg_space!(ScmRights(2))];
            let mut control = SendAncillaryBuffer::new(&mut room);
            if !control.push(SendAncillaryMessage::ScmRights(&fds)) {
                return Err(io::Error::other("no room for its sockets"));
            }
            sent = sendmsg(&self.stream, &[IoSlice::new(&frame)], &mut control, SendFlags::NOSIGNAL)?;
        }
        self.stream.write_all(&frame[sent..])
    }
}
