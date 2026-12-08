#!/usr/bin/env bash
# Runs inside a pod: fresh database copied from the seed, then the member in the background.
# The member removes the stale -wal/-shm files and its raft segments itself.
# usage: start-member.sh RUN SIZE member-args...
set -euo pipefail
run=$1; size=$2; shift 2
mkdir -p /data/run /data/log /data/results
cp /data/seed/$size.db /data/run/store.db
setsid nohup /data/bin/storespike member --run "$run" --size "$size" --db /data/run/store.db --raft "/data/run/raft-$run" "$@" >"/data/log/$run.log" 2>&1 < /dev/null &
echo started
