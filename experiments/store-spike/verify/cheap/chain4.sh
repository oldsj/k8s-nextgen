#!/usr/bin/env bash
# extra: 300/s with SQLite's default autocheckpoint (1,000 pages = 4 MiB) inside COMMIT, homelab and 1,000,000-object seeds
cd "$(dirname "$0")"
export SQLITE_FULLFSYNC=1 RAFT_SYNC=full
A="--sendfirst --applyfirst --deadline 5m --steps 300:180 --ckpt auto"
./run.sh r1-300-auto homelab $A
./run.sh r4-1m-auto 5k $A
SQLITE_FULLFSYNC=1 RAFT_SYNC=full ./run.sh r4-1m-in 5k --sendfirst --applyfirst --deadline 5m --steps 300:180 --ckpt bg
