#!/usr/bin/env bash
# Step 2: is it real? Evidence from files on disk and from the machine, not from tb's printing.
set -uo pipefail
. "$(dirname "$0")/lib.sh"
trap 'real_stop >/dev/null 2>&1; cleanup_all' EXIT
build || exit 1
fresh; start_server || { echo server failed; exit 1; }
real_agent start
sleep 1
echo "== apply hello"
"$TB" apply -f "$TBDIR/examples/hello.json" --request-id ev-1
echo "== apply crash"
"$TB" apply -f "$TBDIR/examples/crash.json" --request-id ev-2
echo "== retry ev-1 three times"
for i in 1 2 3; do "$TB" apply -f "$TBDIR/examples/hello.json" --request-id ev-1; done
sleep 0.5
echo "== raft.db: entries, types, hard state"
qr "select count(*), min(idx), max(idx) from entries"
qr "select idx, term, type, coalesce(json_extract(data,'$.type'),'(conf/empty)'), coalesce(json_extract(data,'$.cause'),''), coalesce(json_array_length(data,'$.rows'),0) from entries order by idx"
qr "select term, vote, commit_ from hardstate"
echo "== state.db: applied index, rows per log index (history) vs rows per raft entry"
q "select key, value from meta"
q "select log_index, count(*) from history group by log_index order by log_index" > /tmp/hist.$$ 2>/dev/null || true
q "select log_index, count(*) from history group by log_index order by log_index" > "$RUN/hist.txt"
qr "select idx, json_array_length(data,'$.rows') from entries where type=0 and length(data)>0 and json_array_length(data,'$.rows')>0 order by idx" | sed 's/|/|/' > "$RUN/raftrows.txt"
if diff "$RUN/hist.txt" "$RUN/raftrows.txt" >/dev/null; then echo "history rows per index == raft entry rows per index: MATCH"; else echo "MISMATCH"; diff "$RUN/hist.txt" "$RUN/raftrows.txt"; fi
echo "objects: $(q 'select count(*) from objects')  history: $(q 'select count(*) from history')  raft rows total: $(qr "select sum(json_array_length(data,'\$.rows')) from entries where type=0 and length(data)>0")"
echo "changesets:"; q "select id, actor, request_id, substr(content_hash,1,12), log_index from changesets"
echo "every object's log_index exists in raft.db with its id:"
q "select id, log_index from objects" | while IFS='|' read id li; do
  n=$(qr "select count(*) from entries, json_each(entries.data,'\$.rows') r where idx=$li and json_extract(r.value,'\$.id')='$id'")
  [ "$n" = 1 ] || echo "  object $id at $li NOT in raft entry"; done; echo "  (checked)"
echo "== the machine: runsc list, process tree, the sandbox's own uname, output file"
invm 'runsc --root /run/tbv-runsc list'
C=$(invm 'runsc --root /run/tbv-runsc list -quiet | grep "^tb-" | head -1')
echo "container $C"
invm "runsc --root /run/tbv-runsc state $C | head -12"
invm "ps -eo pid,ppid,user,cmd --forest | grep -E 'runsc|tb-linux|sleep' | grep -v grep | cut -c1-200"
echo "-- runsc exec uname inside the sandbox:"; invm "runsc --root /run/tbv-runsc exec $C uname -a"
echo "-- host kernel:"; invm 'uname -a'
echo "-- ps inside the sandbox:"; invm "runsc --root /run/tbv-runsc ps $C"
echo "-- container log file on the machine:"; invm "cat /var/lib/tbv/logs/$C.log"
echo "-- crash container log and exit file:"; invm 'for f in /var/lib/tbv/logs/*.log; do echo "$f:"; cat $f; done; ls /var/lib/tbv/state/'
