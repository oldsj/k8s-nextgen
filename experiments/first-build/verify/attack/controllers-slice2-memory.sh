#!/bin/bash
# The controller model, slice 2, attack 8: the runtime's memory. The build log says the
# runtime keeps a small record for every object it has been triggered for, until the object
# is gone. This script makes N objects of a person's kind (controller:outcomes and
# controller:retirement act on every declared kind, so each is triggered), retires them all,
# and prints the server's resident memory before, during and after, and again after a
# restart on the same store, which is the memory the store itself needs.
#
#   NEXTGEN=/path/to/nextgen W=/empty/dir bash verify/attack/controllers-slice2-memory.sh
#   N=20000 ...   # how many objects
#
# Run it also with NEXTGEN set to a binary built at the commit before the slice: the
# difference between the two is what the runtime adds. That binary's `load` has no --kind,
# so give LOADER, this tree's binary, as the client that writes; it also has no audit
# command and no controller figures: those lines then print an error and the rest holds.
#
# It prints figures. With BASE_AFTER (and BASE_LIVE), the same figures in MiB from a run on a
# binary built at the commit before the slice, it prints one verdict: HELD if, once every
# object is retired, the server holds no more than 15 MiB above that build.
. "$(dirname "$0")/controllers-slice2-common.sh"
X=$ROOT/examples/controllers
N=${N:-20000}
B=$W/m
up "$B" || exit 2
tenant demo >/dev/null
nx apply -f "$X/kind-note.json" --tenant demo
sleep 1
M0=$(rss); L0=$(last)
t0=$(date +%s)
made=0; n=0
while [ "$made" -lt "$N" ] && [ $n -lt 60 ]; do
	n=$((n + 1))
	NEXTGEN_TOKEN=$TOKEN_owner nice -n 19 "${LOADER:-$NEXTGEN}" load --tenant demo --kind note --concurrency 16 --duration 4s --prefix "m$n" --dir "$D" >"$W/load.out" 2>&1
	c=$(sed -n 's/^committed //p' "$W/load.out")
	[ -n "$c" ] || { say "load failed: $(head -2 "$W/load.out")"; exit 2; }
	made=$((made + c))
done
t1=$(date +%s)
sleep 2
M1=$(rss); L1=$(last)
note "$made notes made in $((t1 - t0)) s (entries $L0 -> $L1); resident memory $M0 MiB before, $M1 MiB with them live"
note "status: controller_invocations $(fig controller_invocations), invoked_outcomes $(fig invoked_outcomes), invoked_retirement $(fig invoked_retirement), controller_store_reads $(fig controller_store_reads), controller_retries $(fig controller_retries)"
# Retire them all, 250 deletes to a changeset.
# `list` refuses more than 10,000 rows, so the names are read from the database beside the
# running server: the per-kind table that holds them.
nx list note --tenant demo
note "list note with $made notes: exit $CODE: $(say "$OUT" | head -1 | cut -c1-100)"
: >"$W/names"
for t in $(sqlite3 "file:$D/state.db?mode=ro" "SELECT name FROM sqlite_master WHERE type = 'table' AND name LIKE 'k\_%' ESCAPE '\';"); do
	sqlite3 "file:$D/state.db?mode=ro" "SELECT name FROM $t WHERE name GLOB 'm[0-9]*-[0-9]*-[0-9]*' AND state = 0;" >>"$W/names" 2>/dev/null
done
sort -u -o "$W/names" "$W/names"
note "$(wc -l <"$W/names" | tr -d ' ') names read from the database"
split -l 250 "$W/names" "$W/del."
t2=$(date +%s); refusedn=0
for f in "$W"/del.*; do
	{ printf '{"changes": ['; awk 'NR > 1 {printf ","} {printf "{\"op\": \"delete\", \"kind\": \"note\", \"name\": \"%s\"}", $1}' "$f"; printf ']}\n'; } >"$f.json"
	nx apply -f "$f.json" --tenant demo
	[ "$CODE" = 0 ] || { refusedn=$((refusedn + 1)); [ $refusedn = 1 ] && note "a delete changeset was refused: $(say "$OUT" | head -2 | tr '\n' '|' | cut -c1-200)"; }
done
t3=$(date +%s)
sleep 3
audit; note "the audit scan after the deletes: exit $CODE: $(say "$OUT" | tr '\n' ';' | cut -c1-260)"
M2=$(rss); L2=$(last)
nx list note --tenant demo; left=$(say "$OUT" | grep -c .)
note "deleted in $((t3 - t2)) s ($refusedn changesets refused; $left lines from list note; entries -> $L2); resident memory $M2 MiB just after"
note "status: controller_invocations $(fig controller_invocations), invoked_outcomes $(fig invoked_outcomes), invoked_retirement $(fig invoked_retirement), controller_store_reads $(fig controller_store_reads)"
sleep 20
M3=$(rss)
note "20 s later: $M3 MiB; controller_invocations $(fig controller_invocations), controller_waits $(fig controller_waits)"
stop
up "$B" || exit 2
sleep 3
M4=$(rss)
note "after a clean stop and a start on the same store: $M4 MiB"
note "figures (MiB): before $M0, with $made live $M1, after all are retired $M3, after a restart on the same store $M4"
# The verdict compares with the same run on a binary built at the commit before the slice,
# whose figures are given as BASE_LIVE and BASE_AFTER (MiB). Without them it prints figures only.
if [ -n "${BASE_AFTER:-}" ]; then
	extra=$((M3 - BASE_AFTER))
	if [ "$extra" -le 15 ]; then held "with $made objects made and retired the server holds $M3 MiB; the build before the slice held $BASE_AFTER MiB"
	else bad "with $made objects made and retired the server holds $M3 MiB, $extra MiB more than the build before the slice ($BASE_AFTER MiB): about $((extra * 1024 / (made + 1))) KiB kept for each object ever triggered, and not released when it retires (with them live: $M1 MiB against ${BASE_LIVE:-?} MiB)"; fi
else
	note "no verdict: give BASE_AFTER (and BASE_LIVE), the same figures from a binary built before the slice"
fi
stop
summary
