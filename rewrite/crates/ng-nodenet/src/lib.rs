//! A node's network: links, addresses and rules (ADR 0023). One blocking call that is safe to
//! repeat: the whole network as it should be, put in place in one nftables transaction.
//!
//! This is the seam: the call answers "declared, not built" until B1.
#![forbid(unsafe_code)]

use ng_model::Id;
use ng_nodeproto::bounded::Prefix;
use ng_nodeproto::v1::{ExecId, Fault};
use std::collections::BTreeMap;
use std::net::Ipv6Addr;
use std::path::PathBuf;

/// The node's whole network. What is on the machine under our names and not here is removed.
#[derive(Clone, Debug)]
pub struct NetPlan {
    pub address: Ipv6Addr,
    /// The cluster's addresses. Everything outside is not an instance.
    pub prefix: Prefix,
    pub executions: Vec<Attached>,
}

/// An execution's place in the network: a namespace and a link of its own. While a change starts
/// the next execution of an instance, two are here with the instance's one address.
#[derive(Clone, Debug)]
pub struct Attached {
    pub exec: ExecId,
    pub instance: Id,
    pub address: Ipv6Addr,
    /// Whether what is sent to the address comes here. True for one of those that share it.
    pub receives: bool,
}

/// What was put in place.
#[derive(Clone, Debug)]
pub struct NetState {
    /// Each execution's network namespace.
    pub netns: BTreeMap<ExecId, PathBuf>,
}

pub fn apply(_want: &NetPlan) -> Result<NetState, Fault> {
    Err(Fault::not_built())
}
