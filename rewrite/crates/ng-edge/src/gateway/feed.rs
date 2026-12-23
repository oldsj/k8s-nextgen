//! The agent's socket: what to serve comes in, with the sockets to serve it on, and what the
//! gateway says of itself goes out.
//!
//! The agent may go away and come back, as a release does. The gateway goes on serving what it
//! had, asks for the socket again each second, and changes at the first `Act` of the new
//! connection. That one it can make of nothing old: a connection starts from nothing.

use super::Shared;
use super::state::Wanted;
use ng_model::Id;
use ng_nodeproto::frame::{Decoder, MAX_FRAME, decode, encode};
use ng_nodeproto::local::{EdgeItem, FromEdge, ToEdge};
use ng_nodeproto::v1::{Fault, Gateway, GatewayPhase, GatewayState, ItemId};
use rustix::net::{RecvAncillaryBuffer, RecvAncillaryMessage, RecvFlags, ReturnFlags, recvmsg, sockopt};
use std::collections::HashMap;
use std::io::{self, IoSliceMut};
use std::mem::MaybeUninit;
use std::net::IpAddr;
use std::os::fd::OwnedFd;
use std::path::Path;
use std::sync::Arc;
use std::time::Duration;
use tokio::io::Interest;
use tokio::net::{TcpListener, UnixStream};
use tokio::task::JoinHandle;

const AGAIN: Duration = Duration::from_secs(1);

/// The sockets a gateway is served on: 443, then 80.
struct Listening {
    address: IpAddr,
    tasks: [JoinHandle<()>; 2],
}

impl Drop for Listening {
    fn drop(&mut self) {
        self.tasks.iter().for_each(JoinHandle::abort);
    }
}

/// Gateways that are served, or why one is not.
#[derive(Default)]
struct Sockets(HashMap<Id, Result<Listening, String>>);

/// Never returns: it is dropped when the gateway stops, and its sockets with it.
pub async fn feed(shared: Arc<Shared>, path: &Path) {
    let (mut sockets, mut last) = (Sockets::default(), String::new());
    loop {
        let why = match UnixStream::connect(path).await {
            Ok(agent) => talk(&shared, &agent, &mut sockets).await,
            Err(e) => e.to_string(),
        };
        if why != last {
            eprintln!("ng-edge: the agent's socket: {why}; what is served stays, and it is dialed each second");
            last = why;
        }
        tokio::time::sleep(AGAIN).await;
    }
}

/// Follows one connection until it ends, and says why it did.
async fn talk(shared: &Arc<Shared>, agent: &UnixStream, sockets: &mut Sockets) -> String {
    let mut decoder = Decoder::new(MAX_FRAME);
    let mut wanted = Wanted::default();
    let (mut came, mut given) = (Vec::new(), HashMap::new());
    // What was last said, and what of it is still to be written.
    let (mut acted, mut said, mut left) = (false, Vec::new(), 0);
    loop {
        if acted && left == 0 {
            match encode(&say(shared, &wanted, sockets)) {
                Ok(now) if now != said => (left, said) = (now.len(), now),
                Ok(_) => {}
                Err(e) => return format!("could not say how it is: {e}"),
            }
        }
        tokio::select! {
            () = shared.news.notified() => {}
            ready = agent.writable(), if left > 0 => match ready.and_then(|()| agent.try_write(&said[said.len() - left..])) {
                Ok(n) => left -= n,
                Err(e) if e.kind() == io::ErrorKind::WouldBlock => {}
                Err(e) => return e.to_string(),
            },
            ready = agent.readable() => {
                let read = ready.and_then(|()| agent.try_io(Interest::READABLE, || receive(agent, decoder.space(), &mut came)));
                let frame = match read {
                    Ok(0) => return "the agent closed it".into(),
                    Ok(n) => match decoder.filled(n) {
                        Ok(Some(frame)) => frame,
                        Ok(None) => continue,
                        Err(e) => return e.to_string(),
                    },
                    Err(e) if e.kind() == io::ErrorKind::WouldBlock => continue,
                    Err(e) => return e.to_string(),
                };
                let fds = std::mem::take(&mut came);
                match decode::<ToEdge>(&frame) {
                    Ok(ToEdge::Put(EdgeItem::Gateway(g))) => {
                        if !fds.is_empty() {
                            given.insert(g.id, fds);
                        }
                        wanted.put(EdgeItem::Gateway(g));
                    }
                    Ok(_) if !fds.is_empty() => return "descriptors came with a message that has none".into(),
                    Ok(ToEdge::Put(item)) => wanted.put(item),
                    Ok(ToEdge::Drop(id)) => {
                        if let ItemId::Gateway(id) = id {
                            given.remove(&id);
                        }
                        wanted.drop(id);
                    }
                    Ok(ToEdge::Act) => {
                        shared.now.act(&wanted);
                        sockets.act(shared, &wanted, &mut given);
                        acted = true;
                    }
                    Ok(ToEdge::Ready(ids)) => shared.now.answers(ids),
                    Err(e) => return e.to_string(),
                }
            }
        }
    }
}

