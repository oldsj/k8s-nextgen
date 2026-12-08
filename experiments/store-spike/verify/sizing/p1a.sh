#!/usr/bin/env bash
# Part 1, baselines and item 1 (checkpoint shape), 1,000,000 objects, 300/s and 2,000/s, 120 s each.
cd "$(dirname "$0")"
T=${T:-120}
for r in 300 2000; do
  ./run.sh p1-base-in-$r 5k $r $T --ckpt bg            # the cheap case: 16 MiB autocheckpoint in COMMIT, background pass every 1 s
  ./run.sh p1-base-app-$r 5k $r $T --ckpt app          # the same 16 MiB checkpoint, on the apply goroutine after COMMIT (timed)
  ./run.sh p1-base-auto-$r 5k $r $T --ckpt auto        # SQLite's default: 4 MiB autocheckpoint in COMMIT
  for st in 262144 1048576 4194304; do
    CK_STEP=$st ./run.sh p1-inc$((st/1024))k-$r 5k $r $T --ckpt inc
  done
done
