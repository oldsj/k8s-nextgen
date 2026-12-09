#!/bin/sh
# Stage 3 slice 2 verifier: give team `long` in demo N revisions (default 10050), past the
# default read budget's 10,000 rows. Then compare a token granted below the root reading its
# history and diff by id with a read of an identity that does not exist.
# Usage: slice2_longhist.sh ENV [N]   (ENV is slice2_setup.sh's output, with P2B=a sib token)
. "$1"
N=${2:-10050}
BASE=http://$(cat "$D/nextgen.addr")
i=0
while [ $i -lt "$N" ]; do
	curl -s -m 10 -o /dev/null -X POST -H "Authorization: Bearer $OWN" -H 'Content-Type: application/json' \
		--data '{"tenant":"root/demo","changeset":{"changes":[{"op":"put","kind":"team","name":"long","fields":{"lead":"v'$i'"}}]}}' "$BASE/v1/apply"
	i=$((i + 1))
done
L=$(NEXTGEN_TOKEN=$OWN "$BIN" get team long --tenant demo --field id --dir "$D")
echo "L=$L" >>"$1"
TOKEN=${TOKEN:-$P2B}
for id in "$L" 01a25b74-0000-7000-8000-000000000000; do
	for p in "/v1/history?id=$id" "/v1/diff?id=$id&from=1.1&to=$(NEXTGEN_TOKEN=$OWN "$BIN" status --field applied --dir "$D" 2>/dev/null || echo 1.30)"; do
		curl -s -m 10 -w ' [%{http_code} %{time_total}s]\n' -H "Authorization: Bearer $TOKEN" "$BASE$p" | head -c 300
	done
done
