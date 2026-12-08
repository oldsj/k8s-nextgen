#!/usr/bin/env bash
# Part 1, items 2 to 6, 120 s each.
# item 2: distinct pages per 16 MiB background checkpoint at 20k, 200k and 1M objects (300/s),
#         and identity formats with every decision a new object (1M objects, 300/s and 2,000/s)
# items 3, 5, 6: each alone on the cheap case's checkpoint (16 MiB on the apply goroutine, timed)
# item 4: the decision table in its own file, with the incremental checkpointer on both files
cd "$(dirname "$0")"
T=${T:-120}
INC=${INC:-1048576}
for s in homelab 1k 5k; do
  CK_STEP=16777216 CK_RESTART=67108864 CK_CAP=134217728 ./run.sh p2-pages16m-$s $s 300 $T --ckpt inc
done
for r in 300 2000; do
  for f in rand v7; do
    IDFMT=$f DMIX=create CK_STEP=$INC ./run.sh p1-id-$f-create-$r 5k $r $T --ckpt inc
  done
  IDX=one ./run.sh p1-idx1-$r 5k $r $T --ckpt app
  IDX=none ./run.sh p1-idx0-$r 5k $r $T --ckpt app
  HIST=rev ./run.sh p1-histrev-$r 5k $r $T --ckpt app
  SPLIT=1 CK_STEP=$INC ./run.sh p1-split-$r 5k $r $T --ckpt inc
  MAXBATCH=32 ./run.sh p1-batch32-$r 5k $r $T --ckpt app
  LINGER_US=5000 ./run.sh p1-linger5-$r 5k $r $T --ckpt app
  for ps in 8192 16384; do
    SQLITE_PAGESIZE=$ps ./run.sh p1-page$((ps/1024))k-$r 5k $r $T --ckpt app
  done
done
