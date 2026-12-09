#!/bin/bash
# Slice 3 attack 5: the migration size limit (4 MiB). Blobs of 45,000 bytes, data converted to
# a list of one. At 90 blobs the entry is just under the limit and applies; the plan's size is
# compared with the entry the log holds. 4 more blobs put it over; the refusal must write
# nothing. Usage: NEXTGEN=... W=... bash slice3_size.sh
. "$(dirname "$0")/slice3_common.sh"
tokens
start "$W/size" || exit 1
sed "s/NAME/demo/" "$X3/tenant.json" >"$W/demo.json"
nx apply -f "$W/demo.json" --tenant root
cat >"$W/kblob.json" <<'EOF'
{"changes": [{"op": "put", "kind": "kind", "name": "blob", "fields": {"class": "declared", "fields": [
  {"name": "data", "type": {"base": "string", "max_len": 65536}, "default": "", "effect": "live"}]}}]}
EOF
nx apply -f "$W/kblob.json" --tenant demo
cat >"$W/kblob2.json" <<'EOF'
{"changes": [{"op": "put", "kind": "kind", "name": "blob", "fields": {"class": "declared", "fields": [
  {"name": "data", "type": {"base": "list", "elem": {"base": "string", "max_len": 65536}}, "default": [], "effect": "live"}],
  "migration": [{"step": "convert", "field": "data", "fallback": []}]}}]}
EOF
V=$(head -c 45000 /dev/zero | tr '\0' x)
blobs() { # PART FROM COUNT
	{
		printf '{"changes": ['
		i=0
		while [ $i -lt "$3" ]; do
			[ $i -gt 0 ] && printf ','
			printf '{"op": "put", "kind": "blob", "name": "b%s-%d", "fields": {"data": "%s"}}' "$1" $(($2 + i)) "$V"
			i=$((i + 1))
		done
		printf ']}\n'
	} >"$W/blobs$1.json"
	nx apply -f "$W/blobs$1.json" --tenant demo
	note "blobs $1: exit $CODE $(say "$OUT" | head -1)"
}
blobs 0 0 30
blobs 1 0 30
blobs 2 0 30
stop
copy "$W/size" "$W/size-over"
start "$W/size" || exit 1
nx plan -f "$W/kblob2.json" --tenant demo
SIZE=$(say "$OUT" | sed -n 's/^  entry size \([0-9]*\) bytes.*/\1/p')
say "-- 90 blobs: plan exit $CODE, entry size $SIZE: $(say "$OUT" | grep -E 'error|objects rewritten$' | head -2 | tr '\n' ';' | cut -c1-200)"
L=$(field last)
t0=$(python3 -I -c 'import time; print(time.time())')
nx apply -f "$W/kblob2.json" --tenant demo
t1=$(python3 -I -c 'import time; print(time.time())')
say "-- 90 blobs: apply exit $CODE in $(python3 -I -c "print(round($t1 - $t0, 2))") s: $(say "$OUT" | grep -E 'error|committed|rewritten' | head -2 | tr '\n' ';' | cut -c1-200)"
L2=$(field last)
stop
LOGSZ=$("$NEXTGEN" log read --dir "$W/size" --from "$((L2))" | tail -1 | python3 -I -c 'import json,sys; d=json.loads(sys.stdin.readline()); print(len(json.dumps(d["entry"], separators=(",", ":"))))')
say "-- the plan's size $SIZE; the logged entry at index $L2, re-encoded compactly: $LOGSZ bytes"
grep -E 'apply.*ms|took' "$W/size.out" | tail -2
start "$W/size-over" || exit 1
blobs 3 0 4
nx plan -f "$W/kblob2.json" --tenant demo
say "-- 94 blobs: plan exit $CODE: $(say "$OUT" | grep -E 'error|entry size' | head -2 | tr '\n' ';' | cut -c1-300)"
L=$(field last)
nx apply -f "$W/kblob2.json" --tenant demo
say "-- 94 blobs: apply exit $CODE; last index $L -> $(field last); failed_entries $(field failed_entries)"
stop
