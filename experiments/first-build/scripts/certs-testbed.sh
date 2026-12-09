#!/usr/bin/env bash
# certs-testbed.sh: slices 5 and 6 against the test bed (plans/home-trial.md, "Build log:
# slice 6"). A domain is declared on the test bed's zone; its DNS self-check passes; the test
# authority issues the wildcard; a restart orders nothing; a fake node with a route under the
# domain receives the certificate; a wrong TSIG secret fails at set-up in seconds with R0401;
# and neither key, nor the TSIG secret, appears in the store, the kept log or any output.
#
# It needs the test bed up, and its variables in the environment:
#   TESTBED_NO_VG=1 scripts/home-trial/testbed.sh up > tb.env   # as root, on Linux
#   set -a; . ./tb.env; set +a; NEXTGEN=bin/nextgen scripts/certs-testbed.sh
set -uo pipefail

cd "$(dirname "$0")/.."
BIN=${NEXTGEN:-bin/nextgen}
for v in TESTBED_ACME_DIRECTORY TESTBED_API_ROOT TESTBED_ISSUING_ROOT TESTBED_ZONE TESTBED_DNS TESTBED_DNS_PORT TESTBED_TSIG_NAME TESTBED_TSIG_SECRET_FILE; do
	[ -n "${!v:-}" ] || { echo "certs-testbed: $v is not set; bring the test bed up and load its variables" >&2; exit 1; }
done
WORK=$(mktemp -d "${TMPDIR:-/tmp}/certs-testbed.XXXXXX")
TOK=$WORK/tokens
D=$WORK/main
D2=$WORK/wrong
AUTH="$TESTBED_DNS:$TESTBED_DNS_PORT"
PID=""
FPID=""
STEP=""

say() { printf '%s\n' "$*"; }
step() { STEP=$1; say ""; say "== $1"; }
fail() {
	say "FAIL in step \"$STEP\": $*" >&2
	say "work directory kept: $WORK" >&2
	kill -TERM $$ 2>/dev/null
	exit 1
}
trap 'exit 1' TERM
cleanup() { for p in $FPID $PID; do kill -9 "$p" 2>/dev/null; done; wait 2>/dev/null; }
trap cleanup EXIT

# serve DIR: start a server on DIR with its key in the work directory.
serve() {
	local dir=$1 i=0
	mkdir -p "$dir"
	rm -f "$dir/nextgen.addr"
	"$BIN" server --dir "$dir" --tokens "$TOK" --secret-key "$dir.secrets.key" --dns-authority "$AUTH" >>"$dir.out" 2>>"$dir.err" &
	PID=$!
	while [ ! -f "$dir/nextgen.addr" ]; do
		kill -0 "$PID" 2>/dev/null || fail "server exited while starting: $(tail -3 "$dir.err")"
		i=$((i + 1))
		[ $i -gt 300 ] && fail "server not ready within 30 s"
		sleep 0.1
	done
	DIR=$dir
}
stop() { kill -TERM "$PID"; wait "$PID" || fail "server did not stop cleanly"; PID=""; }
OUT=""
CODE=0
nx() {
	local want=$1
	shift
	OUT=$(NEXTGEN_TOKEN=$TOKEN_owner "$BIN" "$@" --dir "$DIR" 2>&1)
	CODE=$?
	[ "$want" = any ] || [ "$CODE" = "$want" ] || fail "nextgen $* exited $CODE, want $want: $OUT"
}
need() { case $OUT in *"$1"*) ;; *) fail "${2:-output} lacks \"$1\": $OUT" ;; esac; }
# waitfor SECS PATTERN ARGS...: run the client command until its output matches PATTERN.
waitfor() {
	local secs=$1 pat=$2 i=0
	shift 2
	while :; do
		nx any "$@"
		[ "$CODE" = 0 ] && say "$OUT" | grep -Eq "$pat" && return 0
		i=$((i + 1))
		[ $i -gt $((secs * 2)) ] && fail "after $secs s, nextgen $* shows no /$pat/: $OUT"
		sleep 0.5
	done
}
# domain NAME SECRET: the test bed's zone as a domain, with the test authority.
domain() {
	python3 -I - "$1" "$2" "$TESTBED_ZONE" "$AUTH" "$TESTBED_TSIG_NAME" "$TESTBED_ACME_DIRECTORY" "$TESTBED_API_ROOT" <<'EOF' >"$WORK/$1.json"
import json, sys
name, secret, zone, server, key, directory, root = sys.argv[1:]
f = {"domain": zone, "dns": "rfc2136", "credential": secret, "dns_server": server, "dns_key_name": key,
     "directory": directory, "directory_root": open(root).read()}
print(json.dumps({"changes": [{"op": "put", "kind": "domain", "name": name, "fields": f}]}))
EOF
}

TOKEN_owner=$("$BIN" token add --file "$TOK" --person owner --role admin | tail -1)
TOKEN_node=$("$BIN" token add --file "$TOK" --node fake-t | tail -1)
[ -n "$TOKEN_owner" ] && [ -n "$TOKEN_node" ] || fail "token add printed no token"

