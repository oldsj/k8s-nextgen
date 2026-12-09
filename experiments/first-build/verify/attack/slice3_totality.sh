#!/bin/bash
# Slice 3 attack 3: the steps' totality and checks, by plan (and two applies), on a copy of
# the base store (slice3_common.sh: base) with odd sizes added. Prints each plan's exit code
# and its refusal or rewrite lines; the reader judges. Usage: NEXTGEN=... W=... bash slice3_totality.sh
. "$(dirname "$0")/slice3_common.sh"
copy "$W/base" "$W/tot"
start "$W/tot" || exit 1
# Odd sizes, each a string of at most 16 bytes.
{
	printf '{"changes": ['
	i=0
	for s in ' 7' '+5' '-3' '' '٣' '9999999999999999' '0x10' '1e3' '007' '9007199254740993' 'xl'; do
		[ $i -gt 0 ] && printf ','
		printf '{"op": "put", "kind": "ticket", "name": "u%d", "fields": {"size": "%s", "team": "t1"}}' $i "$s"
		i=$((i + 1))
	done
	printf ']}\n'
} >"$W/odd.json"
nx apply -f "$W/odd.json" --tenant demo
note "odd sizes: exit $CODE $(say "$OUT" | head -1)"
SIZE='{"name": "size", "type": {"base": "string", "max_len": 16}, "required": true, "effect": "live"}'
TEAM='{"name": "team", "type": {"base": "ref", "ref": "team"}, "required": true, "effect": "live"}'
NOTE='{"name": "note", "type": {"base": "string", "max_len": 200}, "default": "", "effect": "live"}'
# kput FIELDS STEPS: a put of kind ticket.
kput() { printf '{"changes": [{"op": "put", "kind": "kind", "name": "ticket", "fields": {"class": "declared", "fields": [%s], "migration": [%s]}}]}\n' "$1" "$2" >"$W/kp.json"; }
# probe NAME FIELDS STEPS
probe() {
	kput "$2" "$3"
	nx plan -f "$W/kp.json" --tenant demo
	say "-- $1: exit $CODE"
	say "$OUT" | grep -E 'error\[|warning|objects (checked|rewritten)|renamed|dropped|converted|narrowed|set to| u[0-9]+ | t9 ' | sed 's/^/     /' | head -${4:-14}
}
INT='{"name": "size", "type": {"base": "int"}, "required": true, "effect": "live"}'
probe "convert size to int, fallback 0 (odd values)" "$INT, $TEAM, $NOTE" '{"step": "convert", "field": "size", "fallback": 0}' 30
probe "convert size to int min 1, fallback 0 (fallback breaks the constraint)" '{"name": "size", "type": {"base": "int", "min": 1}, "required": true, "effect": "live"}, '"$TEAM, $NOTE" '{"step": "convert", "field": "size", "fallback": 0}'
probe "convert size to int, fallback \"0\" (a string)" "$INT, $TEAM, $NOTE" '{"step": "convert", "field": "size", "fallback": "0"}'
probe "convert size to int, fallback null" "$INT, $TEAM, $NOTE" '{"step": "convert", "field": "size", "fallback": null}'
probe "convert size to enum S/M/L, fallback m" '{"name": "size", "type": {"base": "enum", "values": ["s", "m", "l", "xl"]}, "required": true, "effect": "live"}, '"$TEAM, $NOTE" '{"step": "convert", "field": "size", "fallback": "m"}' 6
probe "convert size to enum S/M/L, fallback xxl (not in the enum)" '{"name": "size", "type": {"base": "enum", "values": ["s", "m", "l", "xl"]}, "required": true, "effect": "live"}, '"$TEAM, $NOTE" '{"step": "convert", "field": "size", "fallback": "xxl"}'
probe "convert size to bool (not in the table)" '{"name": "size", "type": {"base": "bool"}, "required": true, "effect": "live"}, '"$TEAM, $NOTE" '{"step": "convert", "field": "size", "fallback": false}'
probe "convert size to list of int (not in the table)" '{"name": "size", "type": {"base": "list", "elem": {"base": "int"}}, "default": [], "effect": "live"}, '"$TEAM, $NOTE" '{"step": "convert", "field": "size", "fallback": []}'
probe "rename size onto note (an existing name)" '{"name": "note", "type": {"base": "string", "max_len": 16}, "required": true, "effect": "live"}, '"$TEAM" '{"step": "rename", "field": "size", "to": "note"}, {"step": "drop", "field": "note"}'
probe "swap size and note" '{"name": "note", "type": {"base": "string", "max_len": 16}, "required": true, "effect": "live"}, '"$TEAM"', {"name": "size", "type": {"base": "string", "max_len": 200}, "default": "", "effect": "live"}' '{"step": "rename", "field": "size", "to": "note"}, {"step": "rename", "field": "note", "to": "size"}'
probe "rename and convert one field" '{"name": "sz", "type": {"base": "int"}, "required": true, "effect": "live"}, '"$TEAM, $NOTE" '{"step": "rename", "field": "size", "to": "sz"}, {"step": "convert", "field": "sz", "fallback": 0}'
probe "a step on a field that does not exist" "$SIZE, $TEAM, $NOTE" '{"step": "drop", "field": "nope"}'
probe "a step of an unknown kind" "$SIZE, $TEAM, $NOTE" '{"step": "split", "field": "size"}'
probe "a step with an unknown key" "$SIZE, $TEAM, $NOTE" '{"step": "drop", "field": "note", "why": "x"}'
probe "required prio, no default" "$SIZE, $TEAM, $NOTE"', {"name": "prio", "type": {"base": "int"}, "required": true, "effect": "live"}' ''
probe "required prio, default \"x\" (wrong type)" "$SIZE, $TEAM, $NOTE"', {"name": "prio", "type": {"base": "int"}, "required": true, "effect": "live"}' '{"step": "default", "field": "prio", "value": "x"}'
probe "required prio min 1, default 0 (breaks the constraint)" "$SIZE, $TEAM, $NOTE"', {"name": "prio", "type": {"base": "int", "min": 1}, "required": true, "effect": "live"}' '{"step": "default", "field": "prio", "value": 0}'
probe "a default step on team (a reference)" "$SIZE, $TEAM, $NOTE" '{"step": "default", "field": "team", "value": "t1"}'
probe "an empty step list on a type change" "$INT, $TEAM, $NOTE" ''
probe "drop note while a later field takes the name note" "$SIZE, $TEAM"', {"name": "note", "type": {"base": "int"}, "default": 0, "effect": "live"}' '{"step": "drop", "field": "note"}'
probe "size made optional and note required with a default step" '{"name": "size", "type": {"base": "string", "max_len": 16}, "effect": "live"}, '"$TEAM"', {"name": "note", "type": {"base": "string", "max_len": 200}, "required": true, "effect": "live"}' '{"step": "default", "field": "note", "value": "n"}'
probe "drop team (a reference field)" "$SIZE, $NOTE" '{"step": "drop", "field": "team"}'
# Apply the convert of odd values, then read the large ones back.
kput "$INT, $TEAM, $NOTE" '{"step": "convert", "field": "size", "fallback": 0}'
nx apply -f "$W/kp.json" --tenant demo
note "convert applied: exit $CODE: $(say "$OUT" | grep -E 'committed|rewritten|error' | tr '\n' ';')"
for u in 0 1 2 3 4 5 6 7 8 9 10; do
	nx get ticket u$u --tenant demo --field size
	printf 'u%s=%s ' $u "$OUT"
done
say ""
stop
