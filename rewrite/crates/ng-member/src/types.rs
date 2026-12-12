//! The `openraft` type configuration and the conversions between its types and this plan's
//! encodings. Nothing here is public outside the crate.

use ng_seglog::EntryKind;
use openraft::alias::{EntryOf, LogIdOf, MembershipOf, StoredMembershipOf, VoteOf};
use openraft::{BasicNode, EntryPayload};
use serde::{Deserialize, Serialize};
use std::borrow::Cow;
use std::collections::{BTreeMap, BTreeSet};
use std::fmt;

/// A normal entry's data: the payload of PLAN.md's format, written to the log as it is.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct Payload(pub(crate) Vec<u8>);

impl fmt::Display for Payload {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{} bytes", self.0.len())
    }
}

openraft::declare_raft_types!(
    pub(crate) TC:
        D = Payload,
        R = ng_model::Committed,
        NodeId = u64,
        Node = BasicNode,
        LeaderId = openraft::impls::leader_id_std::LeaderId<u64, u64>,
);

pub(crate) type LogIdT = LogIdOf<TC>;
pub(crate) type VoteT = VoteOf<TC>;
pub(crate) type Ent = EntryOf<TC>;
pub(crate) type Mem = MembershipOf<TC>;
pub(crate) type StoredMem = StoredMembershipOf<TC>;

pub(crate) fn log_id(index: u64, term: u64) -> LogIdT {
    LogIdT::new_term_index(term, index)
}

pub(crate) fn seg_id(l: &LogIdT) -> ng_seglog::LogId {
    ng_seglog::LogId { index: l.index, term: l.leader_id.term }
}

pub(crate) fn seg_vote(v: &VoteT) -> ng_seglog::Vote {
    ng_seglog::Vote { term: v.leader_id.term, node: v.leader_id.voted_for, committed: v.committed }
}

pub(crate) fn vote_of(v: &ng_seglog::Vote) -> VoteT {
    if v.committed { VoteT::new_committed(v.term, v.node) } else { VoteT::new(v.term, v.node) }
}

/// A membership entry's payload: `v u8` = 1, then `{"configs": [[ids]], "nodes": {id: address}}`.
#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct MemJson {
    configs: Vec<Vec<u64>>,
    nodes: BTreeMap<String, String>,
}

pub(crate) fn encode_membership(m: &Mem) -> Vec<u8> {
    let j = MemJson {
        configs: m.get_joint_config().iter().map(|c| c.iter().copied().collect()).collect(),
        nodes: m.nodes().map(|(id, n)| (id.to_string(), n.addr.clone())).collect(),
    };
    let mut out = vec![1u8];
    // A map of strings and lists of numbers always encodes.
    out.extend_from_slice(&serde_json::to_vec(&j).unwrap_or_default());
    out
}

pub(crate) fn decode_membership(p: &[u8]) -> Result<Mem, String> {
    match p.first() {
        Some(1) => {}
        Some(v) => return Err(format!("membership payload format {v}")),
        None => return Err("an empty membership payload".into()),
    }
    let j: MemJson = serde_json::from_slice(&p[1..]).map_err(|e| format!("membership payload: {e}"))?;
    let configs: Vec<BTreeSet<u64>> = j.configs.into_iter().map(|c| c.into_iter().collect()).collect();
    let mut nodes = BTreeMap::new();
    for (id, addr) in j.nodes {
        nodes.insert(id.parse::<u64>().map_err(|e| format!("node id {id:?}: {e}"))?, BasicNode::new(addr));
    }
    Mem::new(configs, nodes).map_err(|e| format!("membership payload: {e}"))
}

/// The kind and payload bytes an entry is written with.
pub(crate) fn entry_bytes(e: &Ent) -> (EntryKind, Cow<'_, [u8]>) {
    match &e.payload {
        EntryPayload::Blank => (EntryKind::Blank, Cow::Borrowed(&[][..])),
        EntryPayload::Normal(p) => (EntryKind::Normal, Cow::Borrowed(&p.0[..])),
        EntryPayload::Membership(m) => (EntryKind::Membership, Cow::Owned(encode_membership(m))),
    }
}

/// An entry read back from the log.
pub(crate) fn entry_of(index: u64, term: u64, kind: EntryKind, payload: Vec<u8>) -> Result<Ent, String> {
    let payload = match kind {
        EntryKind::Blank => EntryPayload::Blank,
        EntryKind::Normal => EntryPayload::Normal(Payload(payload)),
        EntryKind::Membership => EntryPayload::Membership(decode_membership(&payload)?),
    };
    Ok(openraft::Entry { log_id: log_id(index, term), payload })
}
