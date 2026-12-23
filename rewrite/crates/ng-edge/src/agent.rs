//! What the programs share of their connections to the agent.

use ng_nodeproto::frame::Decoder;
use rustix::net::{RecvAncillaryBuffer, RecvAncillaryMessage, RecvFlags, ReturnFlags, recvmsg};
use std::io::{self, IoSliceMut};
use std::mem::MaybeUninit;
use std::os::fd::OwnedFd;
use std::path::Path;
use std::time::Duration;
use tokio::io::Interest;
use tokio::net::UnixStream;
use tokio::time::sleep;

const AGAIN: Duration = Duration::from_secs(1);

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
        return Err(io::Error::other("more descriptors came than a program has"));
    }
    Ok(got.bytes)
}

/// The next message and the descriptors that came with it, or why there is none. It may be dropped
/// while it waits: what came is in `decoder` and `came`.
pub async fn next(agent: &UnixStream, decoder: &mut Decoder, came: &mut Vec<OwnedFd>) -> Result<(Vec<u8>, Vec<OwnedFd>), String> {
    loop {
        let read = agent.readable().await.and_then(|()| agent.try_io(Interest::READABLE, || receive(agent, decoder.space(), came)));
        match read {
            Ok(0) => return Err("the agent closed it".to_owned()),
            Ok(n) => {
                if let Some(frame) = decoder.filled(n).map_err(|e| e.to_string())? {
                    return Ok((frame, std::mem::take(came)));
                }
            }
            Err(e) if e.kind() == io::ErrorKind::WouldBlock => {}
            Err(e) => return Err(e.to_string()),
        }
    }
}

/// Dials the agent's socket each second for as long as this program runs. `talk` follows one
/// connection until it ends, and says why it did. `stays`: what goes on without the agent.
pub async fn dial(path: &Path, stays: &str, mut talk: impl AsyncFnMut(UnixStream) -> String) {
    let mut last = String::new();
    loop {
        let why = match UnixStream::connect(path).await {
            Ok(agent) => talk(agent).await,
            Err(e) => e.to_string(),
        };
        if why != last {
            eprintln!("ng-edge: the agent's socket {}: {why}; {stays}, and it is dialed each second", path.display());
            last = why;
        }
        sleep(AGAIN).await;
    }
}

pub async fn write_all(agent: &UnixStream, mut bytes: &[u8]) -> io::Result<()> {
    while !bytes.is_empty() {
        agent.writable().await?;
        match agent.try_write(bytes) {
            Ok(n) => bytes = &bytes[n..],
            Err(e) if e.kind() == io::ErrorKind::WouldBlock => {}
            Err(e) => return Err(e),
        }
    }
    Ok(())
}
