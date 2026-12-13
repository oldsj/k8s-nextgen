#!/usr/bin/env bash
# The halt: an entry the applier cannot apply, written into the log by hand with every checksum
# right (forge-entry.py), then two starts. Does the member stop, stay stopped, and skip nothing?
# $1: higher-release or garbage. $2: kill or clean (how the member stopped before the entry).
# $3: then-valid, to put a valid entry after the bad one.
. "$(dirname "$0")/lib.sh"
WHAT=${1:-higher-release}; HOW=${2:-kill}
D=$V/d7; M=$D/member; rm -rf "$D"; mkdir -p "$D"
start "$M" "$D/log.txt" || exit 1
load 2 8 "$D/a1.txt" >/dev/null; status | grep -o '"last_log":[0-9]*,"committed":[0-9]*,"applied":[0-9]*'
if [ "$HOW" = clean ]; then stopm; else killm; fi
python3 -I "$V/forge-entry.py" "$M/log" "$WHAT" ${3:+"$3"} || exit 1
"$NGSTORE" verify --dir "$M" | cut -c1-200
for n in 1 2; do
    sums "$M" >"$D/before.sums"; : >"$D/try.log"
    "$NGSTORE" run --dir "$M" --listen "127.0.0.1:$PORT" >"$D/try.log" 2>&1 &
    PID=$!
    seen=""
    for i in $(seq 1 60); do
        kill -0 "$PID" 2>/dev/null || break
        s=$(curl -s -m 1 "$URL/status" | grep -o '"last_log":[0-9]*,"committed":[0-9]*,"applied":[0-9]*,"change":[0-9]*,"ready":[a-z]*,"halted":[^,]*'); [ -n "$s" ] && seen=$s
        sleep 0.1
    done
    if kill -0 "$PID" 2>/dev/null; then echo "start $n: STILL RUNNING after 6 s: $seen"; curl -s -m 5 -X POST -H 'content-type: application/json' -d '{}' "$URL/commit" | cut -c1-120; echo; killm; else wait "$PID"; echo "start $n: exited $? ; last status seen: ${seen:-none}"; PID=""; fi
    grep -v 'features\|listening' "$D/try.log" | cut -c1-330
    sums "$M" >"$D/after.sums"; echo "  folder across start $n: $(cmp -s "$D/before.sums" "$D/after.sums" && echo unchanged || diff "$D/before.sums" "$D/after.sums" | grep -c '^[<>]') changed lines; marker $([ -f "$M/state.clean" ] && echo there || echo gone)"
done
echo "rebuild: $("$NGSTORE" rebuild --dir "$M" --out "$D/r.db" 2>&1 | cut -c1-200)"
rm -rf "$D"
