#!/bin/bash
# Slice 3 attack 4: the scan pages a tenant's objects by name, 1,000 at a time, and a retiring
# object can share its name with a live one. Here the 1,000th row (by name, then id) is the
# retiring "b" and the 1,001st the live "b", which the scan then skips. (a) A narrowing of
# size (max_len 16 -> 2) is checked against every object but b, and b's size is 11 bytes.
# (b) A convert of size to int moves every object but b; the applier finds b left behind.
# Before the fix both parts showed the defect; since it (plans/stage3.md, "Verification and
# fix: slice 3") each prints HELD, or BROKE if it comes back.
# Usage: NEXTGEN=... W=... bash slice3_paging.sh
. "$(dirname "$0")/slice3_common.sh"
tokens
start "$W/p" || exit 1
sed "s/NAME/demo/" "$X3/tenant.json" >"$W/demo.json"
nx apply -f "$W/demo.json" --tenant root
nx apply -f "$X3/kind-team.json" --tenant demo
nx apply -f "$X3/kind-ticket.json" --tenant demo
printf '{"changes": [{"op": "put", "kind": "team", "name": "t1", "fields": {"lead": "ann"}}]}\n' >"$W/team.json"
nx apply -f "$W/team.json" --tenant demo
{
	printf '{"changes": ['
	i=0
	while [ $i -lt 999 ]; do
		[ $i -gt 0 ] && printf ','
		printf '{"op": "put", "kind": "ticket", "name": "a%04d", "fields": {"size": "1", "team": "t1"}}' $i
		i=$((i + 1))
	done
	printf ']}\n'
} >"$W/a.json"
nx apply -f "$W/a.json" --tenant demo
note "999 tickets: $(say "$OUT" | head -1)"
printf '{"changes": [{"op": "put", "kind": "ticket", "name": "b", "fields": {"size": "1", "team": "t1"}}]}\n' >"$W/b1.json"
printf '{"changes": [{"op": "delete", "kind": "ticket", "name": "b"}]}\n' >"$W/bd.json"
printf '{"changes": [{"op": "put", "kind": "ticket", "name": "b", "fields": {"size": "LONGVALUE12", "team": "t1"}}]}\n' >"$W/b2.json"
nx apply -f "$W/b1.json" --tenant demo
nx apply -f "$W/bd.json" --tenant demo
nx apply -f "$W/b2.json" --tenant demo
nx list ticket --tenant demo
note "list: $(say "$OUT" | grep -c .) rows; $(say "$OUT" | grep '^b ' | tr '\n' ';')"
stop
copy "$W/p" "$W/p2"

# (a) The narrowing.
start "$W/p" || exit 1
sed 's/"max_len": 16/"max_len": 2/' "$X3/kind-ticket.json" >"$W/narrow.json"
nx plan -f "$W/narrow.json" --tenant demo
note "plan: exit $CODE: $(say "$OUT" | grep -E 'narrowed|checked|rewritten|error' | tr '\n' ';')"
PA=$OUT PC=$CODE
nx apply -f "$W/narrow.json" --tenant demo
note "apply: exit $CODE: $(say "$OUT" | head -3 | tr '\n' ';')"
# Since the fix (plans/stage3.md, "Verification and fix: slice 3"): the scan pages on (name,
# identity), so the plan reads the live b, and both plan and apply refuse the narrowing.
if [ "$PC" = 2 ] && [ "$CODE" = 2 ] && say "$PA" | grep -q '^error\[P0104\] b.size: ticket b in tenant root/demo does not fit'; then
	held "(a) the narrowing to max_len 2 is refused, naming the live ticket b"
else
	bad "(a) the narrowing was not refused naming b: plan exit $PC, apply exit $CODE"
fi
nx get ticket b --tenant demo
note "b: $(say "$OUT" | grep -E 'size|kind revision' | tr '\n' ';')"
nx get kind ticket --tenant demo
note "kind: $(say "$OUT" | grep -E 'describes|size' | tr '\n' ';')"
if [ "$CODE" = 0 ] && nx get ticket b --tenant demo && has_long=$(say "$OUT" | grep -c 'LONGVALUE12') && [ "$has_long" -gt 0 ] && nx get kind ticket --tenant demo && say "$OUT" | grep -q 'max_len 2\|"max_len":2\|max 2'; then
	bad "(a) the narrowing to max_len 2 committed, and live ticket b still has size \"LONGVALUE12\""
fi
printf '{"changes": [{"op": "put", "kind": "ticket", "name": "b", "fields": {"size": "LONGVALUE12", "team": "t1"}}]}\n' >"$W/b3.json"
nx plan -f "$W/b3.json" --tenant demo
note "a put of b as it is, after: exit $CODE: $(say "$OUT" | head -2 | tr '\n' ';')"
stop

# (b) The convert.
start "$W/p2" || exit 1
sed -e 's/"size", "type": {"base": "string", "max_len": 16}/"size", "type": {"base": "int"}/' "$X3/kind-ticket.json" |
	sed 's/}]}}]}$/}], "migration": [{"step": "convert", "field": "size", "fallback": 0}]}}]}/' >"$W/conv.json"
nx plan -f "$W/conv.json" --tenant demo
note "plan: exit $CODE: $(say "$OUT" | grep -E 'checked|objects rewritten|entry size|error' | tr '\n' ';')"
L=$(field last)
nx apply -f "$W/conv.json" --tenant demo
note "apply: exit $CODE: $(say "$OUT" | head -3 | tr '\n' ';')"
AC=$CODE
FE=$(field failed_entries) KR=$(krev)
note "last index $L -> $(field last); failed_entries $FE; kind ticket revision $KR"
D=$W/p2
C=$(counts | tr '\n' ';')
note "$C"
if [ "$AC" = 0 ] && [ "$FE" = 0 ] && [ "$KR" = 2 ] && say "$C" | grep -q 'ticket revision 1: 0 live' && say "$C" | grep -q 'ticket revision 2: 1000 live'; then
	held "(b) the convert moves all 1,001 live and retiring tickets, b included; no failed entry"
else
	bad "(b) the convert: apply exit $AC, failed_entries $FE, revision $KR, $C"
fi
stop
