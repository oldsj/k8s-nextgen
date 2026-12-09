#!/bin/bash
# Typed references, slice 2: a crash inside the apply of a changeset that writes a workload's
# secret and volume references with their targets (plans/typed-references.md, "What an
# independent verifier should attack", item 4). Each case prints HELD or DEFEATED.
#
#   NEXTGEN=/path/to/nextgen W=/empty/dir bash verify/attack/typed-refs-slice2-crash.sh
#   POINTS="apply-rows" ...   (default: apply-before apply-mid apply-rows apply-after)
#
# The base store: tenant demo, secret sa, volume old mounted by workload w0. The changeset X,
# in one entry: puts volume db and workload pg (mounts db, secrets sa), and deletes w0 and
# old. The server is killed at each crash point inside X's apply; the store is opened as left
# (--db-check quick) and rebuilt from the log. On both: X wholly applied or wholly absent,
# rows and references together (and the delete rule agrees: db's delete refused exactly when
# pg holds it, old's exactly when w0 does); the two agree; no reference history drift; a
# retry with the same request id applies once.
. "$(dirname "$0")/typed-refs-slice2-common.sh"
J=$W/j
mkdir -p "$J"
POINTS=${POINTS:-"apply-before apply-mid apply-rows apply-after"}
copy() { rm -rf "$2" "$2.secrets.key"; cp -R "$1" "$2"; cp "$1.secrets.key" "$2.secrets.key"; }

B=$W/base
start "$B" || exit 2
tenant demo >/dev/null
secretset sa demo aaa
cs demo "$(P volume old "$V")" "$(P workload w0 "$(wl "[$(m old /o)]" "[]")")"
committed || { say "base refused: $OUT"; exit 2; }
stop
printf '{"changes": [%s, %s, %s, %s]}\n' "$(P volume db "$V")" "$(P workload pg "$(wl "[$(m db /data)]" "[$(s sa /run/secrets/a)]")")" \
	"$(Dl workload w0)" "$(Dl volume old)" >"$J/x.json"
printf '{"changes": [%s]}\n' "$(Dl volume db)" >"$J/deldb.json"
printf '{"changes": [%s]}\n' "$(Dl volume old)" >"$J/delold.json"

state() {
	nx get workload pg --tenant demo
	if [ "$CODE" = 0 ]; then
		say "pg: live"
		say "$OUT" | grep -- ' -> ' | sed -E 's/^ */pg refs: /; s/ [0-9a-f-]{36}$/ ID/'
	else say "pg: absent"; fi
	for o in db old; do
		nx get volume $o --tenant demo --field state
		say "$o: $([ "$CODE" = 0 ] && say "$OUT" || say absent)"
	done
	nx get workload w0 --tenant demo --field state
	say "w0: $([ "$CODE" = 0 ] && say "$OUT" || say absent)"
	nx plan -f "$J/deldb.json" --tenant demo
	say "delete db: $(has 'error[P0301]' && say refused || { has 'error[' && say "refused otherwise" || say allowed; })"
	nx plan -f "$J/delold.json" --tenant demo
	say "delete old: $(has 'error[P0301]' && say refused || { has 'error[' && say "refused otherwise" || say allowed; })"
}
verdict() {
	local f=$1
	if grep -q '^pg: live$' "$f" && grep -q '^pg refs: mounts\[0\].volume -> db ID$' "$f" && grep -q '^pg refs: secrets\[0\].secret -> sa ID$' "$f" &&
		grep -q '^db: live$' "$f" && grep -q '^old: absent$' "$f" && grep -q '^w0: absent$' "$f" && grep -q '^delete db: refused$' "$f"; then
		say yes
	elif grep -q '^pg: absent$' "$f" && grep -q '^db: absent$' "$f" && grep -q '^old: live$' "$f" && grep -q '^w0: live$' "$f" &&
		grep -q '^delete old: refused$' "$f"; then
		say no
	else say mixed; fi
}

n=0
for pt in $POINTS; do
	n=$((n + 1))
	rid="01a25d00-0000-7000-8000-00000000c$(printf '%03d' $n)"
	C=$W/c-$pt
	say "== X at $pt"
	copy "$B" "$C"
	start "$C" || { bad "$pt: start"; continue; }
	nx test crash "$pt"
	nx apply -f "$J/x.json" --tenant demo --request-id "$rid"
	note "apply: exit $CODE: $(say "$OUT" | tail -1)"
	wait "$PID" 2>/dev/null
	PID=""
	tail -1 "$C.err" | grep -q "^crash point $pt\$" || { bad "$pt: the server did not stop at the crash point: $(tail -2 "$C.err" | tr '\n' '|')"; continue; }
	copy "$C" "$C-rb"
	start "$C" --db-check quick || { bad "$pt: restart as left"; continue; }
	state >"$C.state"
	stop
	start "$C-rb" || { bad "$pt: restart rebuilt"; continue; }
	state >"$C-rb.state"
	stop
	a=$(verdict "$C.state")
	b=$(verdict "$C-rb.state")
	case "$a" in yes | no) held "$pt: as left, wholly applied or wholly absent ($a)" ;; *) bad "$pt: as left, mixed: $(tr '\n' '|' <"$C.state")" ;; esac
	cmp -s "$C.state" "$C-rb.state" && held "$pt: as left and rebuilt agree ($b)" || bad "$pt: as left and rebuilt differ: $(diff "$C.state" "$C-rb.state" | tr '\n' '|')"
	d=$(D=$C drift)$(D=$C-rb drift)
	[ -z "$d" ] && held "$pt: no reference history drift, as left and rebuilt" || bad "$pt: drift $d"
	start "$C" || { bad "$pt: restart for the retry"; continue; }
	nx apply -f "$J/x.json" --tenant demo --request-id "$rid"
	note "retry: exit $CODE: $(say "$OUT" | grep -E 'committed|replayed|error' | head -1)"
	state >"$C.after"
	stop
	[ "$(verdict "$C.after")" = yes ] && [ -z "$(D=$C drift)" ] && held "$pt: after a retry, applied once" || bad "$pt: after a retry: $(tr '\n' '|' <"$C.after")"
	rm -rf "$C-rb" "$C-rb.secrets.key"
done
summary
