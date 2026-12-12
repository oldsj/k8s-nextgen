#!/usr/bin/env bash
# cp-scale.sh: stage 1's 5,000-tenant store with everything on (plans/home-trial.md, "Build log:
# shown after level 2 (control plane)", item 8). 5,000 tenants; one domain on the test bed with
# both halves; 200 of the tenants each with a workload and a route under it, served by one fake
# node. It prints the time for the 200 records to be answered, the start-up time of the full
# store, the pass times of controller:records and controller:certificates (with
# NEXTGEN_TEST_PASS_TIMES=1), the DNS queries of a pass that checks every kept record, the
# server's memory and the store's size. Run by nothing else; about 5 minutes.
#
# It needs Linux (it reads /proc) and the test bed up, with its variables in the environment:
#   set -a; . ./tb.env; set +a; NEXTGEN=bin/nextgen scripts/cp-scale.sh
set -uo pipefail

cd "$(dirname "$0")/.."
BIN=${NEXTGEN:-bin/nextgen}
for v in TESTBED_ZONE TESTBED_DNS TESTBED_DNS_PORT TESTBED_TSIG_NAME TESTBED_TSIG_SECRET_FILE TESTBED_ACME_DIRECTORY TESTBED_API_ROOT; do
	[ -n "${!v:-}" ] || { echo "cp-scale: $v is not set; bring the test bed up and load its variables" >&2; exit 1; }
done
TENANTS=${TENANTS:-5000}
ROUTES=${ROUTES:-200}
WORK=$(mktemp -d "${TMPDIR:-/tmp}/cp-scale.XXXXXX")
TOK=$WORK/tokens
D=$WORK/store
AUTH="$TESTBED_DNS:$TESTBED_DNS_PORT"
Z=$TESTBED_ZONE
PID="" FPID=""

say() { printf '%s\n' "$*"; }
fail() { say "FAIL: $*" >&2; say "work directory kept: $WORK" >&2; kill -TERM $$ 2>/dev/null; exit 1; }
trap 'exit 1' TERM
cleanup() { for p in $FPID $PID; do kill -9 "$p" 2>/dev/null; done; wait 2>/dev/null; }
trap cleanup EXIT
ms() { date +%s%3N; }
serve() {
	local i=0
	rm -f "$D/nextgen.addr"
	NEXTGEN_TEST_HOOKS=1 NEXTGEN_TEST_PASS_TIMES=1 "$BIN" server --dir "$D" --tokens "$TOK" --secret-key "$D.key" --dns-authority "$AUTH" \
		--tenant-budget $((TENANTS + 1)) >>"$D.out" 2>>"$D.err" &
	PID=$!
	while [ ! -f "$D/nextgen.addr" ]; do
		kill -0 "$PID" 2>/dev/null || fail "server exited while starting: $(grep -v '^raft' "$D.err" | tail -3)"
		i=$((i + 1))
		[ $i -gt 1200 ] && fail "server not ready within 120 s"
		sleep 0.1
	done
	URL="http://$(cat "$D/nextgen.addr")"
}
stop() { kill -TERM "$PID"; wait "$PID" || fail "server did not stop cleanly"; PID=""; }
nx() {
	local want=$1
	shift
	OUT=$(NEXTGEN_TOKEN=$TOKEN_owner "$BIN" "$@" --dir "$D" 2>&1)
	CODE=$?
	[ "$want" = any ] || [ "$CODE" = "$want" ] || fail "nextgen $* exited $CODE, want $want: $OUT"
}
dq() { dig +short +norecurse -p "$TESTBED_DNS_PORT" @"$TESTBED_DNS" "$1" A; }
rss() { awk '/^VmRSS|^VmHWM/ {printf "%s %d MiB  ", $1, $2 / 1024}' "/proc/$PID/status"; }
# passes WHO FROM: the pass lines of controller WHO in the server's log from line FROM on.
passes() { tail -n +"$2" "$D.out" | grep "controller:$1: a pass took"; }
stats() { awk '{for (i = 1; i <= NF; i++) if ($i == "took") {v = $(i + 1); n++; s += v; if (v > m) m = v}} END {printf "%d passes, mean %.0f ms, longest %d ms", n, n ? s / n : 0, m}'; }

