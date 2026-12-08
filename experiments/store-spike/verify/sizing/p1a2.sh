#!/usr/bin/env bash
# Part 1, item 1 continued: the restart checkpoint. SQLite syncs the database file only when a checkpoint
# copies the whole log, so the background's partial checkpoints leave their pages dirty in the OS cache
# and the apply loop's final copy flushes them all. CK_BGSYNC syncs the database file after each partial checkpoint.
cd "$(dirname "$0")"
T=${T:-120}
for r in 300 2000; do
  for bs in fsync full; do
    for st in 1048576 4194304; do
      CK_BGSYNC=$bs CK_STEP=$st ./run.sh p1-inc$((st/1024))k-sync$bs-$r 5k $r $T --ckpt inc
    done
  done
done
./run.sh p1-base-auto-300-rerun 5k 300 $T --ckpt auto
