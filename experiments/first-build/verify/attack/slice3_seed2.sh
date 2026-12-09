#!/bin/bash
# Slice 3 attack 8, second part: secret.provider is the one seed field of a field-read kind that
# no release code reads. Rename it, drop it, each on a copy, then restart the same binary. And
# a field added by a default step to every other seed kind: which are refused, and does any
# accepted one fail at apply? Usage: NEXTGEN=... W=... bash slice3_seed2.sh (makes a fresh store
# at $W/seed unless slice3_seed.sh left one). Before the fix both committed and the same binary
# then refused the store (P0507); since it (plans/stage3.md, "Verification and fix: slice 3")
# both are refused with P0519 and the store starts: each prints HELD or BROKE.
. "$(dirname "$0")/slice3_common.sh"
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
if [ ! -d "$W/seed" ]; then
	tokens
	start "$W/seed" || exit 1
	stop
fi
copy "$W/seed" "$W/seed2"
start "$W/seed2" || exit 1
kk secret '[x.update(name="prov") for x in f if x["name"]=="provider"]' '{"step": "rename", "field": "provider", "to": "prov"}' >"$W/sr.json"
kk secret 'f=[x for x in f if x["name"]!="provider"]' '{"step": "drop", "field": "provider"}' >"$W/sd.json"
for k in actor certificate diagnosis dns_record grant instance node_session outcome placement provider_metadata volume_node; do
	kk $k 'f.append({"name": "zz", "type": {"base": "string", "max_len": 8}, "required": True, "effect": "live"})' '{"step": "default", "field": "zz", "value": "x"}' >"$W/k-$k.json"
	nx plan -f "$W/k-$k.json" --tenant root
	say "-- $k + zz by a default step: exit $CODE: $(say "$OUT" | grep -E 'error|objects rewritten' | head -2 | tr '\n' ';' | cut -c1-200)"
done
stop
for t in sr sd; do
	copy "$W/seed2" "$W/seed2-$t"
	start "$W/seed2-$t" || continue
	nx apply -f "$W/$t.json" --tenant root
	say "-- $t apply: exit $CODE: $(say "$OUT" | grep -E 'error|committed|rewritten' | head -3 | tr '\n' ';' | cut -c1-300)"
	[ "$CODE" = 2 ] && say "$OUT" | grep -q '^error\[P0519\] secret.provider (field 3): ' && held "$t: refused, P0519, naming the seed field" || bad "$t: not refused with P0519 (exit $CODE)"
	stop
	n0=$(wc -l <"$W/seed2-$t.out")
	if start "$W/seed2-$t"; then
		held "$t: the same binary starts on the store"
		say "-- $t restart: started; $(tail -n +$((n0 + 1)) "$W/seed2-$t.out" | grep -E 'error|brings|finalize|refuse' | head -4 | tr '\n' ';' | cut -c1-300)"
		nx get kind secret --tenant root
		say "   kind secret: $(say "$OUT" | grep -E 'describes|prov' | tr '\n' ';')"
		stop
	else
		bad "$t: the same binary refuses the store"
		say "-- $t restart: did not start: $(tail -6 "$W/seed2-$t.err" | grep -v '^raft' | tr '\n' ';' | cut -c1-500)"
		say "   its stdout: $(tail -n +$((n0 + 1)) "$W/seed2-$t.out" | head -8 | tr '\n' ';' | cut -c1-500)"
	fi
done
