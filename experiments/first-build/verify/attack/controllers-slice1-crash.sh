#!/bin/bash
# The controller model, slice 1, attacks 4 and 5: a dangling reference by any route, and a
# delete that is held for ever. Each case prints HELD or DEFEATED.
#
#   NEXTGEN=/path/to/nextgen W=/empty/dir bash verify/attack/controllers-slice1-crash.sh
#   POINTS="apply-after log-synced" ...   # the crash points of case C1 (default: these two)
#   ONLY_C1=1 ...                          # stop after case C1
#
# C1. Workload pg mounts volume db on the fake node n1. The node is stopped (SIGSTOP). pg is
#     deleted, the server restarted, db deleted, the server restarted. Then, in rounds: the
#     crash point is armed, the node is started again (a restarted server listens on a new
#     port), the server is killed (kill -9) at the first entry it applies, and started again.
#     A restarted server carries on unarmed, so this does not kill at every entry:
#     controllers-slice1-outcome.sh places the kill between a tombstone and the decision that
#     converges its delete's outcome. After every restart: no stored reference names a
#     tombstoned object, and db is not retired before pg. At the end: each delete's outcome.
# C2. A node that never returns, on a server with --progress-deadline 6s: what a person sees
#     from delete, the outcome past the deadline, and the way out (node remove).
# C3. A hand-made violation: a dependency reference to a retired object written into the
#     database by hand; what debug dbcheck and a start of the server say, and the same with
#     --db-check off, which trusts the file (C3b, a note, not a verdict).
. "$(dirname "$0")/controllers-slice1-common.sh"
POINTS=${POINTS:-"apply-after log-synced"}

setup() { # setup DIR: pg mounting db running on n1; PG and DB set
	up "$1" "${@:2}" || exit 2
	nx get tenant demo --tenant root --field id >/dev/null 2>&1
	[ "$CODE" = 0 ] || tenant demo >/dev/null
	cs demo "$(P volume db "$V")" "$(P workload pg "$(wl "[$(m db /data)]" "[]")")"
	committed || { say "setup refused: $OUT"; exit 2; }
	node "$1.f" "pg=ok"
	waitview 30 converged view workload pg --tenant demo --field outcome.state || { say "pg never converged: $(tail -3 "$1.f/log")"; exit 2; }
	PG=$(idof workload pg demo)
	DB=$(idof volume db demo)
}
# order WHAT: db is never retired while pg is not.
order() {
	local p d
	p=$(state "$PG"); d=$(state "$DB")
	if [ "$d" = retired ] && [ "$p" != retired ]; then bad "$1: db is retired while pg is $p"; else held "$1: pg $p, db $d"; fi
}

for pt in $POINTS; do
	say "== C1 ($pt): a restart or a kill between every pair of entries"
	B=$W/c1-$pt
	setup "$B"
	freeze
	cs demo "$(Dl workload pg)"; CSP=$(changeset)
	stop; up "$B" || exit 2
	nodangle "C1 $pt after delete pg and a restart"
	cs demo "$(Dl volume db)"; CSD=$(changeset)
	committed && held "C1 $pt delete db accepted after the restart: $(say "$OUT" | grep 'waits for' | cut -c1-40)..." || bad "C1 $pt delete db after a restart: $(say "$OUT" | grep error | head -1)"
	stop; up "$B" || exit 2
	nodangle "C1 $pt after delete db and a restart"
	order "C1 $pt both deleted, node stopped"
	# A restarted server listens on a new port, so the node is started again against it: the
	# same node directory, a new process. The crash point is armed before the node starts, so
	# the server is killed at the first entry of every round: one kill for each entry.
	killfake
	kills=0
	for round in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16; do
		[ "$(state "$DB")" = retired ] && [ $round -gt 1 ] && [ "${quiet:-0}" = 1 ] && break
		quiet=0
		nx test crash "$pt"
		node "$B.f" "pg=ok"
		i=0
		while kill -0 "$PID" 2>/dev/null && [ $i -lt 80 ]; do i=$((i + 1)); sleep 0.1; done
		if kill -0 "$PID" 2>/dev/null; then
			note "round $round: no entry in 8 s; pg $(state "$PG"), db $(state "$DB")"
			quiet=1
			killfake
			continue
		fi
		wait "$PID" 2>/dev/null; PID=""
		killfake
		kills=$((kills + 1))
		up "$B" || { bad "C1 $pt: the server does not start after kill $kills: $(tail -2 "$B.err" | tr '\n' '|')"; break; }
		d=$(dangling)
		[ -z "$d" ] || bad "C1 $pt after kill $kills: a dangling reference: $d"
		p=$(state "$PG"); dd=$(state "$DB")
		[ "$dd" = retired ] && [ "$p" != retired ] && bad "C1 $pt after kill $kills: db is retired while pg is $p"
		note "after kill $kills: pg $p, db $dd, last $(last)"
	done
	node "$B.f" "pg=ok"
	waitstate "$DB" retired 40 && held "C1 $pt both retired after $kills kills at $pt" || bad "C1 $pt db is $(state "$DB") and pg $(state "$PG") after $kills kills"
	nodangle "C1 $pt at the end"
	nx get --id "$PG"; has ' -> ' && bad "C1 $pt the retired pg still lists a reference" || held "C1 $pt the retired pg lists no reference"
	sleep 3
	op=$(outcome "$CSP"); od=$(outcome "$CSD")
	case "$op/$od" in converged*/converged*) held "C1 $pt both deletes' outcomes converged" ;; *) bad "C1 $pt after the kills, with both objects retired, the delete of pg reads \"$op\" and the delete of db reads \"$od\"" ;; esac
	stop; up "$B" || exit 2
	killfake
	sleep 3
	op2=$(outcome "$CSP"); od2=$(outcome "$CSD")
	note "after one more clean restart and 3 s: pg's delete \"$op2\", db's delete \"$od2\""
	nx decisions --from 1.0 --tenant demo
	note "decisions: $(say "$OUT" | grep -E 'stopped|tombstone|aside|outcome (pg|db) ' | sed 's/ controller:/ /; s/: .*\[/ [/' | tr '\n' '|')"
	stopfake; stop
