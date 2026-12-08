#!/usr/bin/env bash
# run 3: unbatched, one proposal in flight (scenario b2), homelab size, raft log synced three ways
cd "$(dirname "$0")"
export SQLITE_FULLFSYNC=1
A="--sendfirst --applyfirst --deadline 5m --scenario b2"
RAFT_SYNC=full    ./run.sh r3-full    homelab $A --dur 180s
RAFT_SYNC=barrier ./run.sh r3-barrier homelab $A --dur 180s
RAFT_SYNC=fsync   ./run.sh r3-fsync   homelab $A --dur 60s
# extra run-2 variants at 2,000/s: SQLite's own autocheckpoint at its default 1,000 pages (4 MiB) inside COMMIT,
# the investigator's "smart" mode, and the committed mode with SQLite's default plain fsync (fullfsync off)
A2="--sendfirst --applyfirst --deadline 5m --steps 2000:180"
RAFT_SYNC=full ./run.sh r2-auto homelab $A2 --ckpt auto
RAFT_SYNC=full ./run.sh r2-smart homelab $A2 --ckpt smart
SQLITE_FULLFSYNC=0 RAFT_SYNC=full ./run.sh r2-in-plainfsync homelab $A2 --ckpt bg
