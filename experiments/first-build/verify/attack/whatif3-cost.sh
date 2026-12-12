#!/usr/bin/env bash
# whatif3-cost.sh: what one `what-if volume NAME missing` costs on a store with 500 workloads
# and 200 pinned volumes (200 of the workloads mount one each), on two fake nodes. It prints
# the answer's own took_ms for five asks, the wall time of each, and the server's GC trace
# lines during the asks (GODEBUG=gctrace=1), from which allocation is read roughly.
#
#   NEXTGEN=/path/to/nextgen verify/attack/whatif3-cost.sh
set -u
BIN=${NEXTGEN:?set NEXTGEN to the binary}
TMPROOT=${TMPDIR:-/tmp}
TMPROOT=${TMPROOT%/}
WORK=$(mktemp -d "$TMPROOT/wi3cost.XXXXXX")
D=$WORK/main TOK=$WORK/tokens
PID="" APID="" BPID=""
say() { printf '%s\n' "$*"; }
cleanup() { for p in $APID $BPID $PID; do kill -9 "$p" 2>/dev/null; done; wait 2>/dev/null; }
trap cleanup EXIT
nx() { OUT=$(env NEXTGEN_TOKEN="$TOKEN_owner" "$BIN" "$@" --dir "$D" 2>&1); CODE=$?; }
ms() { perl -MTime::HiRes=time -e 'printf "%.0f", time*1000'; }
TOKEN_owner=$("$BIN" token add --file "$TOK" --person owner --role admin | tail -1)
TOKEN_a=$("$BIN" token add --file "$TOK" --node a | tail -1)
TOKEN_b=$("$BIN" token add --file "$TOK" --node b | tail -1)
mkdir -p "$D" "$WORK/a" "$WORK/b"
GODEBUG=gctrace=1 "$BIN" server --dir "$D" --tokens "$TOK" --secret-key "$D.secrets.key" --time-scale 10 >>"$D.out" 2>>"$D.err" &
PID=$!
until [ -f "$D/nextgen.addr" ]; do sleep 0.1; done
URL="http://$(cat "$D/nextgen.addr")"
"$BIN" fake run --server "$URL" --node a --token "$TOKEN_a" --dir "$WORK/a" --time-scale 10 >>"$WORK/a.log" 2>&1 &
APID=$!
"$BIN" fake run --server "$URL" --node b --token "$TOKEN_b" --dir "$WORK/b" --time-scale 10 >>"$WORK/b.log" 2>&1 &
BPID=$!
printf '{"changes":[{"op":"put","kind":"tenant","name":"wi","fields":{"description":"cost"}}]}' >"$WORK/t.json"
nx apply -f "$WORK/t.json" --tenant root
IMG=docker.io/library/busybox:1.37
for b in 0 1 2 3 4; do
	f=$WORK/c$b.json
	{
		printf '{"changes":['
		sep=""
		for i in $(seq $((b * 100)) $((b * 100 + 99))); do
			if [ "$i" -lt 200 ]; then
				printf '%s{"op":"put","kind":"volume","name":"v%d","fields":{"class":"pinned","size":"64Mi"}}' "$sep" "$i"
				sep=","
				printf ',{"op":"put","kind":"workload","name":"w%d","fields":{"image":"%s","mounts":[{"volume":"v%d","path":"/data"}]}}' "$i" "$IMG" "$i"
			else
				printf '%s{"op":"put","kind":"workload","name":"w%d","fields":{"image":"%s"}}' "$sep" "$i" "$IMG"
			fi
			sep=","
		done
		printf ']}'
	} >"$f"
	nx apply -f "$f" --tenant wi
	say "apply batch $b: exit $CODE $(say "$OUT" | grep -m2 -E "error|help" | cut -c1-200)"
done
end=$((SECONDS + 240))
while :; do
	nx list instance --tenant wi
	n=$(say "$OUT" | grep -c 'placed')
	nx what-if volume v7 missing --tenant wi --json
	ex=$(say "$OUT" | grep -o '"existing":true' | head -1)
	[ "$n" -ge 500 ] && [ -n "$ex" ] && break
	[ $SECONDS -ge $end ] && { say "only $n placed after 240 s; existing: $ex"; break; }
	sleep 2
done
sleep 5
say "instances placed: $n"
g0=$(grep -c '^gc ' "$D.err")
for i in 1 2 3 4 5; do
	t0=$(ms)
	nx what-if volume v7 missing --tenant wi --json
	t1=$(ms)
	say "ask $i: exit $CODE, wall $((t1 - t0)) ms, took_ms $(say "$OUT" | grep -o '"took_ms":[0-9]*' | cut -d: -f2), objects $(say "$OUT" | grep -o '"objects":[0-9]*' | cut -d: -f2), evaluations $(say "$OUT" | grep -o '"evaluations":[0-9]*' | cut -d: -f2), changed $(say "$OUT" | grep -o '"changed":[0-9]*' | tail -1 | cut -d: -f2), bytes $(printf %s "$OUT" | wc -c | tr -d ' ')"
done
g1=$(grep -c '^gc ' "$D.err")
say "server GC cycles during the five asks (with the cluster running beside them): $((g1 - g0))"
grep '^gc ' "$D.err" | tail -n $((g1 - g0)) | sed 's/^/  /' | cut -c1-160
g0=$(grep -c '^gc ' "$D.err")
sleep 5
g1=$(grep -c '^gc ' "$D.err")
say "server GC cycles in 5 s with no ask: $((g1 - g0))"
say "rss kib of the server: $(ps -o rss= -p "$PID")"
