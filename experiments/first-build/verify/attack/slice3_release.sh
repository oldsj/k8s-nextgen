#!/bin/bash
# Slice 3 attack 8, last part: a person's migration of a seed kind, then a newer release. On
# release 2, workload gains a required field label by a default step, which gives workload a
# revision with tables of its own and moves every workload. Then release 3 starts on the store:
# (p) with release 2's seed, and (w) with an index added to workload.image. Built as overlays,
# as verify/attack/stage3-slice1.sh does. Usage: NEXTGEN=... W=... bash slice3_release.sh
. "$(dirname "$0")/slice3_common.sh"
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
EX=$ROOT/examples/stage1
KD=$ROOT/internal/kinds
REL=$ROOT/internal/release/release.go
OV=$W/ov
mkdir -p "$OV"
# The overlay is one release above this tree's (release 2 when written; 3 since typed
# references, slice 2): "release 2" and "release 3" below mean this tree's and the overlay's.
RA=$(sed -n 's/^const Version = \([0-9][0-9]*\)$/\1/p' "$REL")
sed "s/^const Version = $RA\$/const Version = $((RA + 1))/" "$REL" >"$OV/release3.go"
cat >"$OV/seed_w.go" <<'EOF'
package kinds

import (
	"bytes"
	"encoding/json"
)

func init() {
	for i := range seedKinds {
		if seedKinds[i].name != "workload" {
			continue
		}
		d := json.NewDecoder(bytes.NewReader([]byte(seedKinds[i].def)))
		d.UseNumber()
		var def map[string]any
		if err := d.Decode(&def); err != nil {
			panic(err)
		}
		for _, f := range def["fields"].([]any) {
			if m := f.(map[string]any); m["name"] == "image" {
				m["indexed"] = true
			}
		}
		b, _ := json.Marshal(def)
		seedKinds[i].def = string(b)
	}
}
EOF
printf '{"Replace": {"%s": "%s"}}\n' "$REL" "$OV/release3.go" >"$OV/p.json"
printf '{"Replace": {"%s": "%s", "%s": "%s"}}\n' "$REL" "$OV/release3.go" "$KD/aab_v_w.go" "$OV/seed_w.go" >"$OV/w.json"
for x in p w; do
	(cd "$ROOT" && go build -overlay "$OV/$x.json" -o "$W/nextgen-$x" ./cmd/nextgen) || { say "build $x failed"; exit 1; }
done
tokens
start "$W/rel" || exit 1
sed "s/NAME/demo/" "$X3/tenant.json" >"$W/demo.json"
nx apply -f "$W/demo.json" --tenant root
nx apply -f "$EX/front.json" --tenant demo
nx get kind workload --tenant root --field fields
FS=$(say "$OUT" | python3 -I -c 'import json,sys; f=json.load(sys.stdin); f.append({"name": "label", "type": {"base": "string", "max_len": 20}, "required": True, "effect": "live"}); print(json.dumps(f))')
kv() { nx get kind workload --tenant root --field "$1"; say "$OUT"; }
printf '{"changes": [{"op": "put", "kind": "kind", "name": "workload", "fields": {"class": "%s", "converges": "%s", "copies": %s, "diagnoses": %s, "fields": %s, "migration": [{"step": "default", "field": "label", "value": "x"}]}}]}\n' \
	"$(kv class)" "$(kv converges)" "$(kv copies)" "$(kv diagnoses)" "$FS" >"$W/wl.json"
nx apply -f "$W/wl.json" --tenant root
say "-- release 2: workload label by a default step: exit $CODE: $(say "$OUT" | grep -E 'error|committed|rewritten' | tr '\n' ';' | cut -c1-200)"
say "   $(counts workload | tr '\n' ';' | sed 's/ (tables[^;]*//g; s/ (extends[^;]*//g')"
stop
for x in p w; do
	copy "$W/rel" "$W/rel-$x"
	BIN=$NEXTGEN
	NEXTGEN=$W/nextgen-$x
	n0=$(wc -l <"$W/rel-$x.out")
	if start "$W/rel-$x"; then
		say "-- release 3 ($x) started: $(tail -n +$((n0 + 1)) "$W/rel-$x.out" | grep -E 'error|brings|~ kind|\+ |finalize|cluster version' | head -6 | tr '\n' ';' | cut -c1-400)"
		nx get workload front --tenant demo
		say "   front: exit $CODE $(say "$OUT" | grep -E 'label|image|kind revision' | tr -s ' ' | tr '\n' ';')"
		nx get kind workload --tenant root
		say "   workload: $(say "$OUT" | grep -E 'describes| label | image ' | tr -s ' ' | tr '\n' ';')"
		say "   $(counts workload | tr '\n' ';' | sed 's/ (tables[^;]*//g; s/ (extends[^;]*//g')"
		say "   failed_entries $(field failed_entries); cluster_version $(field cluster_version)"
		stop
	else
		say "-- release 3 ($x) did not start: $(tail -n +$((n0 + 1)) "$W/rel-$x.out" | grep -v '^raft' | tail -8 | tr '\n' ';' | cut -c1-600) / $(tail -2 "$W/rel-$x.err" | tr '\n' ';')"
	fi
	NEXTGEN=$BIN
done