step "1. A wrong TSIG secret fails at set-up, in seconds"
serve "$D2"
printf '%s' "bm90LXRoZS10ZXN0LWJlZC1rZXk=" | { OUT=$(NEXTGEN_TOKEN=$TOKEN_owner "$BIN" secret set tsig --tenant root --dir "$D2" 2>&1) || fail "secret set: $OUT"; }
domain tb tsig
t0=$(date +%s)
nx 0 apply -f "$WORK/tb.json" --tenant root
id=$(NEXTGEN_TOKEN=$TOKEN_owner "$BIN" get domain tb --tenant root --field id --dir "$D2")
waitfor 20 'R0401' decisions --from 1.0 --target "$id" --kind diagnosis
say "in $(($(date +%s) - t0)) s:"
say "$OUT" | grep R0401 | sed 's/^/    /'
say "$OUT" | grep -q 'bad authentication\|BADSIG\|BADKEY\|NOTAUTH' || fail "R0401 does not name the refused signature: $OUT"
stop

step "2. The domain declared: self-check, then the wildcard from the test authority"
serve "$D"
NEXTGEN_TOKEN=$TOKEN_owner "$BIN" secret set tsig --tenant root --dir "$D" <"$TESTBED_TSIG_SECRET_FILE" >/dev/null || fail "secret set tsig"
domain tb tsig
t0=$(date +%s)
nx 0 apply -f "$WORK/tb.json" --tenant root
waitfor 120 'certificate \*\.' decisions --from 1.0 --kind certificate
say "issued in $(($(date +%s) - t0)) s:"
say "$OUT" | grep 'certificate \*\.' | sed 's/^/    /'
for f in names issuer not_after renew_at renew_by key_secret key_version; do
	nx 0 get certificate tb --tenant root --field "$f"
	say "    $f: $OUT"
done
nx 0 get certificate tb --tenant root --field chain
printf '%b\n' "$OUT" >"$WORK/chain.pem"
openssl x509 -in "$WORK/chain.pem" -noout -subject -issuer -enddate -ext subjectAltName 2>&1 | sed 's/^/    openssl: /' | grep -v '^    openssl: *$'
openssl verify -CAfile "$TESTBED_ISSUING_ROOT" -untrusted "$WORK/chain.pem" "$WORK/chain.pem" >/dev/null 2>&1 || fail "the chain does not verify to the test authority's issuing root"
say "    the chain verifies to the test authority's issuing root"
grep -q 'self-check through rfc2136 passed' "$D.out" || fail "no self-check line in the server's log"
nx 0 decisions --from 1.0 --kind certificate --count
[ "$OUT" = 1 ] || fail "$OUT certificate decisions, want 1"

step "3. A fake node with a route under the domain receives the certificate, never shown its key"
URL="http://$(cat "$D/nextgen.addr")"
printf '{"changes":[{"op":"put","kind":"gateway","name":"edge","fields":{"node":"fake-t","address":"192.0.2.10"}},{"op":"put","kind":"tenant","name":"t1","fields":{"description":"certs-testbed","gateway":"edge"}}]}' >"$WORK/edge.json"
nx 0 apply -f "$WORK/edge.json" --tenant root
printf '{"changes":[{"op":"put","kind":"workload","name":"page","fields":{"image":"docker.io/library/busybox:1.37","ports":[{"port":8080}]}},{"op":"put","kind":"route","name":"page","fields":{"host":"page.%s","to":"page","port":8080,"who":"public"}}]}' "$TESTBED_ZONE" >"$WORK/page.json"
nx 0 apply -f "$WORK/page.json" --tenant t1
mkdir -p "$WORK/fake"
"$BIN" fake run --server "$URL" --node fake-t --token "$TOKEN_node" --dir "$WORK/fake" --script page=listen:8080 >>"$WORK/fake/log" 2>&1 &
FPID=$!
i=0
until grep -q "^certificate $TESTBED_ZONE: \*\.$TESTBED_ZONE, not after .*, its key held" "$WORK/fake/log"; do
	i=$((i + 1))
	[ $i -gt 300 ] && fail "the fake node did not receive the certificate: $(cat "$WORK/fake/log")"
	sleep 0.1
done
grep -E '^(gateway|  route|    served|certificate)' "$WORK/fake/log" | tail -4 | sed 's/^/    /'
kill -TERM "$FPID"; wait "$FPID" 2>/dev/null; FPID=""

step "4. A restart orders nothing"
stop
serve "$D"
sleep 10
nx 0 decisions --from 1.0 --kind certificate --count
[ "$OUT" = 1 ] || fail "$OUT certificate decisions after a restart, want 1"
n=$(grep -c 'self-check through rfc2136 passed' "$D.out")
[ "$n" = 1 ] || fail "the self-check ran $n times across the restart, want 1"
say "after 10 s: 1 certificate decision, the self-check and the order not repeated"
nx 0 snapshot
stop

step "5. Neither key nor the TSIG secret is in the store, the kept log or any output"
"$BIN" log read --dir "$D" --from 1 >"$WORK/logread.txt" 2>&1 || fail "log read"
"$BIN" log read --dir "$D2" --from 1 >>"$WORK/logread.txt" 2>&1 || fail "log read"
tsig=$(tr -d '\n' <"$TESTBED_TSIG_SECRET_FILE")
# fake/key is the fake node's own identity key (stage 4), which it makes itself.
hits=$(grep -rlF -e "PRIVATE KEY" -e "$tsig" "$WORK" 2>/dev/null | grep -vx "$WORK/fake/key")
[ -z "$hits" ] || fail "a key or the TSIG secret is in: $hits"
say "no \"PRIVATE KEY\" and no TSIG secret in any file under the work directory (both stores, their kept logs and snapshots, log read, the servers' and the fake node's logs), except the fake node's own identity key"
say ""
say "PASS"
rm -rf "$WORK"
