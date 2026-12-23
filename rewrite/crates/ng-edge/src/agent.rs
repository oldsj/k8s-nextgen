//! What both programs share of their connection to the agent.

use rustix::net::{RecvAncillaryBuffer, RecvAncillaryMessage, RecvFlags, ReturnFlags, recvmsg};
use std::io::{self, IoSliceMut};
use std::mem::MaybeUninit;
use std::os::fd::OwnedFd;
use tokio::net::UnixStream;

/// Reads what has come, and takes the descriptors that came with it.
pub fn receive(agent: &UnixStream, into: &mut [u8], came: &mut Vec<OwnedFd>) -> io::Result<usize> {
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
