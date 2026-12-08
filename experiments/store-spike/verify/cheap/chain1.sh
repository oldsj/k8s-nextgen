#!/usr/bin/env bash
# runs 1 and 2: homelab size, single member, raft log F_FULLFSYNC, SQLite synchronous=NORMAL with fullfsync on, etcd ordering
cd "$(dirname "$0")"
export SQLITE_FULLFSYNC=1 RAFT_SYNC=full
A="--sendfirst --applyfirst --deadline 5m"
./run.sh r1-10 homelab --steps 10:180 $A
./run.sh r1-300 homelab --steps 300:180 $A
./run.sh r2-in homelab --steps 2000:180 $A --ckpt bg
./run.sh r2-app homelab --steps 2000:180 $A --ckpt app
./run.sh r2-out homelab --steps 2000:180 $A --ckpt bgonly