done

[ -n "${ONLY_C1:-}" ] && { summary; exit 0; }
say "== C2: a node that never returns"
B=$W/c2
setup "$B" --progress-deadline 6s
killfake
t0=$(date +%s)
cs demo "$(Dl workload pg)" "$(Dl volume db)"
t1=$(date +%s)
CS=$(changeset)
note "apply of the two deletes returned after $((t1 - t0)) s, exit $CODE: $(say "$OUT" | grep -E 'waits|retire|error|outcome|failed|progress' | tr '\n' '|')"
sleep 9
nx explain --changeset "$CS"
note "past the deadline: $(say "$OUT" | grep -E 'failed|progressing|held' | head -4 | tr '\n' '|')"
say "$OUT" | grep -q 'failed' && held "C2 past the deadline the deletes read failed, with what holds them" || bad "C2 past the deadline: $(say "$OUT" | head -5 | tr '\n' '|')"
[ "$(state "$PG")" = retiring ] && [ "$(state "$DB")" = retiring ] && held "C2 both still retiring: the retirement is not given up" || bad "C2 pg $(state "$PG"), db $(state "$DB")"
nx node remove n1
note "node remove with its token still there: exit $CODE: $(say "$OUT" | head -2 | tr '\n' '|')"
"$NEXTGEN" token remove --file "$TOK" --node n1 >/dev/null
i=0; until nx node remove n1 && [ "$CODE" = 0 ]; do i=$((i + 1)); [ $i -gt 50 ] && break; sleep 0.2; done
note "node remove: exit $CODE: $(say "$OUT" | tr '\n' '|')"
waitstate "$DB" retired 30 && [ "$(state "$PG")" = retired ] && held "C2 node remove is the way out: pg and db retired" || bad "C2 after node remove: pg $(state "$PG"), db $(state "$DB")"
nx decisions --from 1.0 --tenant demo
note "decisions: $(say "$OUT" | grep -E 'stopped|tombstone|lost|aside' | sed 's/ controller:/ /' | cut -c1-200 | tr '\n' '|')"
nodangle "C2 at the end"
note "the outcomes after the way out: $(nx explain --changeset "$CS"; say "$OUT" | grep -E 'failed|converged|progressing' | cut -c1-160 | tr '\n' '|')"
stop

say "== C3: a hand-made violation"
B=$W/c3
cp -R "$W/c2" "$B"; cp "$W/c2.secrets.key" "$B.secrets.key"
D=$B
# A live volume and a live workload, then a dependency reference from the workload to the
# retired db, written by hand.
up "$B" || exit 2
cs demo "$(P workload w9 "$(wl "[]" "[]")")"
W9=$(idof workload w9 demo)
stop
sqlite3 "$B/state.db" "INSERT INTO store_refs (src, field, pos, kind, tenant, name, target, obligation)
	SELECT unhex(upper(replace('$W9','-',''))), 18, 0, kind, tenant, 'db', unhex(upper(replace('$DB','-',''))), 1 FROM store_refs WHERE obligation = 2 AND name = 'db' LIMIT 1;" || note "the insert failed"
note "rows written by hand: $(sqlite3 "$B/state.db" "SELECT count(*) FROM store_refs WHERE hex(src) = upper(replace('$W9','-',''));")"
OUT=$("$NEXTGEN" debug dbcheck --db "$B/state.db" --check full 2>&1); CODE=$?
note "debug dbcheck --check full: exit $CODE: $(say "$OUT" | tail -2 | tr '\n' '|')"
if start "$B" --time-scale "$SCALE"; then
	d=$(dangling)
	note "the server started; the dangling reference as read back: $d"
	nx get --id "$W9"
	note "get of the holder: $(say "$OUT" | grep -- '->' | tr '\n' '|')"
	[ -n "$d" ] && bad "C3 a dependency reference from a live object to a retired one, written into the database by hand, is not noticed by debug dbcheck (exit $CODE) or by a start of the server" || held "C3 the hand-made reference is gone after a start: the file no longer has the hash its clean stop recorded, so the start rebuilds the database from the log (debug dbcheck checks the file, and did not report the row)"
	stop
else
	held "C3 the server refuses to start on the hand-made violation: $(tail -1 "$B.err")"
fi
# The same row again, and a start that trusts the file.
sqlite3 "$B/state.db" "INSERT INTO store_refs (src, field, pos, kind, tenant, name, target, obligation)
	SELECT unhex(upper(replace('$W9','-',''))), 18, 0, kind, tenant, 'db', unhex(upper(replace('$DB','-',''))), 1 FROM store_refs WHERE obligation = 2 AND name = 'db' LIMIT 1;" || note "the second insert failed"
if start "$B" --time-scale "$SCALE" --db-check off; then
	d=$(dangling)
	nx get --id "$W9"
	if [ -n "$d" ]; then
		note "C3b with --db-check off the hand-made reference is served: $d; get of the holder lists: $(say "$OUT" | grep -- '->' | sed 's/^ *//' | tr '\n' '|')"
		note "C3b nothing in this build audits the reference invariant on a store as it stands: debug dbcheck checks the file, debug conformance tests the applier on a store of its own"
	else
		held "C3b with --db-check off the hand-made reference is not served"
	fi
	stop
fi
summary
