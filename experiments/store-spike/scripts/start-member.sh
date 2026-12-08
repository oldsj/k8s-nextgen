#!/usr/bin/env bash
# Runs inside a pod: fresh database copied from the seed, then the member in the background.
# The member removes the stale -wal/-shm files and its raft segments itself.
# usage: [RAFTBASE=/shm] [BIN=/data/bin/storespike-cgo] start-member.sh RUN SIZE member-args...  (RAFTBASE=/shm puts the raft log in memory)
set -euo pipefail
run=$1; size=$2; shift 2
mkdir -p /data/run /data/log /data/results
cp /data/seed/$size.db /data/run/store.db
setsid nohup "${BIN:-/data/bin/storespike}" member --run "$run" --size "$size" --db /data/run/store.db --raft "${RAFTBASE:-/data/run}/raft-$run" "$@" >"/data/log/$run.log" 2>&1 < /dev/null &
echo started
