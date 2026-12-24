//! The relay to ports on IPv4 alone (ADR 0023, part 7).
//!
//! The node's rules judge a connection to such a port as any other and then turn it to the one socket
//! here. The kernel says which instance and port it was for, never the caller. It is passed on to the
//! execution that receives, by its address in the node's IPv4 pool, and stays with that one until it
//! ends, or until the execution is gone.
//!
//! What holds for one caller is counted by its address, which the rules let no other use.
//!
//! It carries connections of every tenant on the node, and holds no key: the gateway, which has the
//! keys, is another process and another user.
//!
//! Known limit: eight callers can fill it, since each may have 250 of its 2,000 connections.

use crate::agent::{dial, next, write_all};
use crate::common::{keep, locked};
use crate::confine::{Asks, confine};
use ng_nodeproto::frame::{Decoder, MAX_FRAME, decode, encode};
use ng_nodeproto::local::{FromRelay, Relay, ToRelay};
use rustix::net::sockopt;
use std::collections::HashMap;
use std::io;
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddrV6};
use std::os::fd::OwnedFd;
use std::path::Path;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};
use tokio::io::copy_bidirectional;
use tokio::net::{TcpListener, TcpStream, UnixStream};
use tokio::sync::{OwnedSemaphorePermit, Semaphore, watch};
use tokio::task::JoinHandle;
use tokio::time::{sleep, sleep_until, timeout};

/// The connections, two files each.
const RELAYED: usize = 2_000;
/// Those of one caller.
const RELAYED_FROM: usize = 250;
/// Those of the node itself, among them all that the gateways' routes ask for.
const RELAYED_FROM_NODE: usize = 1_000;
/// Those to one instance.
const RELAYED_TO: usize = 500;
/// Files it must be allowed to hold open: all of these, and some.
const FILES: u64 = 4_200;
/// An application whose queue is full takes a connection at a later try of the kernel's.
const CONNECTS_WITHIN: Duration = Duration::from_secs(10);
/// Of new connections, one caller may have so many at once, and then one each time this has passed:
/// 200 a second. The kernel keeps a port of the node's for a minute after a connection that the caller
/// closed, and has 28,000 of them for each port of an instance.
const AT_ONCE: u32 = 1_000;
const EACH: Duration = Duration::from_millis(5);

/// One end of what is relayed.
#[derive(Clone, Copy, PartialEq, Eq, Hash)]
enum End {
    From(Ipv6Addr),
    To(Ipv6Addr),
}

struct Count {
    open: usize,
    /// When all it began would have been due, at one each [`EACH`].
    due: Instant,
}

struct Relays {
    now: watch::Sender<Vec<Relay>>,
    all: Arc<Semaphore>,
    by: Mutex<HashMap<End, Count>>,
}

/// One connection's place, given back when it is dropped.
struct Place {
    ends: [End; 2],
    relays: Arc<Relays>,
    /// When it is this one's turn.
    turn: Instant,
    _one: OwnedSemaphorePermit,
}

impl Drop for Place {
    fn drop(&mut self) {
        let mut by = locked(&self.relays.by);
        for end in self.ends {
            if let Some(c) = by.get_mut(&end) {
                c.open -= 1;
            }
        }
    }
}

/// Relays until it is ended.
pub fn run(socket: &Path) -> Result<(), String> {
    confine(FILES, Asks::Applications)?;
    eprintln!("ng-edge: relay, confined");
    let runtime = tokio::runtime::Builder::new_multi_thread().enable_all().build().map_err(|e| format!("its threads: {e}"))?;
    runtime.block_on(async {
        let relays = Relays::new();
        let sweep = async {
            loop {
                sleep(Duration::from_secs(10)).await;
                relays.sweep();
            }
        };
        tokio::join!(feed(&relays, socket), sweep);
    });
    Ok(())
}

/// Follows the agent's socket: which instances' connections it takes, and the socket to take them
/// from. While the agent is away it goes on with what it had. It never returns.
async fn feed(relays: &Arc<Relays>, path: &Path) {
    let mut taking = None;
    dial(path, "what is relayed goes on", async |agent| talk(relays, &agent, &mut taking).await).await;
}

