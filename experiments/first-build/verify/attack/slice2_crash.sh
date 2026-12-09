#!/bin/sh
# Stage 3 slice 2 verifier, attack 5: the reference history through a crash at each crash
# point, in an entry with reference sets (a ticket moved to another team, and one resolve),
# then a restart, a compare of every newest reference history row with store_refs, an
# as-of read, and the conformance check. Source slice2_setup.sh's output (ENV as $1).
. "$1"
BASE() { echo "http://$(cat "$D/nextgen.addr")"; }
start() {
	rm -f "$D/nextgen.addr"
	NEXTGEN_TEST_HOOKS=1 "$BIN" server --dir "$D" --tokens "$TOK" --secret-key "$D.secrets.key" >>"$D.out" 2>>"$D.err" &
	echo $! >"$WORK/pid"
	i=0; while [ ! -f "$D/nextgen.addr" ]; do i=$((i+1)); [ $i -gt 300 ] && { echo "not ready"; return 1; }; sleep 0.1; done
}
gone() { while kill -0 "$(cat "$WORK/pid")" 2>/dev/null; do sleep 0.1; done; }
# drift: rows where the newest reference history row at each (src, field, pos) differs from store_refs
drift() {
	sqlite3 -readonly "file:$D/state.db?mode=ro" "
	WITH newest AS (SELECT h.* FROM store_ref_history h JOIN (SELECT src, field, pos, max((gen<<40)+idx) m FROM store_ref_history GROUP BY src, field, pos) x
		ON h.src=x.src AND h.field=x.field AND h.pos=x.pos AND (h.gen<<40)+h.idx=x.m)
	SELECT 'history-not-refs', hex(n.src), n.field, n.pos FROM newest n WHERE n.kind IS NOT NULL AND NOT EXISTS
		(SELECT 1 FROM store_refs r WHERE r.src=n.src AND r.field=n.field AND r.pos=n.pos AND r.name IS n.name AND r.target IS n.target AND r.kind IS n.kind)
	UNION ALL SELECT 'refs-not-history', hex(r.src), r.field, r.pos FROM store_refs r WHERE NOT EXISTS
		(SELECT 1 FROM newest n WHERE r.src=n.src AND r.field=n.field AND r.pos=n.pos AND r.name IS n.name AND r.target IS n.target AND n.kind IS NOT NULL);"
}
n=0
for p in ${POINTS:-apply-before apply-mid apply-rows apply-after log-synced reply-before}; do
	n=$((n + 1))
	tgt=t2; [ $((n % 2)) = 0 ] && tgt=t1
	curl -s -o /dev/null -X POST -H "Authorization: Bearer $OWN" -H 'Content-Type: application/json' --data "{\"point\":\"$p\"}" "$(BASE)/v1/test/crash"
	# ticket b moves team; ticket w$n points at a team written in the same entry, after it
	printf '{"changes":[{"op":"put","kind":"ticket","name":"b","fields":{"size":"%d","team":"%s"}},{"op":"put","kind":"ticket","name":"w%d","fields":{"size":"1","team":"nt%d"}},{"op":"put","kind":"team","name":"nt%d","fields":{}}]}\n' $n $tgt $n $n $n >"$WORK/crash.json"
	out=$(NEXTGEN_TOKEN=$OWN "$BIN" apply -f "$WORK/crash.json" --tenant demo --dir "$D" 2>&1 | head -2 | tr '\n' ' ')
	gone
	printf '%-13s apply: %.90s | crashed: %s\n' "$p" "$out" "$(tail -1 "$D.err")"
	start || exit 1
	# a write after the restart, so the replayed entry is behind us
	printf '{"changes":[{"op":"put","kind":"team","name":"after%d","fields":{}}]}\n' $n >"$WORK/after.json"
	NEXTGEN_TOKEN=$OWN "$BIN" apply -f "$WORK/after.json" --tenant demo --dir "$D" >/dev/null 2>&1
	cur=$(NEXTGEN_TOKEN=$OWN "$BIN" get ticket b --tenant demo --field team.resolved --dir "$D" 2>&1)
	rv=$(NEXTGEN_TOKEN=$OWN "$BIN" get ticket b --tenant demo --field index --dir "$D" 2>&1)
	at=$(NEXTGEN_TOKEN=$OWN "$BIN" get ticket b --tenant demo --at "$rv" --field team.resolved --dir "$D" 2>&1)
	w=$(NEXTGEN_TOKEN=$OWN "$BIN" get ticket w$n --tenant demo --at "$rv" 2>&1 | grep -- '->' | tr -s ' ')
	printf '              b now -> %s; b as of its index %s -> %s; w%d as of it: %s; drift rows: %s\n' "$cur" "$rv" "$at" $n "$w" "$(drift | wc -l | tr -d ' ')"
done
kill -TERM "$(cat "$WORK/pid")"; gone
drift
