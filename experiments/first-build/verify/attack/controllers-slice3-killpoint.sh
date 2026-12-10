#!/bin/bash
# The controller model, slice 3, attack 8, one more kill point for slice 1's crash attack.
# controllers-slice1-crash.sh with POINTS=admit-propose leaves pg retiring for ever; that
# script replaces the fake node's process in every round. This script keeps the node's
# process: the server is killed (the crash point admit-propose) at the first decision a
# controller proposes after the node reports that pg's execution stopped, and started again
# on the same address, so the same node process opens a new session.
#
#   NEXTGEN=/path/to/nextgen W=/empty/dir bash verify/attack/controllers-slice3-killpoint.sh
#   REPLACE=1 ...   # replace the node's process after the kill, as the slice 1 script does
#
# K1. Does pg retire, and what does explain say it waits on if not?
. "$(dirname "$0")/controllers-slice3-common.sh"
X=$ROOT/examples/controllers
B=$W/k
up "$B" || exit 2
ADDR=$(cat "$D/nextgen.addr")
tenant demo >/dev/null
node "$B.f" "pg=ok"
nx apply -f "$X/pg.json" --tenant demo
waitconv pg demo
PG=$(idof workload pg demo)
freeze
nx delete workload pg --tenant demo
sleep 1
nx test crash admit-propose; note "armed: $(say "$OUT" | head -1 | cut -c1-80)"
thaw
i=0; while kill -0 "$PID" 2>/dev/null && [ $i -lt 100 ]; do i=$((i + 1)); sleep 0.1; done
if kill -0 "$PID" 2>/dev/null; then note "the server was not killed in 10 s; pg is $(state "$PG")"; else
	wait "$PID" 2>/dev/null; PID=""
	note "the server was killed at admit-propose: $(grep -h 'crash point' "$B.out" "$B.err" | tail -1 | cut -c1-100)"
	[ "${REPLACE:-0}" = 1 ] && { killfake; note "the node's process is replaced"; }
	up "$B" --listen "$ADDR" || exit 2
	[ "${REPLACE:-0}" = 1 ] && node "$B.f" "pg=ok"
fi
if waitstate "$PG" retired 25; then held "K1 pg retired after a kill at admit-propose${REPLACE:+ (node process replaced: ${REPLACE})}"; else
	ex "$PG"
	bad "K1 pg is $(state "$PG") 25 s after the kill and the start${REPLACE:+ (node process replaced: ${REPLACE})}; sessions open: $(fig sessions_open); instances: $(now instances | cut -c1-150)"
fi
stopfake; stop
summary
