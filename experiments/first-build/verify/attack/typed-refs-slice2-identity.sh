#!/bin/bash
# Typed references, slice 2: getting round slice 1's four fixes (plans/typed-references.md,
# "Build log: slice 2", "Slice 1's findings, fixed first"). Each case prints HELD or DEFEATED.
#
#   NEXTGEN=/path/to/nextgen W=/empty/dir bash verify/attack/typed-refs-slice2-identity.sh
#
# T  a reference sub-field's target kind: deleted in the same changeset; declared later in
#    the same changeset (compared with a top-level reference in the same position).
# G  "a given identity a field or sub-field has held is never given to another":
#    G1 two fields swap identities by explicit ids (same type);
#    G2 a field renamed by a rename step, and the old name given the renamed field's identity;
#    G3 a field dropped, then given again by the next revision (two migrations in a row);
#    G4 a sub-field's identity moved to another record field's sub-field;
#    G5 a sub-field's identity given to a new top-level field, after its record field drops;
#    G6 a field given an identity above the counter; the next field after it; a field given
#       an identity below the counter that no field ever held.
# S  a seed kind a person extends: a field given an identity the seed holds.
. "$(dirname "$0")/typed-refs-slice2-common.sh"
J=$W/j
mkdir -p "$J"
kindch() { printf '{"op": "put", "kind": "kind", "name": "%s", "fields": {"class": "declared", "fields": [%s]%s}}' "$1" "$2" "${3:+, \"migration\": $3}"; }
F() { printf '{"name": "%s", "type": {"base": "%s"}%s, "default": "", "effect": "live"}' "$1" "$2" "${3:+, \"id\": $3}"; }
R() { printf '{"name": "%s", "type": {"base": "list", "elem": {"base": "record", "fields": [%s]}}%s, "default": [], "effect": "live"}' "$1" "$2" "${3:+, \"id\": $3}"; }
SUB() { printf '{"name": "%s", "type": {"base": "%s"%s}%s}' "$1" "$2" "${3:+, \"ref\": \"$3\"}" "${4:+, \"id\": $4}"; }
kid() { nx get kind "$1" --tenant demo; say "$OUT" | grep -E "^ +[0-9]+ +$2 " | awk '{print $1}' | head -1; }
codes() { say "$OUT" | grep -o 'error\[[A-Z0-9]*\]' | sort -u | tr '\n' ' '; }
first() { say "$OUT" | grep 'error\[' | head -1 | sed 's/^ *//' | cut -c1-200; }

start "$W/s" || exit 2
tenant demo >/dev/null

say "== T: a reference sub-field's target kind in the same changeset"
cs demo "$(kindch tgt "$(F label string)")"
cs demo "$(Dl kind tgt)" "$(kindch holder "$(R src "$(SUB x ref tgt)")")"
committed && bad "T1 a kind deleted in the changeset is accepted as a sub-field's target" || held "T1 deleting the target kind in the same changeset is refused ($(codes))"
csplan demo "$(kindch holder2 "$(R src "$(SUB x ref later)")")" "$(kindch later "$(F label string)")"
s1=$(codes)
csplan demo "$(kindch holder3 '{"name": "x", "type": {"base": "ref", "ref": "later"}, "effect": "live"}')" "$(kindch later "$(F label string)")"
s2=$(codes)
[ "$s1" = "$s2" ] && held "T2 a target kind declared later in the changeset: a sub-field and a top-level reference get the same answer (${s1:-accepted})" || bad "T2 sub-field: ${s1:-accepted}; top-level: ${s2:-accepted}"

say "== G: given identities"
cs demo "$(kindch g "$(F a string), $(F b string)")"
A=$(kid g a)
B=$(kid g b)
note "g: a $A, b $B"
cs demo "$(P g o1 '{"a": "A-value", "b": "B-value"}')"
csplan demo "$(kindch g "$(F a string "$B"), $(F b string "$A")")"
SWAP=$OUT
note "the swap's plan: $(say "$SWAP" | grep 'renamed' | sed 's/^ *//' | tr '\n' '|')"
cs demo "$(kindch g "$(F a string "$B"), $(F b string "$A")")"
if committed; then
	nx get g o1 --tenant demo
	o=$(say "$OUT" | grep -E '^ +[0-9]+ [ab] ' | sed 's/^ *//' | tr -s ' ' | tr '\n' ';')
	# A swap by identity is two renames: each identity keeps its value; the plan must say so.
	say "$SWAP" | grep -q 'a (field 1): renamed to b' && say "$SWAP" | grep -q 'b (field 2): renamed to a' &&
		held "G1 a swap of identities is two renames the plan names; each identity keeps its value ($o)" ||
		bad "G1 a swap of identities committed with no rename in the plan; o1 reads $o"