async fn talk(relays: &Arc<Relays>, agent: &UnixStream, taking: &mut Option<Taking>) -> String {
    let (mut decoder, mut came, mut said) = (Decoder::new(MAX_FRAME), Vec::new(), None);
    loop {
        let (frame, fds) = match next(agent, &mut decoder, &mut came).await {
            Ok(came) => came,
            Err(e) => return e,
        };
        match decode(&frame) {
            Ok(ToRelay::Relays(all)) => relays.put(all),
            Err(e) => return e.to_string(),
        }
        // Of the socket the agent had already, another copy.
        for fd in fds {
            match take(relays, fd) {
                Ok(new) => *taking = Some(new),
                Err(e) => return format!("the relay's listening socket: {e}"),
            }
        }
        let serves = taking.is_some();
        if said.replace(serves) != Some(serves) {
            let sent = match encode(&FromRelay { serves }) {
                Ok(frame) => write_all(agent, &frame).await,
                Err(e) => return format!("could not say how it is: {e}"),
            };
            if let Err(e) = sent {
                return e.to_string();
            }
        }
    }
}

/// While it is held, connections are taken.
struct Taking(JoinHandle<()>);

impl Drop for Taking {
    fn drop(&mut self) {
        self.0.abort();
    }
}

/// Takes connections from the socket that the agent gave.
fn take(relays: &Arc<Relays>, fd: OwnedFd) -> io::Result<Taking> {
    let listener = std::net::TcpListener::from(fd);
    listener.set_nonblocking(true)?;
    let listener = TcpListener::from_std(listener)?;
    let node = listener.local_addr()?.ip();
    let relays = relays.clone();
    Ok(Taking(tokio::spawn(async move {
        loop {
            match listener.accept().await {
                Ok((socket, peer)) => {
                    // One that is over already, or was not turned here by the rules, is for nobody.
                    let Ok(at) = sockopt::ipv6_original_dst(&socket) else { continue };
                    let most = if peer.ip() == node { RELAYED_FROM_NODE } else { RELAYED_FROM };
                    match relays.enter(peer.ip(), *at.ip(), most) {
                        Some(place) => drop(tokio::spawn(relays.clone().pass(socket, at, place))),
                        None => reset(&socket),
                    }
                }
                // One that ended before it was taken, or no room for another: neither ends the rest.
                Err(_) => sleep(Duration::from_millis(20)).await,
            }
        }
    })))
}

/// Has the other side see a broken connection, and not an end, once this one is dropped.
fn reset(socket: &TcpStream) {
    let _ = sockopt::set_socket_linger(socket, Some(Duration::ZERO));
}

fn has(relay: &Relay, port: u16) -> bool {
    relay.ports.iter().any(|p| p.get() == port)
}

impl Relays {
    fn new() -> Arc<Relays> {
        Arc::new(Relays { now: watch::Sender::default(), all: Arc::new(Semaphore::new(RELAYED)), by: Mutex::default() })
    }

    /// These are all there are from now on.
    fn put(&self, all: Vec<Relay>) {
        self.now.send_replace(all);
    }

    /// Forgets those that have nothing open and began nothing of late.
    fn sweep(&self) {
        let now = Instant::now();
        locked(&self.by).retain(|_, c| c.open > 0 || c.due > now);
    }

    /// A place for one connection, if both its ends have one left. `most`: what its caller may have.
    fn enter(self: &Arc<Relays>, from: IpAddr, to: Ipv6Addr, most: usize) -> Option<Place> {
        let IpAddr::V6(from) = from else { return None };
        let one = self.all.clone().try_acquire_owned().ok()?;
        let (ends, now) = ([End::From(from), End::To(to)], Instant::now());
        let mut by = locked(&self.by);
        let open = |end| by.get(end).map_or(0, |c| c.open);
        // Of all there may be each instance has its part, which callers of the others cannot fill.
        let part = RELAYED.div_ceil(self.now.borrow().len().max(1));
        if open(&ends[0]) >= most || open(&ends[1]) >= RELAYED_TO.min(part) {
            return None;
        }
        for end in ends {
            let c = by.entry(end).or_insert(Count { open: 0, due: now });
            c.open += 1;
        }
        let turn = by.get_mut(&ends[0]).map_or(now, |c| {
            c.due = c.due.max(now) + EACH;
            c.due
        });
        drop(by);
        Some(Place { ends, relays: self.clone(), turn: turn.checked_sub(EACH * AT_ONCE).unwrap_or(now), _one: one })
    }

    /// The execution that a new connection to this address and port goes to: the one that receives.
    /// While an instance's next generation has the port on IPv6, that is still the one before.
    fn to(&self, at: SocketAddrV6) -> Option<Ipv4Addr> {
        let now = self.now.borrow();
        now.iter().filter(|r| r.address == *at.ip() && has(r, at.port())).max_by_key(|r| r.receives).map(|r| r.to)
    }

