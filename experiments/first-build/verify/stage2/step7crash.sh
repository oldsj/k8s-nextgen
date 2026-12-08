#!/usr/bin/env bash
# Step 7 with other crash points (REPORT-stage2.md, "Step 7 variations"). The script crashes only
# at reply-before. Here, for each crash point:
#   client:     the point is armed, an apply of a new workload with a request ID kills the
#               control plane, it restarts, and the same apply is retried with the same ID.
#   controller: the point is armed to fire on its second hit, so the apply (first hit) commits
#               and a controller's decision that follows (the placement) is the one killed.
# Then, for each:
#   - exactly one changeset wrote the workload (the retry replayed or applied once);
#   - the workload converges at generation 1 on fake-a;
#   - explain --changeset of that changeset names it applied, its outcome converged, the
#     placement decision, and no late report.
#
#   CASES="apply-before log-synced apply-mid apply-rows reply-before" NEXTGEN=... step7crash.sh
. "$(dirname "$0")/lib.sh"
CASES=${CASES:-"apply-before log-synced apply-mid apply-rows reply-before"}

setup
tenant c7
fake fake-a "$WORK/a" "x=ok"
restart() {
	local i=0
	while kill -0 "$PID" 2>/dev/null; do
		i=$((i + 1))
		[ $i -gt 100 ] && { say "  the control plane did not die; killing it"; break; }
		sleep 0.1
	done
	kill9
	serve
}
n=0
for cp in $CASES; do
	for who in client controller; do
		n=$((n + 1))
		w=w$n
		f=$WORK/$w.json
		printf '{"changes": [%s]}\n' "$(wl $w)" >"$f"
		R=$("$BIN" id)
		nx changesets --tenant c7
		before=$(say "$OUT" | grep -c .)
		say "== $cp, hit by the $who ($w)"
		if [ $who = client ]; then
			nx test crash "$cp"
		else
			nx test crash "$cp@2"
		fi
		[ "$CODE" = 0 ] || { broke "$cp: test crash refused: $OUT"; continue; }
		nx apply -f "$f" --request-id "$R" --tenant c7
		first="exit $CODE: $(say "$OUT" | head -2 | tr '\n' ' ')"
		restart
		nx apply -f "$f" --request-id "$R" --tenant c7
		retry=$OUT
		say "  first: $first"
		say "  retry: exit $CODE: $(say "$OUT" | head -2 | tr '\n' ' ')"
		[ "$CODE" = 0 ] || broke "$cp/$who: the retry failed: $OUT"
		if ! waitfor 20 '^converged$' view workload "$w" --tenant c7 --field outcome.state; then
			broke "$cp/$who: $w did not converge: $OUT"
		fi
		g=$(vf c7 "$w" instance.generation)
		node=$(vf c7 "$w" instance.node)
		[ "$g" = 1 ] && [ "$node" = fake-a ] || broke "$cp/$who: $w at generation $g on $node, not 1 on fake-a"
		CS=$(say "$retry" | grep -Eo 'changeset [0-9a-f-]{36}' | head -1 | cut -d' ' -f2)
		nx changesets --tenant c7
		ncs=$(( $(say "$OUT" | grep -c .) - before ))
		[ "$ncs" = 1 ] || broke "$cp/$who: $ncs changesets since the first try (one expected)"
		[ -n "$CS" ] || { broke "$cp/$who: the retry names no changeset: $retry"; continue; }
		nx explain --changeset "$CS"
		ex=$OUT
		say "$ex" | grep -Eq '^ *applied: rev 1\.1' || broke "$cp/$who: explain names no applied rev 1.1"
		say "$ex" | grep -Eq '^ *outcome: converged' || broke "$cp/$who: explain's outcome is not converged"
		say "$ex" | grep -Eq '^ *decision.*controller:instances.*generation 1.*fake-a' || broke "$cp/$who: explain names no placement on fake-a"
		say "$ex" | grep -q 'late report' && broke "$cp/$who: explain calls a report late"
		say "$ex" | grep -E '^ *(applied|outcome|decision|ran|missing):' | sed 's/^/  | /'
	done
done
nx status --field failed_entries
say "failed_entries $OUT"
[ "$OUT" = 0 ] || broke "failed_entries $OUT"
result