else held "G1 a swap of identities is refused: $(first)"; fi
# The same swap on two reference fields: different targets, and a reference with a string.
cs demo "$(kindch gr "$(R m "$(SUB v ref volume)"), $(R s "$(SUB x ref secret)")")"
nx get kind gr --tenant demo
VM=$(say "$OUT" | grep -E '^ +[0-9]+ m ' | awk '{print $1}')
VS=$(say "$OUT" | grep -E '^ +[0-9]+ s ' | awk '{print $1}')
csplan demo "$(kindch gr "$(R m "$(SUB v ref volume)" "$VS"), $(R s "$(SUB x ref secret)" "$VM")")"
has 'error[' && held "G1b two reference record fields swap identities ($VM, $VS) with different targets: refused: $(first)" || bad "G1b two reference record fields with different targets swap identities: accepted"

cs demo "$(kindch g2 "$(F a string), $(F b string)")"
A2=$(kid g2 a)
cs demo "$(kindch g2 "$(F c string), $(F b string), $(F a string "$A2")" '[{"step": "rename", "field": "a", "to": "c"}]')"
committed && bad "G2 rename a to c, and a new a given a's old identity $A2: committed" || held "G2 rename a to c and a new a given $A2: refused: $(first)"

cs demo "$(kindch g3 "$(F a string), $(F b string)")"
B3=$(kid g3 b)
cs demo "$(kindch g3 "$(F a string)" '[{"step": "drop", "field": "b"}]')"
note "g3 drop b ($B3): $(committed && say "committed at $IDX" || first)"
cs demo "$(kindch g3 "$(F a string), $(F b string "$B3")")"
committed && bad "G3 b dropped, then given its identity $B3 again by the next revision: committed" || held "G3 b dropped, then given $B3 again: refused: $(first)"

cs demo "$(kindch g4 "$(R r1 "$(SUB x string)"), $(R r2 "$(SUB y string)")")"
nx get kind g4 --tenant demo
note "g4: $(say "$OUT" | grep -E '^ +[0-9]+ (r1|r2) ' | sed 's/^ *//' | tr '\n' '|')"
Y=$(say "$OUT" | grep -E '^ +[0-9]+ r2 ' | grep -oE '[{,] ?[0-9]+ y ' | grep -oE '[0-9]+' | head -1)
if [ -n "$Y" ]; then
	csplan demo "$(kindch g4 "$(R r1 "$(SUB x string)"), $(R r3 "$(SUB y string "" "$Y")")" '[{"step": "drop", "field": "r2"}]')"
	has 'error[' && held "G4 sub-field y's identity $Y moved to a new record field r3: refused: $(first)" || bad "G4 sub-field y's identity $Y moved to a new record field r3 as r2 drops: accepted"
	csplan demo "$(kindch g4 "$(R r1 "$(SUB x string)"), $(F z string "$Y")" '[{"step": "drop", "field": "r2"}]')"
	has 'error[' && held "G5 a top-level field given sub-field identity $Y as r2 drops: refused: $(first)" || bad "G5 a top-level field given sub-field y's identity $Y as r2 drops: accepted"
	csplan demo "$(kindch g4 "$(R r1 "$(SUB x string), $(SUB y string "" "$Y")"), $(R r2 "$(SUB y string)")")"
	has 'error[' && held "G4b r2's sub-field identity $Y given to a new sub-field of r1 while r2 keeps it: refused: $(first)" || bad "G4b r2.y's identity $Y given to r1.y while r2 keeps it: accepted"
else
	bad "G4, G5 not run: sub-field y's identity not found: $(say "$OUT" | head -12 | tr '\n' '|')"
fi

cs demo "$(kindch g6 "$(F a string)")"
cs demo "$(kindch g6 "$(F a string), $(F hi string 5000)")"
committed && held "G6 a field given 5000, above the counter: committed" || bad "G6 a field given 5000 above the counter is refused: $(first)"
cs demo "$(kindch g6 "$(F a string), $(F hi string 5000), $(F next string)")"
N=$(kid g6 next)
committed && [ "${N:-0}" -gt 5000 ] && held "G6b the next field takes $N, above 5000" || bad "G6b the next field: ${IDX:-refused} id ${N:-none}: $(first)"
cs demo "$(kindch g6 "$(F a string), $(F hi string 5000), $(F next string), $(F mid string 4000)")"
note "G6c a field given 4000, below the counter, never held: $(committed && say "committed" || first)"

say "== S: a seed kind a person extends"
nx get kind volume --tenant root
note "volume kind: $(say "$OUT" | grep -E '^ +[0-9]+ [a-z_]+ ' | sed 's/^ *//' | cut -c1-40 | tr '\n' '|')"
summary
