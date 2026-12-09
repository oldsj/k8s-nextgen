#!/bin/bash
# Slice 3's verification and fix, High 2, the other side: a person's changes to a seed kind
# (secret, and workload for one add), each on its own copy of a fresh store. A change must be
# refused, or the same binary must start on the store afterwards with its seed check ok; an
# added field must be accepted. Prints HELD or BROKE per change.
# Usage: NEXTGEN=... W=... bash slice3_seedside.sh
. "$(dirname "$0")/slice3_common.sh"
# kk KIND PYEXPR [STEPS]: the kind as stored, with PYEXPR applied to k (its fields, as a dict)
# and f (its list of fields), as a put of the kind.
kk() {
	local cl cv cp dg fs
	nx get kind "$1" --tenant root --field class
	cl=$OUT
	nx get kind "$1" --tenant root --field converges
	cv=$OUT
	nx get kind "$1" --tenant root --field copies
	cp=$OUT
	nx get kind "$1" --tenant root --field diagnoses
	dg=$OUT
	nx get kind "$1" --tenant root --field fields
	fs=$OUT
	printf '{"class": "%s", "converges": "%s", "copies": %s, "diagnoses": %s, "fields": %s, "migration": [%s]}\n' "$cl" "$cv" "$cp" "$dg" "$fs" "${3:-}" |
		python3 -I -c "import json,sys; k=json.load(sys.stdin); f=k['fields']; P=([x for x in f if x['name']=='provider']+[{}])[0]; $2; print(json.dumps({'changes': [{'op': 'put', 'kind': 'kind', 'name': '$1', 'fields': k}]}))"
}
tokens
start "$W/s0" || exit 1
kk secret 'P.update(type={"base": "enum", "values": ["file", "vault"]})' >"$W/widen.json"
kk secret 'P.update(indexed=True)' >"$W/index.json"
kk secret 'P.update(effect="restart")' >"$W/effect.json"
kk secret 'P.pop("default")' >"$W/nodefault.json"
kk secret 'P.update(required=True)' >"$W/required.json"
kk secret 'P.update(name="prov")' '{"step": "rename", "field": "provider", "to": "prov"}' >"$W/rename.json"
kk secret 'P.update(type={"base": "enum", "values": ["file", "vault"]})' '{"step": "convert", "field": "provider", "fallback": "file"}' >"$W/convert.json"
kk secret 'f.remove(P)' '{"step": "drop", "field": "provider"}' >"$W/drop.json"
kk secret 'k["diagnoses"]=[]' >"$W/dgdrop.json"
kk secret 'k["diagnoses"].append({"code": "R0599", "facts": [], "message": "x"})' >"$W/dgadd.json"
kk secret 'k["diagnoses"][0]["help"]+=" (reworded)"' >"$W/dgword.json"
kk secret 'k["copies"]=(k["copies"] or [])+["tenant"]' >"$W/copies.json"
kk secret 'k["converges"]="controller"' >"$W/converges.json"
kk secret 'k["class"]="decision"' >"$W/class.json"
kk secret 'f.append({"name": "zz", "type": {"base": "string", "max_len": 8}, "required": True, "effect": "live"})' '{"step": "default", "field": "zz", "value": "x"}' >"$W/add.json"
kk secret 'f.append({"name": "zo", "type": {"base": "string", "max_len": 8}, "default": "", "effect": "live"})' >"$W/addopt.json"
kk workload 'f.append({"name": "zz", "type": {"base": "string", "max_len": 8}, "default": "", "effect": "live"})' >"$W/wadd.json"
stop
for t in widen index effect nodefault required rename convert drop dgdrop dgadd dgword copies converges class add addopt wadd; do
	copy "$W/s0" "$W/s-$t"
	start "$W/s-$t" || continue
	nx apply -f "$W/$t.json" --tenant root
	a="exit $CODE: $(say "$OUT" | grep -E 'error|committed' | head -1 | cut -c1-200)"
	stop
	case $t in add | addopt | wadd) [ "$CODE" = 0 ] || bad "$t: an added field was refused: $a" ;; esac
	if [ "$CODE" != 0 ]; then
		held "$t: refused: $a"
		continue
	fi
	if start "$W/s-$t"; then
		stop
		s=$("$NEXTGEN" debug seed --check 2>&1 | tail -1)
		case $s in ok*) held "$t: accepted ($a); the same binary starts; seed check $s" ;; *) bad "$t: seed check: $s" ;; esac
	else
		bad "$t: accepted ($a); the same binary does not start: $(tail -2 "$W/s-$t.err" | grep -v '^raft' | tr '\n' ';' | cut -c1-200)"
	fi
done