/// Reads what has come, and takes the descriptors that came with it.
fn receive(agent: &UnixStream, into: &mut [u8], came: &mut Vec<OwnedFd>) -> io::Result<usize> {
    let mut room = [MaybeUninit::uninit(); rustix::cmsg_space!(ScmRights(2))];
    let mut control = RecvAncillaryBuffer::new(&mut room);
    let got = recvmsg(agent, &mut [IoSliceMut::new(into)], &mut control, RecvFlags::CMSG_CLOEXEC | RecvFlags::DONTWAIT)?;
    for message in control.drain() {
        if let RecvAncillaryMessage::ScmRights(fds) = message {
            came.extend(fds);
        }
    }
    if got.flags.contains(ReturnFlags::CTRUNC) || came.len() > 2 {
        return Err(io::Error::other("more descriptors came than a gateway has"));
    }
    Ok(got.bytes)
}

fn say(shared: &Shared, wanted: &Wanted, sockets: &Sockets) -> FromEdge {
    let phase = |g: &Gateway| match sockets.0.get(&g.id) {
        Some(Ok(_)) => GatewayPhase::Serving,
        Some(Err(why)) => GatewayPhase::Failed(Fault::internal(why)),
        None => GatewayPhase::Failed(Fault::internal("no listening sockets were given")),
    };
    let gateways = wanted.gateways().map(|g| GatewayState { gateway: g.id, phase: phase(g) }).collect();
    let table = shared.now.table();
    let mut signed_out: Vec<Id> = table.live.values().filter(|l| *l.fate.over.borrow()).map(|l| l.item.id).collect();
    signed_out.sort();
    FromEdge { gateways, signed_out }
}

impl Sockets {
    /// Listens for the gateways wanted now, on the sockets given or those it has.
    fn act(&mut self, shared: &Arc<Shared>, wanted: &Wanted, given: &mut HashMap<Id, Vec<OwnedFd>>) {
        self.0.retain(|id, _| wanted.gateways().any(|g| g.id == *id));
        for g in wanted.gateways() {
            if let Some(fds) = given.remove(&g.id) {
                self.0.insert(g.id, listen(shared, g, fds));
            } else if let Some(Ok(l)) = self.0.get(&g.id)
                && l.address != g.address
            {
                self.0.insert(g.id, Err("its address changed and no listening sockets came with it".into()));
            }
        }
    }
}

fn listen(shared: &Arc<Shared>, g: &Gateway, fds: Vec<OwnedFd>) -> Result<Listening, String> {
    let fds: [OwnedFd; 2] = fds.try_into().map_err(|_| "one listening socket was given and not two")?;
    let [https, http] = fds.map(|fd| checked(fd, g.address));
    let (https, http) = (https?, http?);
    let tls = shared.tls(g.id)?;
    let tasks = [tokio::spawn(shared.clone().serve_https(https, g.id, tls)), tokio::spawn(shared.clone().serve_http(http, g.id))];
    Ok(Listening { address: g.address, tasks })
}

/// A socket that is what the agent says it is.
fn checked(fd: OwnedFd, address: IpAddr) -> Result<TcpListener, String> {
    let words = |e: &dyn std::fmt::Display| format!("a listening socket it was given: {e}");
    if !sockopt::socket_acceptconn(&fd).map_err(|e| words(&e))? {
        return Err(words(&"it does not listen"));
    }
    let listener = std::net::TcpListener::from(fd);
    let at = listener.local_addr().map_err(|e| words(&e))?;
    if at.ip() != address {
        return Err(words(&"it is not at the gateway's address"));
    }
    listener.set_nonblocking(true).map_err(|e| words(&e))?;
    TcpListener::from_std(listener).map_err(|e| words(&e))
}
