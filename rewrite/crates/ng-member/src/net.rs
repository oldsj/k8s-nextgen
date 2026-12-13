//! The network of a member with no peers. Slice S1 runs one voter, so `openraft` never asks for a
//! client; if it does, every call answers that the peer cannot be reached. The transport, with
//! its floor of 200 ms on the append timeout, is S4.

use crate::sm::SnapFile;
use crate::types::{TC, VoteT};
use openraft::BasicNode;
use openraft::alias::SnapshotOf;
use openraft::error::{RPCError, ReplicationClosed, StreamingError, Unreachable};
use openraft::network::{RPCOption, RaftNetworkFactory, v2::RaftNetworkV2};
use openraft::raft::{AppendEntriesRequest, AppendResult, SnapshotResponse, VoteRequest, VoteResponse};
use openraft::OptionalSend;

pub(crate) struct NoPeers;

pub(crate) struct NoPeer {
    target: u64,
}

impl NoPeer {
    fn why(&self) -> Unreachable<TC> {
        Unreachable::from_string(format!("member {}: this build has no transport between members", self.target))
    }
}

impl RaftNetworkFactory<TC> for NoPeers {
    type Network = NoPeer;

    async fn new_client(&mut self, target: u64, _node: &BasicNode) -> NoPeer {
        NoPeer { target }
    }
}

impl RaftNetworkV2<TC> for NoPeer {
    type SnapshotData = SnapFile;

    async fn append_entries(&mut self, _rpc: AppendEntriesRequest<TC>, _option: RPCOption) -> Result<AppendResult<TC>, RPCError<TC>> {
        Err(RPCError::Unreachable(self.why()))
    }

    async fn vote(&mut self, _rpc: VoteRequest<TC>, _option: RPCOption) -> Result<VoteResponse<TC>, RPCError<TC>> {
        Err(RPCError::Unreachable(self.why()))
    }

    async fn full_snapshot(
        &mut self,
        _vote: VoteT,
        _snapshot: SnapshotOf<TC, SnapFile>,
        _cancel: impl Future<Output = ReplicationClosed> + OptionalSend + 'static,
        _option: RPCOption,
    ) -> Result<SnapshotResponse<TC>, StreamingError<TC>> {
        Err(StreamingError::Unreachable(self.why()))
    }
}
