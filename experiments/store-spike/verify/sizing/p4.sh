#!/usr/bin/env bash
# Part 4: the database and its write-ahead log on a RAM disk (DBDIR), the Raft log on the drive with full flushes.
# Best combination, 180 s, once each. 200,000 objects first.
cd "$(dirname "$0")"; . ./best.env
export DBDIR=${DBDIR:-/Volumes/sizingram}
for s in 1k 5k; do
  for r in 300 1000 2000; do
    ./run.sh p4-$s-$r-ram $s $r 180 --ckpt inc
  done
done
