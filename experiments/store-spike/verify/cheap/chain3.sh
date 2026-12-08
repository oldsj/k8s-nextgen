#!/usr/bin/env bash
# run 4: 300/s for 10 minutes on the 1,000,000-object seed (907 MB), checkpoints on the apply goroutine after COMMIT
#        (ckpt=app, so each checkpoint is timed on its own), plus the same 3 minutes on the homelab seed for comparison
# run 5: run 2 (2,000/s, committed checkpoint mode) with the raft log and SQLite on a RAM disk
cd "$(dirname "$0")"
export SQLITE_FULLFSYNC=1 RAFT_SYNC=full
A="--sendfirst --applyfirst"
./run.sh r4-homelab-app homelab $A --deadline 5m --steps 300:180 --ckpt app
./run.sh r4-1m-app 5k $A --deadline 13m --steps 300:600 --ckpt app
dev=$(hdiutil attach -nomount ram://6291456 | awk '{print $1}')
diskutil erasevolume HFS+ cheapram $dev >/dev/null
export RAMDISK=/Volumes/cheapram
$(dirname "$BIN")/syncbench $RAMDISK 10000 fullfsync > results/r5-syncbench-ram.txt 2>&1 || true
LOC=ram ./run.sh r5-ram-in homelab $A --deadline 5m --steps 2000:180 --ckpt bg
hdiutil detach $dev
