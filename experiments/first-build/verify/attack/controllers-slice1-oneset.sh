#!/bin/bash
# The controller model, slice 1, attacks 2 and 3, and two of the verifier's own: one changeset
# that deletes a referrer and its target, a reference made or dropped in the changeset that
# deletes its target, and an approval of a delete across a change in what holds the object.
# Each case prints HELD or DEFEATED.
#
#   NEXTGEN=/path/to/nextgen W=/empty/dir bash verify/attack/controllers-slice1-oneset.sh
#
# O1. pg mounts db and pg2 mounts db2, both running on the fake node n1, which is stopped
#     (SIGSTOP). One changeset deletes pg then db; another deletes db2 then pg2. Each is
#     accepted and says what waits; no volume's tombstone or set aside comes before its
#     workload's tombstone.
# O2. A new referrer in the changeset that deletes its target, in both orders: a put of a
#     workload mounting v1 with a delete of v1.
# O3. A live workload w2 mounts v2 and runs. One changeset rewrites w2 without the mount and
#     deletes v2, while the node is stopped and w2's instance still has v2 mounted. Is the
#     node told to set v2 aside before w2's old execution is stopped?
# O4. Approvals. (a) A delete of db3 approved while its referrer pg3 retires (the plan says
#     waits), applied after pg3 has retired. (b) A delete of v4 approved while nothing refers to
#     it, applied while a live workload mounts it, and again while that workload retires.
#     (c) A delete of v5 approved; v5 is deleted and made again under the name; the approval
#     is applied.
. "$(dirname "$0")/controllers-slice1-common.sh"
B=$W/o
up "$B" || exit 2
tenant demo >/dev/null
cs demo "$(P volume db "$V")" "$(P workload pg "$(wl "[$(m db /data)]" "[]")")" "$(P volume db2 "$V")" "$(P workload pg2 "$(wl "[$(m db2 /data)]" "[]")")" \
	"$(P volume v2 "$V")" "$(P workload w2 "$(wl "[$(m v2 /data)]" "[]")")" "$(P volume db3 "$V")" "$(P workload pg3 "$(wl "[$(m db3 /data)]" "[]")")"
committed || { say "setup refused: $OUT"; exit 2; }
node "$B.f1" "pg=ok,pg2=ok,w2=ok,pg3=ok,w4=ok"
for w in pg pg2 w2 pg3; do waitview 30 converged view workload $w --tenant demo --field outcome.state || { say "$w never converged"; exit 2; }; done
for x in "PG workload pg" "DB volume db" "PG2 workload pg2" "DB2 volume db2" "W2 workload w2" "V2 volume v2" "PG3 workload pg3" "DB3 volume db3"; do
	set -- $x
	eval "$1=\$(idof $2 $3 demo)"
done
freeze

say "== O1: one changeset, both orders, the referrer held"
cs demo "$(Dl workload pg)" "$(Dl volume db)"
committed && has "db waits for workload pg $PG (retiring), through mounts[0].volume" && has "retire volume db" && has "retire workload pg" &&
	held "O1 delete pg then db: accepted; db waits for pg; both print retire, not retired" || bad "O1 delete pg then db: $(say "$OUT" | grep -E 'error|waits|retire' | tr '\n' '|')"
CSA=$(changeset)
cs demo "$(Dl volume db2)" "$(Dl workload pg2)"
committed && has "db2 waits for workload pg2 $PG2 (retiring), through mounts[0].volume" && held "O1a delete db2 then pg2: accepted; db2 waits for pg2" || bad "O1a delete db2 then pg2: $(say "$OUT" | grep -E 'error|waits|retire' | tr '\n' '|')"
for x in "$PG" "$DB" "$PG2" "$DB2"; do [ "$(state "$x")" = retiring ] || bad "O1b $x is $(state "$x") with the node stopped"; done
[ "$(outcome "$CSA")" = progressing ] && held "O1b all four retiring; the changeset's outcome is progressing" || bad "O1b the outcome reads $(outcome "$CSA")"
nodangle "O1c with the node stopped"

say "== O2: a new referrer in the changeset that deletes its target"
cs demo "$(P volume v1 "$V")"
V1=$(idof volume v1 demo)
for order in put-first delete-first; do
	if [ $order = put-first ]; then
		cs demo "$(P workload n1w "$(wl "[$(m v1 /data)]" "[]")")" "$(Dl volume v1)"
	else
		cs demo "$(Dl volume v1)" "$(P workload n1w "$(wl "[$(m v1 /data)]" "[]")")"
	fi
	if committed; then
		bad "O2 $order: a put of a workload mounting v1 with a delete of v1 commits: v1 is $(state "$V1"); $(say "$OUT" | grep -E 'insert|retire' | tr '\n' '|')"
	else
		held "O2 $order: refused: $(say "$OUT" | grep -E '^error' | head -1 | cut -c1-110)"
	fi
done
nx status
note "status: $(say "$OUT" | grep -i 'failed' | tr '\n' '|')"
nodangle "O2"

say "== O3: a mount dropped and its volume deleted in one changeset, the instance still running"
cs demo "$(P workload w2 "$(wl "[]" "[]")")" "$(Dl volume v2)"
if committed; then
	note "accepted: $(say "$OUT" | grep -E 'update|retire|waits' | tr '\n' '|'); v2 is $(state "$V2")"
	n0=$(wc -l <"$B.f1/log")
else
	note "refused: $(say "$OUT" | grep error | head -2 | tr '\n' '|')"
fi

