#!/usr/bin/env bash
# Part 2, the sizing grid with the best combination, 180 s per cell, every sync a full flush.
# Then the one-proposal-at-a-time ceiling (60 s) at each size, and the 1,000,000-object row at two cheaper sync costs.
cd "$(dirname "$0")"; . ./best.env
T=${T:-180}
for s in homelab 1k 5k 15k; do
  for r in 10 100 300 1000 2000 5000; do
    case "$s:$r" in 5k:5000|15k:5000) continue;; esac
    ./run.sh p2-$s-$r $s $r $T --ckpt inc
  done
  ./run.sh p2-$s-b2 $s b2 60 --ckpt inc
done
for c in barrier fsync; do
  for r in 300 1000 2000 5000; do
    RAFT_SYNC=$c SQLITE_FULLFSYNC=0 ./run.sh p2-5k-$r-$c 5k $r $T --ckpt inc
  done
  RAFT_SYNC=$c SQLITE_FULLFSYNC=0 ./run.sh p2-5k-b2-$c 5k b2 60 --ckpt inc
done