TOKEN_owner=$("$BIN" token add --file "$TOK" --person owner --role admin | tail -1)
TOKEN_node=$("$BIN" token add --file "$TOK" --node fake-t | tail -1)
mkdir -p "$D"
serve
NEXTGEN_TOKEN=$TOKEN_owner "$BIN" secret set tsig --tenant root --dir "$D" <"$TESTBED_TSIG_SECRET_FILE" >/dev/null || fail "secret set tsig"
printf '{"changes":[{"op":"put","kind":"gateway","name":"edge","fields":{"node":"fake-t","address":"192.0.2.10"}}]}' >"$WORK/gw.json"
nx 0 apply -f "$WORK/gw.json" --tenant root
t0=$(ms)
n=0
while [ $n -lt "$TENANTS" ]; do
	i=$n
	{
		printf '{"changes":['
		while [ $i -lt $((n + 1000)) ] && [ $i -lt "$TENANTS" ]; do
			[ $i -gt $n ] && printf ','
			printf '{"op":"put","kind":"tenant","name":"m%05d","fields":{"gateway":"edge"}}' $i
			i=$((i + 1))
		done
		printf ']}\n'
	} >"$WORK/many.json"
	nx 0 apply -f "$WORK/many.json" --tenant root
	n=$((n + 1000))
done
say "$TENANTS tenants applied in $(($(ms) - t0)) ms"
python3 -I - "$Z" "$AUTH" "$TESTBED_TSIG_NAME" "$TESTBED_ACME_DIRECTORY" "$TESTBED_API_ROOT" <<'EOF' >"$WORK/tb.json"
import json, sys
zone, server, key, directory, root = sys.argv[1:]
f = {"domain": zone, "dns": "rfc2136", "credential": "tsig", "dns_server": server, "dns_key_name": key, "records": "dns",
     "directory": directory, "directory_root": open(root).read()}
print(json.dumps({"changes": [{"op": "put", "kind": "domain", "name": "tb", "fields": f}]}))
EOF
nx 0 apply -f "$WORK/tb.json" --tenant root
i=0
until nx any decisions --from 1.0 --kind certificate --count && [ "$OUT" = 1 ]; do i=$((i + 1)); [ $i -gt 240 ] && fail "no certificate in 120 s"; sleep 0.5; done
mkdir -p "$WORK/fake"
NEXTGEN_TOKEN="$TOKEN_node" "$BIN" fake run --server "$URL" --node fake-t --dir "$WORK/fake" --script page=listen:8080 >>"$WORK/fake/log" 2>&1 &
FPID=$!
from=$(($(wc -l <"$D.out") + 1))
t0=$(ms)
r=0
while [ $r -lt "$ROUTES" ]; do
	printf '{"changes":[{"op":"put","kind":"workload","name":"page","fields":{"image":"docker.io/library/busybox:1.37","ports":[{"port":8080}]}},{"op":"put","kind":"route","name":"page","fields":{"host":"r%03d.%s","to":"page","port":8080,"who":"public"}}]}' $r "$Z" >"$WORK/r.json"
	nx 0 apply -f "$WORK/r.json" --tenant "m$(printf %05d $r)"
	r=$((r + 1))
done
t1=$(ms)
last=r$(printf %03d $((ROUTES - 1))).$Z
i=0
until [ "$(dq "$last")" = 192.0.2.10 ]; do i=$((i + 1)); [ $i -gt 1200 ] && fail "$last not answered in 600 s"; sleep 0.5; done
t2=$(ms)
nx 0 decisions --from 1.0 --kind dns_record --count
say "$ROUTES workloads and routes applied in $((t1 - t0)) ms ($(((t1 - t0) / ROUTES)) ms an apply, with $TENANTS tenants); every record answered $((t2 - t1)) ms after the last apply; $OUT dns_record decisions"
say "  records passes while writing: $(passes records "$from" | stats)"
say "  certificates passes while writing: $(passes certificates "$from" | stats)"
say "  memory with the fake node serving: $(rss)"
stop
kill -TERM "$FPID"; wait "$FPID" 2>/dev/null; FPID=""
say "store: $(du -sh "$D" | cut -f1) ($(du -sh "$D"/* 2>/dev/null | sort -h | tail -3 | awk '{printf "%s %s; ", $2, $1}' | sed "s|$D/||g"))"
from=$(($(wc -l <"$D.out") + 1))
t0=$(ms)
serve
say "restart: serving in $(($(ms) - t0)) ms"
i=0
until passes records "$from" | grep -q 'sent [1-9]'; do i=$((i + 1)); [ $i -gt 240 ] && fail "no checking pass of the records in 120 s"; sleep 0.5; done
sleep 10
say "  the first records pass after a start checks every kept record: $(passes records "$from" | grep 'sent [1-9]' | head -1 | sed 's/.*a pass/a pass/')"
say "  records passes since the start: $(passes records "$from" | stats)"
say "  idle records passes since the start (no DNS query): $(passes records "$from" | grep 'sent 0 ' | stats)"
say "  certificates passes since the start: $(passes certificates "$from" | stats)"
say "  memory, 10 s after that pass: $(rss)"
grep -q 'budget' "$D.err" "$D.out" && say "  a read passed its budget: $(grep budget "$D.err" "$D.out" | head -2)"
stop
say "PASS"
rm -rf "$WORK"
