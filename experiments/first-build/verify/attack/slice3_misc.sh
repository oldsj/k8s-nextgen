#!/bin/bash
# Slice 3 attacks 6, 7 and 9, on a copy of the base store (slice3_common.sh: base): history and
# as-of across the convert, a token granted only demo/sub, the rewrite warning, a child tenant's
# and another person's change to the kind, an approval that carries a migration, and a drop of
# the reference field team. Prints what each shows; the reader judges.
# Usage: NEXTGEN=... W=... bash slice3_misc.sh
. "$(dirname "$0")/slice3_common.sh"
copy "$W/base" "$W/misc"
P4=$("$NEXTGEN" token add --file "$TOK" --person p4 --role admin --tenant root/demo/sub | tail -1)
as4() {
	OUT=$(NEXTGEN_TOKEN=$P4 "$NEXTGEN" "$@" --dir "$D" 2>&1)
	CODE=$?
}
start "$W/misc" || exit 1
sleep 1
I0=$(field last)
nx get ticket t9 --tenant demo --field id
T9=$OUT
as3 get ticket s9 --tenant demo/sub --field id
S9=$OUT
nx get ticket t9 --tenant demo --at "$I0"
TIME0=$(say "$OUT" | sed -n 's/^as of index [^,]*, commit time \(.*\)$/\1/p')
say "-- before: index $I0, commit time $TIME0"
sleep 1.2

say "== 7: an approval that carries the migration"
nx approve -f "$W/k5.json" --tenant demo
say "$OUT" | grep -E 'approval|hash|committed|rewritten|error' | head -4
AP=$(say "$OUT" | sed -n 's/^approval \([0-9a-f-]*\).*/\1/p; s/^.*approval \([0-9a-f]\{8\}-[0-9a-f-]*\).*$/\1/p' | head -1)
say "   approval id: $AP"
# A write to one ticket between the approval and its apply changes the diff.
printf '{"changes": [{"op": "put", "kind": "ticket", "name": "t3", "fields": {"size": "4", "team": "t1"}}]}\n' >"$W/t3.json"
nx apply -f "$W/t3.json" --tenant demo
nx apply --approval "$AP" --tenant demo
say "-- apply of the approval after a write to t3: exit $CODE: $(say "$OUT" | head -3 | tr '\n' ';' | cut -c1-300)"
as3 apply --approval "$AP" --tenant demo
say "-- p3 applies owner's approval: exit $CODE: $(say "$OUT" | head -2 | tr '\n' ';' | cut -c1-200)"

say "== the migration (owner)"
nx apply -f "$W/k5.json" --tenant demo
say "   $(say "$OUT" | grep -E 'committed|rewritten|error' | tr '\n' ';')"
I1=$(field last)

say "== 6: history and as-of"
nx get ticket t9 --tenant demo --at "$I0"
say "-- get t9 --at I0 ($I0):"; say "$OUT" | grep -E 'as of|kind |size|team|->' | sed 's/^/     /'
nx get ticket t9 --tenant demo --at "$TIME0"
say "-- get t9 --at the time of I0 ($TIME0): $(say "$OUT" | grep -E 'as of|size' | tr '\n' ';')"
nx get ticket t9 --tenant demo
say "-- get t9 now: $(say "$OUT" | grep -E 'kind |size|->' | tr '\n' ';')"
nx diff --from "$I0" --to "$I1" --id "$T9"
say "-- diff t9 I0..I1:"; say "$OUT" | sed 's/^/     /' | head -6
nx diff --from "$I0" --to "$I1" --tenant demo
say "-- diff --tenant demo I0..I1: $(say "$OUT" | grep -c '^~') changed, first: $(say "$OUT" | sed -n '2,3p' | tr '\n' ';')"
nx history --id "$T9"
say "-- history t9:"; say "$OUT" | sed 's/^/     /' | head -12
nx list ticket --tenant demo --at "$I0"
say "-- list --at I0: $(say "$OUT" | grep -c 'size = "')  string sizes, $(say "$OUT" | grep -cE 'size = [0-9]') int sizes"
nx list ticket --tenant demo --at "$I1"
say "-- list --at I1: $(say "$OUT" | grep -c 'size = "')  string sizes, $(say "$OUT" | grep -cE 'size = [0-9]') int sizes"

say "== 6: a token granted only demo/sub"
as4 get ticket s9 --tenant demo/sub --at "$I0"
say "-- p4 get s9 --at I0: exit $CODE: $(say "$OUT" | grep -E 'as of|size|error' | tr '\n' ';')"
as4 get ticket t9 --tenant demo --at "$I0"
say "-- p4 get t9 (demo) --at I0: exit $CODE: $(say "$OUT" | head -1)"
as4 get --id "$T9" --at "$I0"
say "-- p4 get --id t9 --at I0: exit $CODE: $(say "$OUT" | head -1)"
as4 history --id "$T9"
say "-- p4 history t9: exit $CODE: $(say "$OUT" | head -1)"
as4 diff --from "$I0" --to "$I1" --tenant demo
say "-- p4 diff --tenant demo: exit $CODE: $(say "$OUT" | head -1)"
as4 diff --from "$I0" --to "$I1" --tenant demo/sub
say "-- p4 diff --tenant demo/sub: exit $CODE: $(say "$OUT" | head -2 | tr '\n' ';')"
as4 get kind ticket --tenant demo/sub
say "-- p4 get kind ticket from demo/sub: exit $CODE: $(say "$OUT" | grep -E 'migration|error|writer' | tr '\n' ';' | cut -c1-200)"
as4 history --id "$(nx get kind ticket --tenant demo --field id; say "$OUT")"
say "-- p4 history of the kind object: exit $CODE: $(say "$OUT" | head -1)"

