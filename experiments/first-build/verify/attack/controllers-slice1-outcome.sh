#!/bin/bash
# The controller model, slice 1, attack 5's last part: the build log's "Found wrong", first
# item. The server is killed (kill -9, the crash point apply-after) at the Kth entry after a
# held delete's holder lets go, for K from 1 to 5 on copies of one store, so that one kill
# falls between the tombstone and the decision that converges the delete's outcome. Each K
# prints HELD or DEFEATED.
#
#   NEXTGEN=/path/to/nextgen W=/empty/dir bash verify/attack/controllers-slice1-outcome.sh
#
# Workload pg runs on the fake node n1. The node is stopped, pg is deleted (held by its
# instance), and the server is stopped. For each K, on a copy: the server starts, the crash
# point is armed for its Kth entry, and the node is started against it. After the kill a
# server with --progress-deadline 6s is started, with no node, and the delete's outcome is
# read 2 s and 12 s later.
#
# Then the same with a volume: pg mounts db, both deleted in one changeset with the node
# stopped. For each K from 1 to 8 the server is killed at the Kth entry after the node
# returns. After the kill and a start: no stored reference names a tombstoned object, and db
# is not retired before pg. The node is started again, both retire, and each outcome is read.
. "$(dirname "$0")/controllers-slice1-common.sh"
B=$W/x
up "$B" || exit 2
tenant demo >/dev/null
cs demo "$(P workload pg "$(wl "[]" "[]")")"
node "$B.f" "pg=ok"
waitview 30 converged view workload pg --tenant demo --field outcome.state || { say "pg never converged"; exit 2; }
PG=$(idof workload pg demo)
freeze
cs demo "$(Dl workload pg)"
CSP=$(changeset)
note "pg is $(state "$PG"); its delete reads $(outcome "$CSP")"
stop
killfake
for K in ${KS:-1 2 3 4 5}; do
	C=$W/k$K
	rm -rf "$C" "$C.f"; cp -R "$B" "$C"; cp "$B.secrets.key" "$C.secrets.key"; cp -R "$B.f" "$C.f"
	up "$C" || exit 2
	nx test crash "apply-after@$K"
	node "$C.f" "pg=ok"
	i=0
	while kill -0 "$PID" 2>/dev/null && [ $i -lt 100 ]; do i=$((i + 1)); sleep 0.1; done
	killfake
	if kill -0 "$PID" 2>/dev/null; then note "K=$K: fewer than $K entries in 10 s; pg is $(state "$PG")"; stop; continue; fi
	wait "$PID" 2>/dev/null; PID=""
	up "$C" --progress-deadline 6s || exit 2
	sleep 2
	s=$(state "$PG"); o=$(outcome "$CSP"); l=$(last)
	sleep 10
	o2=$(outcome "$CSP")
	nx decisions --from 1.0 --tenant demo
	note "K=$K: after the kill and a start, pg is $s at last index $l, its delete \"$o\"; 10 s later \"$(say "$o2" | cut -c1-60)\"; decisions: $(say "$OUT" | grep -E 'stopped|tombstone|outcome pg' | sed 's/ controller:/ /; s/: .*\[/ [/' | tail -3 | tr '\n' '|')"
	if [ "$s" = retired ] && [ "$o2" = progressing ]; then
		bad "K=$K: pg is retired and its delete's outcome still reads progressing 12 s after a start with --progress-deadline 6s: it neither converges nor fails"
	elif [ "$s" = retired ]; then
		held "K=$K: pg is retired and its delete reads \"$o2\""
	fi
	stop
done

say "== with a volume: a kill at each of the entries that retire pg and db"
B=$W/y
up "$B" || exit 2
tenant demo >/dev/null
cs demo "$(P volume db "$V")" "$(P workload pg "$(wl "[$(m db /data)]" "[]")")"
node "$B.f" "pg=ok"
waitview 30 converged view workload pg --tenant demo --field outcome.state || { say "pg never converged"; exit 2; }
PG=$(idof workload pg demo)
DB=$(idof volume db demo)
freeze
cs demo "$(Dl workload pg)" "$(Dl volume db)"
CS=$(changeset)
stop
killfake
for K in ${KS2:-1 2 3 4 5 6 7 8}; do
	C=$W/v$K
	rm -rf "$C" "$C.f"; cp -R "$B" "$C"; cp "$B.secrets.key" "$C.secrets.key"; cp -R "$B.f" "$C.f"
	up "$C" || exit 2
	nx test crash "apply-after@$K"
	node "$C.f" "pg=ok"
	i=0
	while kill -0 "$PID" 2>/dev/null && [ $i -lt 100 ]; do i=$((i + 1)); sleep 0.1; done
	killfake
	if kill -0 "$PID" 2>/dev/null; then note "K=$K: fewer than $K entries in 10 s; pg $(state "$PG"), db $(state "$DB")"; stop; continue; fi
	wait "$PID" 2>/dev/null; PID=""
	up "$C" --progress-deadline 6s || { bad "K=$K: the server does not start after the kill: $(tail -2 "$C.err" | tr '\n' '|')"; continue; }
	d=$(dangling); p=$(state "$PG"); dd=$(state "$DB"); l=$(last)
	[ -z "$d" ] || bad "K=$K: after the kill, a dangling reference: $d"
	[ "$dd" = retired ] && [ "$p" != retired ] && bad "K=$K: after the kill db is retired while pg is $p"
	node "$C.f" "pg=ok"
	waitstate "$DB" retired 30 || bad "K=$K: db is $(state "$DB") and pg $(state "$PG") 30 s after the kill, with the node back"
	sleep 10
	d=$(dangling)
	[ -z "$d" ] || bad "K=$K: at the end, a dangling reference: $d"
	nx explain --changeset "$CS"
	o=$(say "$OUT" | grep -E '^ *outcome: ' | sed 's/^ *outcome: //' | cut -c1-40 | tr '\n' '|')
	note "K=$K: killed with pg $p, db $dd at last index $l; then pg $(state "$PG"), db $(state "$DB"); the outcomes: $o"
	case $o in *progressing*) bad "K=$K: both objects are retired and an outcome of the delete still reads progressing 10 s past a start with --progress-deadline 6s: $o" ;; *) held "K=$K: no dangling reference, db never retired before pg, both retired, outcomes decided" ;; esac
	killfake
	stop
done
summary
