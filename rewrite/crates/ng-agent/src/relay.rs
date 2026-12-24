//! The relay's program, `ng-edge relay`, on a node that runs an instance with a port on IPv4 alone:
//! started with no privilege, given its one listening socket and what it takes connections for, and
//! started again when it ends.
//!
//! It carries connections of every tenant on the node, so it is no part of the gateway's program,
//! which holds the keys of certificates. The rules let its user reach those ports and nothing else.
//!
//! As with the gateway, the agent keeps a copy of the socket, so a connection made while the program
//! starts again waits, and the program outlives the agent: a later one cannot open the port a second
//! time, and the program goes on with the socket that it has.

use crate::confined::{self, Came, Program, RELAY};
use crate::node::Node;
use crate::wake::Waker;
use ng_nodenet::RELAY as PORT;
use ng_nodeproto::frame::decode;
use ng_nodeproto::local::{FromRelay, Relay, ToRelay};
use ng_sandbox::group;
use rustix::net::listen;
use std::io;
use std::net::{Ipv6Addr, TcpListener};
use std::num::NonZeroU32;
use std::os::fd::AsFd;
use std::sync::Arc;
use std::time::{Duration, Instant};

const PROGRAM: Program = Program {
    name: "the relay",
    group: "relay",
    user: RELAY,
    role: "relay",
    // What its 2,000 connections need, and as much again.
    memory: 128 << 20,
    processes: 64,
    weight: NonZeroU32::new(200).expect("not zero"),
    // What `ng-edge` asks for, and some.
    files: 8192,
    again_first: Duration::from_millis(100),
};
/// Between two looks at a program that has not dialed yet, and two tries to open the port.
const LOOK: Duration = Duration::from_secs(1);
/// Connections that wait for the relay: one socket has those of every caller.
const WAITING: i32 = 4096;

/// What ends it with the node.
pub struct Relayer {
    waker: Waker,
}

impl Relayer {
    pub fn start(node: Arc<Node>, waker: Waker) -> Result<Relayer, String> {
        let program = confined::Keeper::new(PROGRAM, node.dirs.clone());
        let mut keeper = Keeper { node, waker: waker.clone(), program, told: Told::default(), socket: None, closed: None };
        let run = move || {
            loop {
                if let Err(e) = keeper.turn() {
                    eprintln!("ng-agent: the relay: {e}");
                    keeper.program.hang_up();
                    std::thread::sleep(LOOK);
                }
            }
        };
        std::thread::Builder::new().name("relay".to_owned()).stack_size(256 << 10).spawn(run).map_err(|e| format!("a thread: {e}"))?;
        Ok(Relayer { waker })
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
    relays: Option<Vec<Relay>>,
    /// Its socket went with them.
    has_socket: bool,
}

struct Keeper {
    node: Arc<Node>,
    waker: Waker,
    program: confined::Keeper,
    told: Told,
    /// Its port, at the node's address. It is kept for as long as the program runs.
    socket: Option<(Ipv6Addr, TcpListener)>,
    /// Why that could not be opened, and when it was tried.
    closed: Option<(Instant, String)>,
}

impl Keeper {
    /// Does what there is to do, and waits for the next.
    fn turn(&mut self) -> Result<(), String> {
        // What an agent before this one put in place was read before this thread began: with nothing
        // there, its program has nothing to do either.
        let Some((address, relays)) = self.node.relays() else {
            self.end()?;
            return self.waker.wait(&[], None).map(|_| ());
        };
        self.open(address);
        self.program.run()?;
        if self.program.is_connected()
            && let Err(e) = self.tell(relays)
        {
            self.program.cut(&e);
        }

        // While it is connected, all that can happen wakes this thread.
        let quiet = self.program.is_connected() && self.closed.is_none();
        let again = if self.program.is_connected() { LOOK } else { LOOK.min(self.program.pause()) };
        let (_, came) = self.program.wait(&self.waker, None, (!quiet).then(|| Instant::now() + again))?;
        match came {
            Some(Came::Connected) => self.told = Told::default(),
            Some(Came::Said(payload)) => {
                if let Err(e) = self.hear(&payload) {
                    self.program.cut(&e);
                }
            }
            None => {}
        }
        Ok(())
    }

    /// With nothing to relay on this node, no program runs and no port is open.
    fn end(&mut self) -> Result<(), String> {
        (self.socket, self.closed) = (None, None);
        self.node.relay_is(true);
        self.program.end()
    }

    /// Opens the port, if it is not. An earlier agent's program has it open.
    fn open(&mut self, address: Ipv6Addr) {
        if self.socket.as_ref().is_some_and(|(at, _)| *at == address) || self.closed.as_ref().is_some_and(|(then, _)| then.elapsed() < LOOK) {
            return;
        }
        match TcpListener::bind((address, PORT)).and_then(|s| Ok(listen(&s, WAITING).map(|()| s)?)) {
            Ok(socket) => {
                (self.socket, self.closed) = (Some((address, socket)), None);
                self.told.has_socket = false;
            }
            Err(e) => self.closed = Some((Instant::now(), format!("port {PORT} of {address}: {e}"))),
        }
    }

    /// Reads whether it has its socket.
    fn hear(&mut self, payload: &[u8]) -> Result<(), String> {
        let FromRelay { serves } = decode(payload).map_err(|e| e.to_string())?;
        let why = self.closed.as_ref().filter(|_| !serves);
        if let Some((_, why)) = why {
            eprintln!("ng-agent: no port on IPv4 alone can be reached: {why}");
        }
        self.node.relay_is(why.is_none());
        Ok(())
    }

    /// Tells it what it takes, which holds at once.
    fn tell(&mut self, relays: Vec<Relay>) -> io::Result<()> {
        let with = self.socket.as_ref().map(|(_, socket)| socket).filter(|_| !self.told.has_socket);
        if with.is_some() || self.told.relays.as_ref() != Some(&relays) {
            let fds: Vec<_> = with.iter().map(|s| s.as_fd()).collect();
            self.program.send(&ToRelay::Relays(relays.clone()), &fds)?;
            self.told.has_socket |= with.is_some();
            self.told.relays = Some(relays);
        }
        Ok(())
    }
}