say "== 7: writers and the warning"
nx list ticket --tenant demo
say "-- demo writers: $(say "$OUT" | awk '{print $5}' | sort | uniq -c | tr '\n' ' ')"
as3 list ticket --tenant demo/sub
say "-- sub writers: $(say "$OUT" | awk '{print $5}' | sort | uniq -c | tr '\n' ' ')"
printf '{"changes": [{"op": "put", "kind": "ticket", "name": "s2", "fields": {"size": 7, "team": "t1"}}]}\n' >"$W/s2.json"
as3 plan -f "$W/s2.json" --tenant demo/sub
say "-- p3 plan s2: $(say "$OUT" | grep -c 'warning\[W0801') warnings"
as3 apply -f "$W/s2.json" --tenant demo/sub
say "-- p3 apply s2: $(say "$OUT" | grep -c 'warning\[W0801') warnings: $(say "$OUT" | grep 'warning' | head -1)"
as3 apply -f "$W/s2.json" --tenant demo/sub
say "-- p3 apply s2 again: $(say "$OUT" | grep -c 'warning\[W0801') warnings"
printf '{"changes": [{"op": "delete", "kind": "ticket", "name": "s3"}]}\n' >"$W/s3d.json"
as3 plan -f "$W/s3d.json" --tenant demo/sub
say "-- p3 plan delete s3: $(say "$OUT" | grep -c 'warning\[W0801') warnings"
printf '{"changes": [{"op": "put", "kind": "ticket", "name": "t2", "fields": {"size": 7, "team": "t1"}}]}\n' >"$W/t2.json"
nx apply -f "$W/t2.json" --tenant demo
say "-- owner apply t2 in demo: $(say "$OUT" | grep -c 'warning\[') warnings"

say "== 7: a change to the kind from demo/sub, and from another person"
sed 's/"effect": "live"}\]/"effect": "live"}, {"name": "extra", "type": {"base": "string", "max_len": 8}, "default": "", "effect": "live"}]/; s/, "migration": \[[^]]*\]//' "$W/k5.json" >"$W/kx.json"
as3 plan -f "$W/kx.json" --tenant demo/sub
say "-- p3 plan of kind ticket in demo/sub: exit $CODE: $(say "$OUT" | grep -E 'error|migration of' | head -2 | tr '\n' ';')"
nx get kind ticket --tenant demo
say "-- kind ticket before: $(say "$OUT" | grep -E 'writer|describes' | tr '\n' ';')"
as3 apply -f "$W/kx.json" --tenant demo
say "-- p3 apply of owner's kind ticket in demo: exit $CODE: $(say "$OUT" | grep -E 'error|committed|update kind' | head -3 | tr '\n' ';')"
nx get kind ticket --tenant demo
say "-- kind ticket after: $(say "$OUT" | grep -E 'writer|describes' | tr '\n' ';')"

say "== 9: drop team, a reference field"
nx get ticket t5 --tenant demo --field id
T5=$OUT
nx list ticket --tenant demo
T5R=$(say "$OUT" | awk '$1 == "t5" && $6 == "retiring" {print $2}')
say "-- the retiring t5: $T5R"
nx get kind ticket --tenant demo --field fields
FS=$(say "$OUT")
FS2=$(say "$FS" | python3 -I -c 'import json,sys; f=json.load(sys.stdin); print(json.dumps([x for x in f if x["name"]!="team"]))')
printf '{"changes": [{"op": "put", "kind": "kind", "name": "ticket", "fields": {"class": "declared", "fields": %s, "migration": [{"step": "drop", "field": "team"}]}}]}\n' "$FS2" >"$W/kdrop.json"
nx apply -f "$W/kdrop.json" --tenant demo
say "-- drop team: exit $CODE: $(say "$OUT" | grep -E 'committed|rewritten|error' | tr '\n' ';' | cut -c1-300)"
I2=$(field last)
stop
(
	cd "$W/misc"
	for id in $T9 $T5R; do
		h=$(say "$id" | tr -d '-' | tr 'a-f' 'A-F')
		say "-- store_refs of $id: $(sqlite3 "file:state.db?immutable=1" "select field, pos, name from store_refs where hex(src) = '$h'" | tr '\n' ' ')"
	done
)
say "-- reference drift: $(D=$W/misc drift | wc -l | tr -d ' ')"
start "$W/misc" || exit 1
nx get ticket t9 --tenant demo --at "$I0"
say "-- t9 --at I0 after the drop: $(say "$OUT" | grep -E 'team|->' | tr '\n' ';')"
nx get --id "$T5R"
say "-- the retiring t5 now: $(say "$OUT" | grep -E 'state|team|->|kind ' | tr '\n' ';')"
printf '{"changes": [{"op": "delete", "kind": "team", "name": "t1"}]}\n' >"$W/delteam.json"
nx plan -f "$W/delteam.json" --tenant demo
say "-- delete team t1 after the drop: exit $CODE: $(say "$OUT" | head -3 | tr '\n' ';' | cut -c1-250)"
say "-- failed_entries $(field failed_entries)"
stop