    /// Ends once this execution of the instance is gone: its address in the pool may be another's next.
    async fn gone(&self, at: SocketAddrV6, to: Ipv4Addr) {
        // The sender lives in `self`, so there is no other end.
        let _ = self.now.subscribe().wait_for(|now| !now.iter().any(|r| (r.address, r.to) == (*at.ip(), to) && has(r, at.port()))).await;
    }

    async fn pass(self: Arc<Relays>, mut caller: TcpStream, at: SocketAddrV6, place: Place) {
        sleep_until(place.turn.into()).await;
        let whole = if let Some(to) = self.to(at) {
            let both = async {
                let mut app = timeout(CONNECTS_WITHIN, TcpStream::connect((to, at.port()))).await.ok()?.ok()?;
                keep(&caller).and_then(|()| keep(&app)).ok()?;
                let done = copy_bidirectional(&mut caller, &mut app).await;
                if done.is_err() {
                    reset(&app);
                }
                done.ok()
            };
            tokio::select! {
                done = both => done.is_some(),
                () = self.gone(at, to) => false,
            }
        } else {
            false
        };
        if !whole {
            reset(&caller);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::num::NonZeroU16;

    fn address(n: u16) -> Ipv6Addr {
        Ipv6Addr::new(0xfd00, 0, 0, 0, 0, 0, 0, n)
    }

    #[test]
    fn one_caller_leaves_room_for_the_others() {
        let relays = Relays::new();
        let mut held: Vec<Place> = (0..).map_while(|_| relays.enter(address(1).into(), address(9), RELAYED_FROM)).collect();
        assert_eq!(held.len(), RELAYED_FROM);
        held.extend((0..).map_while(|_| relays.enter(address(2).into(), address(9), RELAYED_FROM)));
        assert_eq!(held.len(), RELAYED_TO);
        assert!(relays.enter(address(3).into(), address(9), RELAYED_FROM).is_none(), "to an instance that has all it may");
        assert!(relays.enter(address(3).into(), address(8), RELAYED_FROM).is_some());
        drop(held);
        assert!(relays.enter(address(1).into(), address(9), RELAYED_FROM).is_some());
        assert_eq!(relays.all.available_permits(), RELAYED);

        // What it closes at once still counts.
        let begin = Instant::now();
        let last = (0..=2 * AT_ONCE).filter_map(|_| relays.enter(address(4).into(), address(9), RELAYED_FROM)).max_by_key(|p| p.turn);
        assert!(last.expect("a place").turn > begin + EACH * (AT_ONCE - 200));
        assert!(relays.enter(address(5).into(), address(9), RELAYED_FROM).expect("a place").turn <= Instant::now());
    }

    #[test]
    fn callers_of_some_instances_leave_room_to_the_others() {
        let relays = Relays::new();
        let one = |n| Relay { address: address(n), ports: vec![NonZeroU16::MIN], to: Ipv4Addr::LOCALHOST, receives: true };
        relays.put((1..=8).map(one).collect());
        // As many callers as it takes, to seven of the eight.
        let to = |n: u16| (100..104).flat_map(move |from| std::iter::repeat_n((from, n), RELAYED_FROM));
        let held: Vec<Place> = (1..=7).flat_map(to).filter_map(|(from, n)| relays.enter(address(from * 10 + n).into(), address(n), RELAYED_FROM)).collect();
        assert_eq!(held.len(), 7 * RELAYED / 8);
        assert!(relays.enter(address(9).into(), address(8), RELAYED_FROM).is_some());
    }

    #[test]
    fn what_is_new_goes_to_the_one_that_receives() {
        let relays = Relays::new();
        let one = |n, receives| Relay { address: address(1), ports: vec![NonZeroU16::MIN], to: Ipv4Addr::new(198, 18, 128, n), receives };
        let to = |port| relays.to(SocketAddrV6::new(address(1), port, 0, 0)).map(|a| a.octets()[3]);
        relays.put(vec![one(1, true), one(2, false)]);
        assert_eq!((to(1), to(2)), (Some(1), None));
        relays.put(vec![one(1, false), one(2, true)]);
        assert_eq!(to(1), Some(2));
        relays.put(vec![one(1, false)]);
        assert_eq!(to(1), Some(1));
    }
}
