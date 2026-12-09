#!/usr/bin/env bash
# One single-member sizing run natively on macOS (the laptop's internal NVMe, APFS).
# usage: run.sh NAME SIZE(homelab|1k|5k|15k) RATE SECONDS [member args...]
#   RATE=b2 runs one proposal at a time (closed loop) for SECONDS.
# env: RAFT_SYNC=full|barrier|fsync    the Raft log's sync call (default full = F_FULLFSYNC)
#      SQLITE_FULLFSYNC=1               SQLite's commits and checkpoints use F_FULLFSYNC (default 1 here)
#      IDFMT=seq|rand|v7  SQLITE_PAGESIZE=4096|8192|16384   choose the seed (cached per variant in $W/seed)
#      IDX, HIST, SPLIT, DMIX, MAXBATCH, LINGER_US, CK_*    see storespike/sizing.go
#      W (work dir on the disk), BIN (darwin/arm64 build of storespike from this folder's patch)
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
W=${W:?set W to a work directory on the disk under test}
BIN=${BIN:?set BIN to the storespike binary}
DEC=${DEC:-$HERE/../scripts/decompose.py}
run=$1; size=$2; rate=$3; secs=$4; shift 4
export SQLITE_FULLFSYNC=${SQLITE_FULLFSYNC:-1} RAFT_SYNC=${RAFT_SYNC:-full}
ps_=${SQLITE_PAGESIZE:-4096}; idf=${IDFMT:-seq}
seed=$W/seed/$size-$idf-p$ps_.db
mkdir -p $W/seed $HERE/results $W/res
if [ ! -f $seed ]; then
  echo "seeding $seed"; t=$(date +%s)
  SQLITE_FULLFSYNC=0 $BIN seed --seedsize $size --out $seed 2>&1 | tail -1
  echo "seeded in $(( $(date +%s) - t )) s, $(du -h $seed | cut -f1)"
fi
d=$W/run/$run; rm -rf $d; mkdir -p $d
# DBDIR (Part 4): the database and its write-ahead log go there (a RAM disk); the Raft log stays in $d on the drive.
dbd=$d; [ -n "${DBDIR:-}" ] && { dbd=$DBDIR/$run; rm -rf $dbd; mkdir -p $dbd; }
cp $seed $dbd/store.db   # a real copy (not an APFS clone), so the run writes its own blocks
# every block device's cumulative "Bytes (Write)", before and after (the first is the internal drive)
wctr() { ioreg -c IOBlockStorageDriver -r -w0 -d1 | grep -o '"Bytes (Write)"=[0-9]*' | cut -d= -f2 | tr '\n' ' '; }
out=$HERE/results/$run.txt
if [ "$rate" = b2 ]; then sc="--scenario b2 --dur ${secs}s"; else sc="--steps $rate:$secs"; fi
{ echo "run=$run size=$size rate=$rate secs=$secs RAFT_SYNC=$RAFT_SYNC SQLITE_FULLFSYNC=$SQLITE_FULLFSYNC pagesize=$ps_ IDFMT=$idf DMIX=${DMIX:-update} IDX=${IDX:-three} HIST=${HIST:-idrev} SPLIT=${SPLIT:-0} MAXBATCH=${MAXBATCH:-2000} LINGER_US=${LINGER_US:-0} CK_STEP=${CK_STEP:-} CK_RESTART=${CK_RESTART:-} CK_CAP=${CK_CAP:-} args=$*"
  echo "start $(date '+%F %T') $(uptime | sed 's/.*load/load/')"; echo "DBDIR=${DBDIR:-} drive writes before: $(wctr)"; } > $out
STORE_RESULTS=$W/res GOMAXPROCS=${GOMAXPROCS:-4} $BIN member --run $run --size $size --db $dbd/store.db --raft $d/raft --id 1 \
  --peers 127.0.0.1:7001 --trace $W/res/$run-trace.csv --sendfirst --applyfirst --deadline $((secs+400))s $sc "$@" > $W/res/$run.log 2>&1 &
pid=$!
# watchdog: stop the run if its files pass LIMIT_KB (default 6 GB); sample load, WAL, RSS and CPU every 10 s
maxwal=0; maxrss=0; LIMIT_KB=${LIMIT_KB:-6000000}
while kill -0 $pid 2>/dev/null; do
  sz=$(du -sk $d | cut -f1)
  w=$(stat -f %z $dbd/store.db-wal 2>/dev/null || echo 0); [ $w -gt $maxwal ] && maxwal=$w
  r=$(ps -o rss= -p $pid 2>/dev/null | tr -d ' '); r=${r:-0}; [ $r -gt $maxrss ] && maxrss=$r
  if [ $sz -gt $LIMIT_KB ]; then echo "watchdog: $d is ${sz} KB, killing" >> $out; kill $pid; fi
  echo "$(date +%T) files_kb=$sz wal=$w rss_kb=$r cpu=$(ps -o %cpu= -p $pid 2>/dev/null) $(uptime | sed 's/.*load averages*: //')" >> $W/res/$run.samples
  sleep 10
done
wait $pid
{ echo "end   $(date '+%F %T') $(uptime | sed 's/.*load/load/')"; echo "drive writes after: $(wctr)"
  echo "max WAL sampled: $((maxwal/1048576)) MB; max RSS sampled: $((maxrss/1024)) MB; files at end: $(du -sh $d | cut -f1)"
  grep -h "pragmas\|warmed\|sizing:\|prepared\|watchdog\|deadline" $W/res/$run.log
  awk 'NR==1||NR%3==0' $W/res/$run.samples | tail -6
  python3 $HERE/summ.py $W/res/$run-m1-summary.json
  echo; [ -s $W/res/$run-trace.csv ] && python3 $DEC $W/res/$run-trace.csv --skip ${SKIP:-5}
} >> $out 2>&1
mv $W/res/$run-m1-summary.json $HERE/results/ 2>/dev/null
mv $W/res/$run-m1.csv $HERE/results/ 2>/dev/null
mv $W/res/$run.samples $HERE/results/ 2>/dev/null
rm -rf $d $dbd $W/res/$run-trace.csv $W/res/$run*.csv $W/res/$run.log
sed -n '1,40p' $out
