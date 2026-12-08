#!/usr/bin/env bash
# Part 1, items 2, 3, 5 and 6 again on top of item 1's winner (1 MiB background steps, the database file
# fsynced after each), because single runs on the cheap case's checkpoint varied by up to 60 ms.
# IDX variants are dropped on the run's copy and then VACUUMed.
cd "$(dirname "$0")"
T=${T:-120}
export CK_STEP=1048576 CK_BGSYNC=fsync
for r in 300 2000; do
  ./run.sh p1c-win-$r 5k $r $T --ckpt inc
  IDX=one ./run.sh p1c-idx1-$r 5k $r $T --ckpt inc
  IDX=none ./run.sh p1c-idx0-$r 5k $r $T --ckpt inc
  HIST=rev ./run.sh p1c-histrev-$r 5k $r $T --ckpt inc
  SQLITE_PAGESIZE=16384 ./run.sh p1c-page16k-$r 5k $r $T --ckpt inc
  SQLITE_PAGESIZE=8192 ./run.sh p1c-page8k-$r 5k $r $T --ckpt inc
done
IDFMT=v7 DMIX=create ./run.sh p1c-id-v7-create-300 5k 300 $T --ckpt inc
IDFMT=rand DMIX=create ./run.sh p1c-id-rand-create-300 5k 300 $T --ckpt inc
