//! The kernel's table of connections, over netlink: no tool that a node is sure to have changes it.

use rustix::net::{AddressFamily, RecvFlags, SendFlags, SocketFlags, SocketType, netlink, recv, send, socket_with};
use std::io;
use std::num::NonZeroU16;

/// `IPCTNL_MSG_CT_DELETE` of the subsystem `NFNL_SUBSYS_CTNETLINK`.
const DELETE: u16 = 1 << 8 | 2;
/// `NLM_F_REQUEST` and `NLM_F_ACK`.
const ASK: u16 = 1 | 4;
/// `CTA_MARK` and `CTA_MARK_MASK`.
const MARK: u16 = 8;
const MARK_MASK: u16 = 21;
/// `NLMSG_ERROR`, which with no error is the answer that it was done.
const ANSWER: u16 = 2;

/// Forgets every connection that an execution with this number opened or was given. Called before
/// another has it: that one has the same IPv4 address too, and would be sent what still comes for the
/// one before.
pub(crate) fn forget(number: NonZeroU16) -> io::Result<()> {
    let number = u32::from(number.get());
    let kernel = socket_with(AddressFamily::NETLINK, SocketType::RAW, SocketFlags::CLOEXEC, Some(netlink::NETFILTER))?;
    for (mark, mask) in [(number, 0xffff_u32), (number << 16, 0xffff_0000)] {
        let mut order = Vec::with_capacity(36);
        order.extend(36_u32.to_ne_bytes());
        order.extend(DELETE.to_ne_bytes());
        order.extend(ASK.to_ne_bytes());
        // Its number and its sender's: there is one, and one order at a time.
        order.extend([0; 8]);
        // Of any family.
        order.extend([0; 4]);
        for (kind, value) in [(MARK, mark), (MARK_MASK, mask)] {
            order.extend(8_u16.to_ne_bytes());
            order.extend(kind.to_ne_bytes());
            order.extend(value.to_be_bytes());
        }
        send(&kernel, &order, SendFlags::empty())?;
        let mut answer = [0_u8; 512];
        let (length, _) = recv(&kernel, &mut answer, RecvFlags::empty())?;
        let bad = || io::Error::other("the kernel's answer cannot be read");
        let answer = answer.get(..length).ok_or_else(bad)?;
        let kind = answer.get(4..6).and_then(|b| b.try_into().ok()).map(u16::from_ne_bytes);
        let error = answer.get(16..20).and_then(|b| b.try_into().ok()).map(i32::from_ne_bytes);
        match (kind, error) {
            (Some(ANSWER), Some(0)) => {}
            (Some(ANSWER), Some(e)) => return Err(io::Error::from_raw_os_error(-e)),
            _ => return Err(bad()),
        }
    }
    Ok(())
}
