#!/usr/bin/env bash
# run 3: unbatched, one proposal in flight (scenario b2), homelab size, raft log synced three ways
cd "$(dirname "$0")"
export SQLITE_FULLFSYNC=1
A="--sendfirst --applyfirst --deadline 5m --scenario b2"
RAFT_SYNC=full    ./run.sh r3-full    homelab $A --dur 180s
RAFT_SYNC=barrier ./run.sh r3-barrier homelab $A --dur 180s
RAFT_SYNC=fsync   ./run.sh r3-fsync   homelab $A --dur 60s
