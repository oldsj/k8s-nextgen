#!/bin/bash
# Slice 3 attack 7: kind ticket in demo is written by owner. p3, another person with a grant,
# changes it: first a narrowing that objects break (the plan must name them), then an added
# field, then a convert that rewrites owner's tickets. ADR 0004 refuses a put by anyone but an
# object's writer, kinds included. Before the fix p3's added field committed and made p3 the
# kind's writer; since it (plans/stage3.md, "Verification and fix: slice 3") each step prints
# HELD or BROKE. Then, on a fresh copy, the case the verifier inferred: p3's well-formed convert
# of size, which would rewrite owner's tickets, and the kind's own writer's convert, which
# rewrites p3's tickets in demo/sub and keeps their writer.
# Usage: NEXTGEN=... W=... bash slice3_writer.sh
. "$(dirname "$0")/slice3_common.sh"
copy "$W/base" "$W/writer"
start "$W/writer" || exit 1
sed 's/"max_len": 16/"max_len": 1/' "$W/k2.json" >"$W/narrow1.json"
nx plan -f "$W/narrow1.json" --tenant demo
say "-- owner narrows size to max_len 1 (\"XL\" breaks it): exit $CODE: $(say "$OUT" | grep -E 'error' | head -2 | tr '\n' ';' | cut -c1-300)"
nx get kind ticket --tenant demo
say "-- kind ticket: $(say "$OUT" | grep -E '^  writer|describes' | tr '\n' ';')"
sed 's/"effect": "live"}\]}}\]}/"effect": "live"}, {"name": "extra", "type": {"base": "string", "max_len": 8}, "default": "", "effect": "live"}]}}]}/' "$W/k2.json" >"$W/kx.json"
as3 apply -f "$W/kx.json" --tenant demo
say "-- p3 adds a field to owner's kind ticket: exit $CODE: $(say "$OUT" | grep -E 'error|committed|update kind' | head -2 | tr '\n' ';')"
[ "$CODE" = 2 ] && say "$OUT" | grep -q '^error\[P0401\] ticket: its writer is owner' && held "p3's added field is refused, P0401" || bad "p3's added field: exit $CODE"
nx get kind ticket --tenant demo
say "-- kind ticket: $(say "$OUT" | grep -E '^  writer|describes' | tr '\n' ';')"
say "$OUT" | grep -q '^  writer     owner,' && held "the kind's writer is still owner" || bad "the kind's writer changed"
as3 apply -f "$W/k5.json" --tenant demo
say "-- p3 converts size, rewriting owner's tickets: exit $CODE: $(say "$OUT" | grep -E 'error|committed|rewritten' | head -2 | tr '\n' ';')"
[ "$CODE" = 2 ] && say "$OUT" | grep -q '^error\[P0401\] ticket: its writer is owner' && held "p3's convert is refused, P0401" || bad "p3's convert: exit $CODE"
printf '{"changes": [{"op": "put", "kind": "ticket", "name": "t1", "fields": {"size": 9, "team": "t1"}}]}\n' >"$W/t1p3.json"
as3 apply -f "$W/t1p3.json" --tenant demo
say "-- for contrast, p3 puts owner's ticket t1: exit $CODE: $(say "$OUT" | grep -E 'error|committed' | head -1)"
stop

# The verifier's inferred case, run: on a fresh copy, p3's convert with a well-formed file.
copy "$W/base" "$W/writer2"
start "$W/writer2" || exit 1
L=$(field last)
as3 plan -f "$W/k5.json" --tenant demo
PC=$CODE PO=$OUT
as3 apply -f "$W/k5.json" --tenant demo
say "-- p3's well-formed convert of owner's kind: plan exit $PC, apply exit $CODE: $(say "$OUT" | grep -E 'error|committed|rewritten' | head -2 | tr '\n' ';')"
if [ "$PC" = 2 ] && [ "$CODE" = 2 ] && say "$PO$OUT" | grep -q '^error\[P0401\] ticket: its writer is owner' && [ "$(field last)" = "$L" ]; then
	held "p3's well-formed convert is refused at plan and apply, P0401, and the log does not move"
else
	bad "p3's well-formed convert: plan exit $PC, apply exit $CODE"
fi
# The kind's own writer rewrites the other writer's objects, and their writer is kept.
nx get ticket s3 --tenant demo/sub
W0=$(say "$OUT" | sed -n 's/^  writer  *\([^,]*\),.*/\1/p')
nx apply -f "$W/k5.json" --tenant demo
AC=$CODE
nx get ticket s3 --tenant demo/sub
W1=$(say "$OUT" | sed -n 's/^  writer  *\([^,]*\),.*/\1/p')
S1=$(say "$OUT" | grep -E ' size ' | tr -s ' ')
say "-- owner converts size: exit $AC; s3 before: $W0; after: $W1;$S1"
if [ "$AC" = 0 ] && [ -n "$W0" ] && [ "$W0" = "$W1" ] && [ "$W1" = p3 ]; then
	held "owner's convert rewrites p3's tickets in demo/sub, and s3 keeps writer p3"
else
	bad "owner's convert: exit $AC, s3's writer $W0 -> $W1"
fi
stop