say "== O4a: a delete approved while its referrer retires"
cs demo "$(Dl workload pg3)"
printf '{"changes": [%s]}\n' "$(Dl volume db3)" >"$W/del-db3.json"
nx approve -f "$W/del-db3.json" --tenant demo
AP=$(say "$OUT" | sed -n 's/^approval \([0-9a-f-]*\).*/\1/p' | head -1)
has "db3 waits for workload pg3" && held "O4a the approval's plan says db3 waits for pg3" || note "O4a the approval's output has no waits line: $(say "$OUT" | head -6 | tr '\n' '|')"

thaw
for x in "$DB" "$DB2" "$PG3"; do waitstate "$x" retired 40 || bad "O1d $x is $(state "$x") 40 s after the node continued"; done
nx decisions --from 1.0 --tenant demo
DEC=$OUT
for pair in "pg db" "pg2 db2"; do
	set -- $pair
	a=$(say "$DEC" | grep -n "tombstone workload $1 retired" | head -1 | cut -d: -f1)
	b=$(say "$DEC" | grep -n "volume_node $2 node n1 aside" | head -1 | cut -d: -f1)
	c=$(say "$DEC" | grep -n "tombstone volume $2 retired" | head -1 | cut -d: -f1)
	[ -n "$a" ] && [ -n "$b" ] && [ -n "$c" ] && [ "$a" -lt "$b" ] && [ "$b" -lt "$c" ] && held "O1d $1's tombstone, then $2 set aside, then $2's tombstone" || bad "O1d the order for $1 and $2: lines $a, $b, $c"
done
case $(outcome "$CSA") in converged*) held "O1e the changeset's outcome converged" ;; *) bad "O1e the outcome reads $(outcome "$CSA")" ;; esac
nodangle "O1f after the node continued"

if [ -n "${n0:-}" ]; then
	sleep 4
	L=$(tail -n +$((n0 + 1)) "$B.f1/log")
	note "O3 the node's log after it continued (w2 and v2): $(say "$L" | grep -nE 'w2|v2' | head -8 | tr '\n' '|')"
	note "O3 v2 is $(state "$V2"); decisions on w2 and v2: $(say "$DEC" | grep -E 'w2/0|v2' | sed 's/ controller:/ /' | cut -c1-150 | tail -5 | tr '\n' '|')"
fi

say "== O4a, continued: the approval applied after pg3 retired"
nx apply --approval "$AP" --tenant demo
if [ "$CODE" = 0 ]; then
	note "applied: $(say "$OUT" | grep -E 'retire|waits' | tr '\n' '|')"
	waitstate "$DB3" retired 30 && held "O4a the approved delete applies once pg3 has retired, and db3 retires" || bad "O4a db3 is $(state "$DB3")"
else
	note "O4a the approval is refused after pg3 retired: $(say "$OUT" | head -3 | tr '\n' '|')"
fi

say "== O4b: approved while unused, applied while mounted"
cs demo "$(P volume v4 "$V")"
V4=$(idof volume v4 demo)
printf '{"changes": [%s]}\n' "$(Dl volume v4)" >"$W/del-v4.json"
nx approve -f "$W/del-v4.json" --tenant demo
AP4=$(say "$OUT" | sed -n 's/^approval \([0-9a-f-]*\).*/\1/p' | head -1)
note "the approval's plan: $(say "$OUT" | grep -E '^- |waits|retire' | tr '\n' '|')"
cs demo "$(P workload w4 "$(wl "[$(m v4 /data)]" "[]")")"
waitview 30 converged view workload w4 --tenant demo --field outcome.state
nx apply --approval "$AP4" --tenant demo
[ "$CODE" != 0 ] && held "O4b with a live workload mounting v4 the approved delete is refused: $(say "$OUT" | grep -E '^error' | head -1 | cut -c1-90)" || bad "O4b the approved delete of v4 applied while a live workload mounts it"
freeze
cs demo "$(Dl workload w4)"
nx apply --approval "$AP4" --tenant demo
if [ "$CODE" = 0 ]; then
	note "O4b with w4 retiring, the delete approved while v4 was unused applies: $(say "$OUT" | grep -E 'retire|waits' | tr '\n' '|')"
	[ "$(state "$V4")" = retiring ] && held "O4b v4 is retiring and waits for w4: its teardown has not begun" || bad "O4b v4 is $(state "$V4") while w4 retires"
else
	note "O4b with w4 retiring the approval is refused: $(say "$OUT" | head -2 | tr '\n' '|')"
fi
thaw
waitstate "$V4" retired 40 || note "v4 is $(state "$V4")"

say "== O4c: approved, then the name passes to a new object"
cs demo "$(P volume v5 "$V")"
V5=$(idof volume v5 demo)
printf '{"changes": [%s]}\n' "$(Dl volume v5)" >"$W/del-v5.json"
nx approve -f "$W/del-v5.json" --tenant demo
AP5=$(say "$OUT" | sed -n 's/^approval \([0-9a-f-]*\).*/\1/p' | head -1)
cs demo "$(Dl volume v5)"
cs demo "$(P volume v5 "$V")"
V5N=$(idof volume v5 demo)
nx apply --approval "$AP5" --tenant demo
if [ "$CODE" = 0 ] && [ "$(state "$V5N")" != live ]; then
	bad "O4c an approval of the delete of v5 ($V5) deleted the new v5 ($V5N), an object the approver did not see: $(say "$OUT" | grep -E 'retire' | tr '\n' '|')"
else
	held "O4c the approval does not delete the new v5: exit $CODE: $(say "$OUT" | grep -E '^error' | head -1 | cut -c1-100)"
fi
nodangle "O4 at the end"
stopfake
stop
summary
