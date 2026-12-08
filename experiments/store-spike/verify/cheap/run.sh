#!/usr/bin/env bash
# One single-member run natively on macOS (the laptop's internal NVMe, APFS).
# usage: run.sh NAME SIZE(homelab|5k) [member args...]
# env: RAFT_SYNC=full|barrier|fsync (raft log sync; default full = F_FULLFSYNC)
#      SQLITE_FULLFSYNC=1 (PRAGMA fullfsync and checkpoint_fullfsync on every connection)
#      LOC=disk|ram (where the raft log and SQLite's files live; ram = a RAM disk mounted at $RAMDISK)
#      W (work dir on the disk), BIN (darwin/arm64 build of the instrumented storespike)
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
W=${W:?set W to a work directory on the disk under test}
BIN=${BIN:?set BIN to the storespike binary}
DEC=${DEC:-$HERE/../scripts/decompose.py}
run=$1; size=$2; shift 2
LOC=${LOC:-disk}
base=$W; [ "$LOC" = ram ] && base=${RAMDISK:?}
mkdir -p $W/seed $HERE/results
[ -f $W/seed/$size.db ] || $BIN seed --seedsize $size --out $W/seed/$size.db 2>&1 | tail -1
d=$base/run/$run; rm -rf $d; mkdir -p $d $W/res
cp $W/seed/$size.db $d/store.db   # a real copy (not an APFS clone), so the run writes its own blocks
out=$HERE/results/$run.txt
{ echo "run=$run size=$size LOC=$LOC RAFT_SYNC=${RAFT_SYNC:-full} SQLITE_FULLFSYNC=${SQLITE_FULLFSYNC:-0} args=$*"
  echo "start $(date '+%F %T') $(uptime | sed 's/.*load/load/')"; } > $out
STORE_RESULTS=$W/res GOMAXPROCS=${GOMAXPROCS:-4} $BIN member --run $run --size $size --db $d/store.db --raft $d/raft --id 1 \
  --peers 127.0.0.1:7001 --trace $W/res/$run-trace.csv "$@" > $W/res/$run.log 2>&1 &
pid=$!
# watchdog: stop the run if its files pass 4 GB; sample load and WAL size every 10 s
maxwal=0
while kill -0 $pid 2>/dev/null; do
  sz=$(du -sk $d | cut -f1)
  w=$(stat -f %z $d/store.db-wal 2>/dev/null || echo 0); [ $w -gt $maxwal ] && maxwal=$w
  if [ $sz -gt 4000000 ]; then echo "watchdog: $d is ${sz} KB, killing" >> $out; kill $pid; fi
  echo "$(date +%T) files_kb=$sz wal=$w $(uptime | sed 's/.*load averages*: //')" >> $W/res/$run.samples
  sleep 10
done
wait $pid
{ echo "end   $(date '+%F %T') $(uptime | sed 's/.*load/load/')"
  echo "max WAL sampled: $((maxwal/1048576)) MB; files at end: $(du -sh $d | cut -f1)"
  grep -h "pragmas\|warmed\|GOMAXPROCS" $W/res/$run.log
  awk 'NR==1||NR%3==0' $W/res/$run.samples | tail -8
  python3 -c "
import json,sys
s=json.load(open('$W/res/$run-m1-summary.json')) if __import__('os').path.exists('$W/res/$run-m1-summary.json') else {}
for p in s.get('phases',[]):
    sp=p['apply_span_s'] or 1
    print('phase %-6s offered %d applied %d (%.1f/s over %.0f s) p50 %.1f p99 %.1f p99.9 %.1f max %.1f ms' % (p['phase'],p['offered'],p['applied'],p['applied']/sp,sp,p['p50_ms'],p['p99_ms'],p['p999_ms'],p['max_ms']))
print('raft log sync per Ready:', s.get('raftlog_fsync'))
print('bg checkpoints full/partial', s.get('ckpt_full'), s.get('ckpt_partial'), 'max ms', s.get('ckpt_max_ms'))
"
  echo; python3 $DEC $W/res/$run-trace.csv --skip ${SKIP:-5}
} >> $out 2>&1
mv $W/res/$run-m1-summary.json $HERE/results/ 2>/dev/null
mv $W/res/$run-m1.csv $HERE/results/ 2>/dev/null
mv $W/res/$run.samples $HERE/results/ 2>/dev/null
ls $W/res
rm -rf $d $W/res/$run-trace.csv $W/res/$run*.csv
cat $out | head -60
