#!/usr/bin/env bash
# Repeats for the cells the answers rest on: 10 minutes, three times, best combination; full flush unless marked.
# First the rerun of p2-15k-10 (another task's sync load overlapped the first run).
cd "$(dirname "$0")"; . ./best.env
./run.sh p2-15k-10-rerun 15k 10 180 --ckpt inc
for i in 1 2 3; do
  for c in homelab:1000 1k:1000 5k:1000 15k:300; do
    s=${c%:*}; r=${c#*:}
    ./run.sh p3-$s-$r-$i $s $r 600 --ckpt inc
  done
  # The 1,000,000-object row at the two cheaper sync costs, at the highest rate that passed in the grid.
  for c in barrier fsync; do
    RAFT_SYNC=$c SQLITE_FULLFSYNC=0 ./run.sh p3-5k-2000-$c-$i 5k 2000 600 --ckpt inc
  done
done
