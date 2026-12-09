#!/bin/bash
# Slice 3 attack 1: a crash at every crash point an apply passes, during the convert of
# ticket.size, on a copy of a base store (slice3_common.sh: base). After each crash the
# store is opened twice: as the database was left (--db-check quick) and rebuilt from the log
# (the default after an unclean stop). The two databases must be the same table for table,
# the kind wholly old or wholly new, and a retry with the same request id must apply once
# or reply "replayed". Usage: NEXTGEN=... W=... bash slice3_crash.sh (after base "$W/base").
. "$(dirname "$0")/slice3_common.sh"
RID=01a25b00-0000-7000-8000-0000000000c1
POINTS=${POINTS:-"admit-propose log-synced apply-before apply-mid apply-move apply-rows apply-after reply-before"}
for P in $POINTS; do
	say "== $P"
	C=$W/c-$P
	copy "$W/base" "$C"
	start "$C" ${START_FLAGS:-} || { bad "$P: start"; continue; }
	note "armed: HTTP $(arm "$P")"
	nx apply -f "$W/k5.json" --tenant demo --request-id "$RID"
	note "apply: exit $CODE: $(say "$OUT" | tail -2 | tr '\n' ' ')"
	wait "$PID" 2>/dev/null
	PID=""
	if ! tail -1 "$C.err" | grep -q "^crash point $P\$"; then
		bad "$P: the server did not stop at the crash point: $(tail -2 "$C.err")"
		continue
	fi
	copy "$C" "$C-rb"
	# As left, with the database trusted.
	start "$C" --db-check quick || { bad "$P: restart as left"; continue; }
	nA=$(krev)
	cA=$(counts)
	fA=$(field failed_entries)
	stop
	# Rebuilt from the log.
	start "$C-rb" ${START_FLAGS:-} || { bad "$P: restart rebuilt"; continue; }
	nB=$(krev)
	cB=$(counts)
	fB=$(field failed_entries)
	note "rebuilt start: $(grep -h "database\|rebuil" "$C-rb.out" "$C-rb.err" | tr "\n" ";")"
	stop
	note "as left: kind revision $nA, failed $fA; $(say "$cA" | tr '\n' ';')"
	note "rebuilt: kind revision $nB, failed $fB; $(say "$cB" | tr '\n' ';')"
	dumpdb "$C" >"$C.dump"
	dumpdb "$C-rb" >"$C-rb.dump"
	if cmp -s "$C.dump" "$C-rb.dump"; then
		held "$P: the database as left and rebuilt from the log are the same, table for table"
	else
		bad "$P: the database as left and rebuilt differ: $(diff "$C.dump" "$C-rb.dump" | head -8 | tr '\n' '|')"
	fi
	live=$(say "$cA" | grep -vc ': 0 live')
	dA=$(D=$C drift | wc -l | tr -d ' ')
	dB=$(D=$C-rb drift | wc -l | tr -d ' ')
	[ "$dA$dB" = 00 ] && held "$P: the reference history agrees with store_refs, as left and rebuilt" || bad "$P: reference drift: as left $dA, rebuilt $dB"
	[ "$live" = 1 ] && say "$cA" | grep -q "^ticket revision $nA: 50 live" && held "$P: 50 live in one revision, the current one ($nA)" ||
		bad "$P: live objects not wholly in the current revision $nA: $cA"
	# The retry, on the as-left copy.
	start "$C" ${START_FLAGS:-} || { bad "$P: restart for the retry"; continue; }
	nx apply -f "$W/k5.json" --tenant demo --request-id "$RID"
	note "retry: exit $CODE: $(say "$OUT" | grep -E 'committed|replayed|rewritten|error' | head -3 | tr '\n' ' ')"
	nx apply -f "$W/k5.json" --tenant demo --request-id "$RID"
	note "second retry: exit $CODE: $(say "$OUT" | grep -E 'committed|replayed|error' | head -2 | tr '\n' ' ')"
	n2=$(krev)
	c2=$(counts)
	f2=$(field failed_entries)
	moves=$(say "$c2" | grep -vc ': 0 live')
	stop
	mv=$("$NEXTGEN" log read --dir "$C" --from 1 | grep -o '"op":"move"' | wc -l | tr -d ' ')
	note "after retries: kind revision $n2, failed_entries $f2, move rows in the log $mv; $(say "$c2" | tr '\n' ';')"
	[ "$n2" = 3 ] && [ "$f2" = 0 ] && [ "$mv" = 51 ] && [ "$moves" = 1 ] && held "$P: retried once into revision 3, 51 move rows (50 live, 1 retiring), no failed entry" ||
		bad "$P: after the retry: revision $n2, failed $f2, move rows $mv"
	rm -rf "$C-rb" "$C-rb.secrets.key"
done
