#!/bin/bash
# Slice 3 attack 4, edges: a convert on a kind with no objects, and on a kind whose only object
# is retiring; a child tenant made, filled, and deleted before the convert; then a restart.
# Usage: NEXTGEN=... W=... bash slice3_edges.sh
. "$(dirname "$0")/slice3_common.sh"
tokens
start "$W/edge" || exit 1
sed "s/NAME/demo/" "$X3/tenant.json" >"$W/demo.json"
nx apply -f "$W/demo.json" --tenant root
for k in zero one; do
	printf '{"changes": [{"op": "put", "kind": "kind", "name": "%s", "fields": {"class": "declared", "fields": [{"name": "v", "type": {"base": "string", "max_len": 8}, "required": true, "effect": "live"}]}}]}\n' $k >"$W/k-$k.json"
	printf '{"changes": [{"op": "put", "kind": "kind", "name": "%s", "fields": {"class": "declared", "fields": [{"name": "v", "type": {"base": "int"}, "required": true, "effect": "live"}], "migration": [{"step": "convert", "field": "v", "fallback": 0}]}}]}\n' $k >"$W/k2-$k.json"
	nx apply -f "$W/k-$k.json" --tenant demo
done
printf '{"changes": [{"op": "put", "kind": "one", "name": "o", "fields": {"v": "5"}}]}\n' >"$W/o.json"
nx apply -f "$W/o.json" --tenant demo
printf '{"changes": [{"op": "delete", "kind": "one", "name": "o"}]}\n' >"$W/od.json"
nx apply -f "$W/od.json" --tenant demo
nx list one --tenant demo
note "one: $(say "$OUT" | tr '\n' ';')"
for k in zero one; do
	nx plan -f "$W/k2-$k.json" --tenant demo
	say "-- $k plan: exit $CODE: $(say "$OUT" | grep -E 'error|migration of|checked|objects rewritten$|entry size' | tr '\n' ';' | cut -c1-300)"
	nx apply -f "$W/k2-$k.json" --tenant demo
	say "-- $k apply: exit $CODE: $(say "$OUT" | grep -E 'error|committed|rewritten' | tr '\n' ';' | cut -c1-300)"
	say "   $(counts $k | tr '\n' ';' | sed 's/ (tables[^;]*//g; s/ (extends[^;]*//g')"
done
nx list one --tenant demo
note "one after: $(say "$OUT" | tr '\n' ';')"
# A child tenant with tickets of kind zero, then deleted.
sed "s/NAME/gone/" "$X3/tenant.json" >"$W/gone.json"
nx apply -f "$W/gone.json" --tenant demo
printf '{"changes": [{"op": "put", "kind": "zero", "name": "g", "fields": {"v": 3}}]}\n' >"$W/g.json"
nx apply -f "$W/g.json" --tenant demo/gone
note "an object in demo/gone: exit $CODE $(say "$OUT" | head -1)"
printf '{"changes": [{"op": "delete", "kind": "tenant", "name": "gone"}]}\n' >"$W/gd.json"
nx apply -f "$W/gd.json" --tenant demo
note "delete demo/gone: exit $CODE $(say "$OUT" | head -2 | tr '\n' ';')"
printf '{"changes": [{"op": "put", "kind": "kind", "name": "zero", "fields": {"class": "declared", "fields": [{"name": "v", "type": {"base": "string", "max_len": 8}, "required": true, "effect": "live"}], "migration": [{"step": "convert", "field": "v", "fallback": "0"}]}}]}\n' >"$W/k3-zero.json"
nx apply -f "$W/k3-zero.json" --tenant demo
say "-- zero back to string after demo/gone: exit $CODE: $(say "$OUT" | grep -E 'error|committed|rewritten|tenant' | tr '\n' ';' | cut -c1-300)"
say "-- failed_entries $(field failed_entries)"
stop
if start "$W/edge"; then say "-- restart: started"; stop; else say "-- restart failed"; fi
