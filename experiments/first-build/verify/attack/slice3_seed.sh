#!/bin/bash
# Slice 3 attacks 8 and 10: changes by changeset to kinds the release seeds. tenant.description
# is a seed field no release code reads: drop it, rename it, convert it, each on its own copy,
# then restart the same binary. workload gains a field by a default step, which moves every
# workload (a converged kind): do the controllers write a decision for the moved workload?
# Usage: NEXTGEN=... W=... bash slice3_seed.sh
. "$(dirname "$0")/slice3_common.sh"
EX=$(cd "$(dirname "$0")/../.." && pwd)/examples/stage1
tokens
start "$W/seed" || exit 1
sed "s/NAME/demo/" "$X3/tenant.json" >"$W/demo.json"
nx apply -f "$W/demo.json" --tenant root
nx apply -f "$EX/front.json" --tenant demo
note "front: exit $CODE $(say "$OUT" | head -1)"
# kk KIND FIELDS_EDIT STEPS: kind KIND (root) as it reads, its fields piped through python FIELDS_EDIT, with STEPS.
kk() {
	local cl cv cp dg fs
	nx get kind "$1" --tenant root --field class; cl=$OUT
	nx get kind "$1" --tenant root --field converges; cv=$OUT
	nx get kind "$1" --tenant root --field copies; cp=$OUT
	nx get kind "$1" --tenant root --field diagnoses; dg=$OUT
	nx get kind "$1" --tenant root --field fields
	fs=$(say "$OUT" | python3 -I -c "import json,sys; f=json.load(sys.stdin); $2; print(json.dumps(f))")
	printf '{"changes": [{"op": "put", "kind": "kind", "name": "%s", "fields": {"class": "%s", "converges": "%s", "copies": %s, "diagnoses": %s, "fields": %s, "migration": [%s]}}]}\n' \
		"$1" "$cl" "$cv" "$cp" "$dg" "$fs" "$3"
}
kk tenant 'f=[x for x in f if x["name"]!="description"]' '{"step": "drop", "field": "description"}' >"$W/td.json"
kk tenant '[x.update(name="desc") for x in f if x["name"]=="description"]' '{"step": "rename", "field": "description", "to": "desc"}' >"$W/tr.json"
kk tenant '[x.update(type={"base": "list", "elem": x["type"]}, default=[]) for x in f if x["name"]=="description"]' '{"step": "convert", "field": "description", "fallback": []}' >"$W/tc.json"
kk workload 'f.append({"name": "label", "type": {"base": "string", "max_len": 20}, "required": True, "effect": "live"})' '{"step": "default", "field": "label", "value": "x"}' >"$W/wl.json"
kk workload '[x.update(name="cmd") for x in f if x["name"]=="command"]' '{"step": "rename", "field": "command", "to": "cmd"}' >"$W/wc.json"
kk route 'f=[x for x in f if x["name"]!="certificate"]' '{"step": "drop", "field": "certificate"}' >"$W/rc.json"
nx get workload front --tenant demo --field id
FID=$OUT
stop
for t in td tr tc; do
	copy "$W/seed" "$W/seed-$t"
	start "$W/seed-$t" || continue
	nx plan -f "$W/$t.json" --tenant root
	say "-- $t plan: exit $CODE: $(say "$OUT" | grep -E 'error|migration of|dropped|renamed|converted|objects rewritten|tenant root' | head -6 | tr '\n' ';' | cut -c1-300)"
	nx apply -f "$W/$t.json" --tenant root
	say "-- $t apply: exit $CODE: $(say "$OUT" | grep -E 'error|committed|rewritten|failed' | head -3 | tr '\n' ';' | cut -c1-300)"
	nx apply -f "$W/demo.json" --tenant root
	say "-- $t then a put of tenant demo: exit $CODE $(say "$OUT" | head -2 | tr '\n' ';' | cut -c1-200)"
	say "-- failed_entries $(field failed_entries)"
	stop
	n0=$(wc -l <"$W/seed-$t.out")
	if start "$W/seed-$t"; then
		say "-- $t restart: started; $(tail -n +$((n0 + 1)) "$W/seed-$t.out" | grep -E 'error|brings|finalize|refuse' | head -4 | tr '\n' ';' | cut -c1-300)"
		nx get kind tenant --tenant root
		say "   kind tenant: $(say "$OUT" | grep -E 'describes|description|desc ' | tr '\n' ';')"
		stop
	else
		say "-- $t restart: did not start: $(tail -4 "$W/seed-$t.err" | tr '\n' ';' | cut -c1-400)"
	fi
done
copy "$W/seed" "$W/seed-w"
start "$W/seed-w" || exit 1
for t in wc rc; do
	nx plan -f "$W/$t.json" --tenant root
	say "-- $t plan: exit $CODE: $(say "$OUT" | grep -E 'error' | head -2 | tr '\n' ';' | cut -c1-300)"
done
L=$(field last)
nx get workload front --tenant demo --field rev
R0=$OUT
nx apply -f "$W/wl.json" --tenant root
say "-- workload label by a default step: exit $CODE: $(say "$OUT" | grep -E 'error|committed|rewritten' | head -3 | tr '\n' ';' | cut -c1-300)"
sleep 5
nx get workload front --tenant demo --field rev
say "-- front revision $R0 -> $OUT"
nx decisions --from "$L" --target "$FID" --count
say "-- decisions naming front since $L: $OUT"
nx decisions --from "$L" --count
say "-- decisions since $L, any target: $OUT"
say "-- failed_entries $(field failed_entries); last $L -> $(field last)"
stop
n0=$(wc -l <"$W/seed-w.out")
if start "$W/seed-w"; then
	say "-- restart after the workload move: started; $(tail -n +$((n0 + 1)) "$W/seed-w.out" | grep -E 'error|brings|finalize' | head -3 | tr '\n' ';' | cut -c1-300)"
	stop
else
	say "-- restart after the workload move: did not start: $(tail -3 "$W/seed-w.err" | tr '\n' ';' | cut -c1-300)"
fi
