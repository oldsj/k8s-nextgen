#!/bin/bash
# Typed references, slice 3: a kill inside the apply of a changeset that deletes a gateway and
# repoints the tenant object that named it (plans/typed-references.md, "What an independent
# verifier should attack", item 4). Each case prints HELD or DEFEATED.
#
#   NEXTGEN=/path/to/nextgen W=/empty/dir bash verify/attack/typed-refs-slice3-crash.sh
#   POINTS="apply-rows" ...   (default: apply-before apply-mid apply-rows apply-after)
#
# The base store: gateways doomed and edge2 in the root; tenant z's object (in the root) names
# doomed. The changeset X, in the root: tenant z names edge2, and doomed is deleted. The server
# is killed at each crash point inside X's apply; the store is opened as left (--db-check
# quick) and rebuilt from the log. On both: X wholly applied or wholly absent, the tenant's
# reference and the gateway's state together (and the delete rule agrees); the two agree; no
# reference history drift; no reference row targets doomed once it is deleted; a retry with
# the same request id applies once.
. "$(dirname "$0")/typed-refs-slice2-common.sh"
J=$W/j
mkdir -p "$J"
POINTS=${POINTS:-"apply-before apply-mid apply-rows apply-after"}
copy() { rm -rf "$2" "$2.secrets.key"; cp -R "$1" "$2"; cp "$1.secrets.key" "$2.secrets.key"; }
GW() { printf '{"node": "n1", "address": "%s"}' "$1"; }
B=$W/base
start "$B" || exit 2
cs root "$(P gateway doomed "$(GW 192.0.2.20)")" "$(P gateway edge2 "$(GW 192.0.2.21)")" "$(P tenant z '{"description": "z", "gateway": "doomed"}')"
committed || { say "base refused: $OUT"; exit 2; }
DOOMED=$(idof gateway doomed root)
EDGE2=$(idof gateway edge2 root)
stop
printf '{"changes": [%s, %s]}\n' "$(P tenant z '{"description": "z", "gateway": "edge2"}')" "$(Dl gateway doomed)" >"$J/x.json"
printf '{"changes": [%s]}\n' "$(Dl gateway doomed)" >"$J/deldoomed.json"
printf '{"changes": [%s]}\n' "$(Dl gateway edge2)" >"$J/deledge2.json"

state() {
	refs tenant z --tenant root | sed -E "s/$DOOMED/DOOMED/; s/$EDGE2/EDGE2/; s/^/z refs: /"
	nx get --id "$DOOMED" --field state
	say "doomed: $OUT"
	nx plan -f "$J/deldoomed.json" --tenant root
	say "delete doomed: $(has 'error[P0301]' && say refused || { has 'error[' && say "refused otherwise" || say allowed; })"
	nx plan -f "$J/deledge2.json" --tenant root
	say "delete edge2: $(has 'error[P0301]' && say refused || { has 'error[' && say "refused otherwise" || say allowed; })"
}
verdict() {
	local f=$1
	if grep -q '^z refs: gateway\[0\] -> edge2 EDGE2$' "$f" && grep -q '^doomed: retiring$' "$f" && grep -q '^delete edge2: refused$' "$f" &&
		grep -q '^delete doomed: refused otherwise$' "$f"; then
		say yes
	elif grep -q '^z refs: gateway\[0\] -> doomed DOOMED$' "$f" && grep -q '^doomed: live$' "$f" && grep -q '^delete doomed: refused$' "$f" &&
		grep -q '^delete edge2: allowed$' "$f"; then
		say no
	else say mixed; fi
}

n=0
for pt in $POINTS; do
	n=$((n + 1))
	rid="01a25d00-0000-7000-8000-00000000d$(printf '%03d' $n)"
	C=$W/c-$pt
	say "== X at $pt"
	copy "$B" "$C"
	start "$C" || { bad "$pt: start"; continue; }
	nx test crash "$pt"
	nx apply -f "$J/x.json" --tenant root --request-id "$rid"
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
	if [ "$a" = yes ]; then
		r=$(D=$C q "SELECT count(*) FROM store_refs WHERE hex(target) = upper(replace('$DOOMED','-',''));")
		[ "$r" = 0 ] && held "$pt: no reference row targets the deleted doomed" || bad "$pt: $r rows target doomed"
	fi
	start "$C" || { bad "$pt: restart for the retry"; continue; }
	nx apply -f "$J/x.json" --tenant root --request-id "$rid"
	note "retry: exit $CODE: $(say "$OUT" | grep -E 'committed|replayed|error' | head -1)"
	state >"$C.after"
	stop
	[ "$(verdict "$C.after")" = yes ] && [ -z "$(D=$C drift)" ] && held "$pt: after a retry, applied once" || bad "$pt: after a retry: $(tr '\n' '|' <"$C.after")"
	rm -rf "$C-rb" "$C-rb.secrets.key"
done
summary
