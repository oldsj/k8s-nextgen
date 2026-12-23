//! The gateway's program, `ng-edge gateway`, on a node that has a gateway: started with no
//! privilege, given its listening sockets and what to serve, and started again when it ends.
//!
//! The agent opens the ports and keeps its own copies of the sockets, so a connection made while
//! the program starts again waits. The program outlives the agent. One that starts finds it at
//! work: it cannot open the ports a second time, sends what to serve without sockets, and the
//! program goes on with those it has.

use crate::confined::{Confined, EDGE, folder};
use crate::node::Node;
use crate::wake::Waker;
use ng_model::Id;
use ng_nodeproto::frame::{Decoder, MAX_FRAME, decode, encode};
use ng_nodeproto::local::{EdgeItem, FromEdge, ToEdge};
use ng_nodeproto::v1::{Fault, GatewayPhase, GatewayState, Item, ItemId};
use ng_sandbox::group;
use rustix::event::PollFlags;
use rustix::net::{SendAncillaryBuffer, SendAncillaryMessage, SendFlags, sendmsg};
use std::collections::BTreeMap;
use std::fs;
use std::io::{self, ErrorKind, IoSlice, Read, Write};
use std::mem::MaybeUninit;
use std::net::{IpAddr, TcpListener};
use std::num::NonZeroU32;
use std::os::fd::AsFd;
use std::os::unix::fs::chown;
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

    /// What the gateways of this node serve from now on. With no gateway among them, none runs.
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
        let Some(wanted) = wanted else { return self.waker.wait(&[], None).map(|_| ()) };
        if !wanted.keys().any(|i| matches!(i, ItemId::Gateway(_))) {
            self.end()?;
            return self.waker.wait(&[], None).map(|_| ());
        }
        self.serve(&wanted)?;

        let mut others: Vec<(&dyn AsFd, PollFlags)> = Vec::new();
        others.extend(self.listener.as_ref().map(|l| (l as &dyn AsFd, PollFlags::IN)));
        others.extend(self.link.as_ref().map(|l| (&l.stream as &dyn AsFd, PollFlags::IN)));
        // While it is connected, all that can happen wakes this thread.
        let quiet = self.link.is_some() && self.closed.is_empty();
        let ready = self.waker.wait(&others, (!quiet).then(|| Instant::now() + LOOK))?;
        if ready.first().is_some_and(|f| !f.is_empty()) {
            self.accept()?;
        } else if ready.get(1).is_some_and(|f| !f.is_empty()) {
            self.hear();
        }
        Ok(())
    }

    /// With no gateway on this node, no program runs and no port is open.
    fn end(&mut self) -> Result<(), String> {
        let words = |e: io::Error| format!("ending it: {e}");
        (self.link, self.listener) = (None, None);
        self.sockets.clear();
        self.closed.clear();
        group::end(GROUP).map_err(words)?;
        if let Some(mut child) = self.child.take() {
            child.wait().map_err(words)?;
        }
        match fs::remove_dir_all(self.folder()) {
            Err(e) if e.kind() != ErrorKind::NotFound => return Err(words(e)),
            Ok(()) | Err(_) => {}
        }
        if !std::mem::take(&mut self.said).is_empty() {
            self.node.gateway_says(Vec::new(), Vec::new());
        }
        Ok(())
    }

    fn serve(&mut self, wanted: &Items) -> Result<(), String> {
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
            chown(&path, Some(EDGE), Some(EDGE)).map_err(|e| format!("its socket's owner: {e}"))?;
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
        self.open(wanted);
        if let Some(link) = &mut self.link
            && let Err(e) = link.tell(wanted, &self.sockets, self.node.answering())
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

    fn accept(&mut self) -> Result<(), String> {
        let Some(listener) = &self.listener else { return Ok(()) };
        let (stream, _) = listener.accept().map_err(|e| format!("its connection: {e}"))?;
        stream.set_write_timeout(Some(WRITE_WITHIN)).and_then(|()| stream.set_read_timeout(Some(WRITE_WITHIN))).map_err(|e| e.to_string())?;
        self.link = Some(Link { stream, decoder: Decoder::new(MAX_FRAME), sent: BTreeMap::new(), ready: None, acted: false });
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
            Ok((FromEdge { gateways, signed_out }, payload)) => {
                self.said = payload;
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
    /// Tells it what is not on this connection yet. It holds from one message on, at once.
    fn tell(&mut self, wanted: &Items, sockets: &BTreeMap<Id, (IpAddr, [TcpListener; 2])>, answering: Vec<Id>) -> io::Result<()> {
        let mut news = false;
        for id in self.sent.keys().filter(|id| !wanted.contains_key(id)).copied().collect::<Vec<_>>() {
            self.send(&ToEdge::Drop(id), None)?;
            self.sent.remove(&id);
            news = true;
        }
        for (id, item) in wanted {
            let text = serde_json::to_vec(item)?;
            if self.sent.get(id) == Some(&text) {
                continue;
            }
            let with = if let ItemId::Gateway(g) = id { sockets.get(g).map(|(_, s)| s) } else { None };
            self.send(&ToEdge::Put(item.clone()), with)?;
            self.sent.insert(*id, text);
            news = true;
        }
        if news || !self.acted {
            self.send(&ToEdge::Act, None)?;
            self.acted = true;
        }
        if self.ready.as_ref() != Some(&answering) {
            self.send(&ToEdge::Ready(answering.clone()), None)?;
            self.ready = Some(answering);
        }
        Ok(())
    }

    fn send(&mut self, message: &ToEdge, with: Option<&[TcpListener; 2]>) -> io::Result<()> {
        let frame = encode(message).map_err(io::Error::other)?;
        let mut sent = 0;
        if let Some(sockets) = with {
            let fds = [sockets[0].as_fd(), sockets[1].as_fd()];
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
