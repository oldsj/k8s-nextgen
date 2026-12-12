#!/usr/bin/env bash
# certs-testbed.sh: slices 5 and 6 against the test bed (plans/home-trial.md, "Build log:
# slice 6"). A domain is declared on the test bed's zone; its DNS self-check passes; the test
# authority issues the wildcard; a restart orders nothing; a fake node with a route under the
# domain receives the certificate; a wrong TSIG secret fails at set-up in seconds with R0401;
# a domain whose routes would wait for an unissued certificate is not deleted; a wrong zone is
# self-checked at once, and at expiry a route moves to a valid outer certificate; and neither
# key, nor the TSIG secret, appears in the store, the kept log or any output.
#
# It needs the test bed up, and its variables in the environment:
#   TESTBED_NO_VG=1 scripts/home-trial/testbed.sh up > tb.env   # as root, on Linux
#   set -a; . ./tb.env; set +a; NEXTGEN=bin/nextgen scripts/certs-testbed.sh
set -uo pipefail

cd "$(dirname "$0")/.."
BIN=${NEXTGEN:-bin/nextgen}
for v in TESTBED_ACME_DIRECTORY TESTBED_API_ROOT TESTBED_ISSUING_ROOT TESTBED_PARENT_ZONE TESTBED_ZONE TESTBED_DNS TESTBED_DNS_PORT TESTBED_TSIG_NAME TESTBED_TSIG_SECRET_FILE; do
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
cleanup() { for p in $FPID $PID ${P2PID:-}; do kill -9 "$p" 2>/dev/null; done; wait 2>/dev/null; }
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
# domain NAME SECRET [DOMAIN ZONE [DIRECTORY]]: a domain on the test bed, with the test
# authority: the bed's zone as its own domain, or DOMAIN below the apex of ZONE.
domain() {
	python3 -I - "$1" "$2" "${3:-$TESTBED_ZONE}" "${4:-}" "$AUTH" "$TESTBED_TSIG_NAME" "${5:-$TESTBED_ACME_DIRECTORY}" "$TESTBED_API_ROOT" <<'EOF' >"$WORK/$1.json"
import json, sys
name, secret, domain, zone, server, key, directory, root = sys.argv[1:]
f = {"domain": domain, "dns": "rfc2136", "credential": secret, "dns_server": server, "dns_key_name": key,
     "directory": directory, "directory_root": open(root).read()}
if zone:
    f["zone"] = zone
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

step "2b. A domain below its zone's apex: sub.$TESTBED_PARENT_ZONE in zone $TESTBED_PARENT_ZONE"
SUB=sub.$TESTBED_PARENT_ZONE
"$BIN" debug dns-txt set "_acme-challenge.$SUB" --zone "$TESTBED_PARENT_ZONE" --domain "$SUB" --value probe --method rfc2136 \
	--server "$AUTH" --key-name "$TESTBED_TSIG_NAME" --secret-file "$TESTBED_TSIG_SECRET_FILE" --authority "$AUTH" --wait 10s | sed 's/^/    /' || fail "debug dns-txt set below the apex"
dig +short -p "$TESTBED_DNS_PORT" @"$TESTBED_DNS" "_acme-challenge.$SUB" TXT | grep -q probe || fail "the record is not in zone $TESTBED_PARENT_ZONE"
"$BIN" debug dns-txt clear "_acme-challenge.$SUB" --zone "$TESTBED_PARENT_ZONE" --domain "$SUB" --value probe --method rfc2136 \
	--server "$AUTH" --key-name "$TESTBED_TSIG_NAME" --secret-file "$TESTBED_TSIG_SECRET_FILE" --authority "$AUTH" --wait 10s | sed 's/^/    /' || fail "debug dns-txt clear below the apex"
"$BIN" debug dns-txt set "_acme-challenge.other.$TESTBED_PARENT_ZONE" --zone "$TESTBED_PARENT_ZONE" --domain "$SUB" --value x --method rfc2136 \
	--server "$AUTH" --key-name "$TESTBED_TSIG_NAME" --secret-file "$TESTBED_TSIG_SECRET_FILE" --authority "$AUTH" >/dev/null 2>&1 && fail "a name outside the domain was written"
say "    a name in the zone but outside the domain is refused"
domain sub tsig "$SUB" "$TESTBED_PARENT_ZONE"
t0=$(date +%s)
nx 0 apply -f "$WORK/sub.json" --tenant root
waitfor 120 "certificate \\*\\.$SUB" decisions --from 1.0 --kind certificate
say "issued in $(($(date +%s) - t0)) s:"
say "$OUT" | grep "certificate \*\.$SUB" | sed 's/^/    /'
nx 0 get certificate sub --tenant root --field names
need "\"*.$SUB\"" "the subdomain's certificate"
nx 0 decisions --from 1.0 --kind certificate --count
[ "$OUT" = 2 ] || fail "$OUT certificate decisions, want 2"

step "3. A fake node with a route under the domain receives the certificate, never shown its key"
URL="http://$(cat "$D/nextgen.addr")"
printf '{"changes":[{"op":"put","kind":"gateway","name":"edge","fields":{"node":"fake-t","address":"192.0.2.10"}},{"op":"put","kind":"tenant","name":"t1","fields":{"description":"certs-testbed","gateway":"edge"}}]}' >"$WORK/edge.json"
nx 0 apply -f "$WORK/edge.json" --tenant root
printf '{"changes":[{"op":"put","kind":"workload","name":"page","fields":{"image":"docker.io/library/busybox:1.37","ports":[{"port":8080}]}},{"op":"put","kind":"route","name":"page","fields":{"host":"page.%s","to":"page","port":8080,"who":"public"}}]}' "$TESTBED_ZONE" >"$WORK/page.json"
nx 0 apply -f "$WORK/page.json" --tenant t1
mkdir -p "$WORK/fake"
NEXTGEN_TOKEN="$TOKEN_node" "$BIN" fake run --server "$URL" --node fake-t --dir "$WORK/fake" --script page=listen:8080 >>"$WORK/fake/log" 2>&1 &
FPID=$!
i=0
until grep -q "^certificate $TESTBED_ZONE: \*\.$TESTBED_ZONE,$TESTBED_ZONE, not after .*, its key held" "$WORK/fake/log"; do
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
[ "$OUT" = 2 ] || fail "$OUT certificate decisions after a restart, want 2"
n=$(grep -c 'self-check through rfc2136 passed' "$D.out")
[ "$n" = 2 ] || fail "the self-check ran $n times across the restart, want 2 (one per domain)"
say "after 10 s: 2 certificate decisions, the self-checks and the orders not repeated"
nx 0 snapshot

step "4b. Deleting the domain below the apex: renewal stops, its certificate ends, the key stays"
printf '{"changes":[{"op":"delete","kind":"domain","name":"sub"}]}' >"$WORK/delsub.json"
nx 0 plan -f "$WORK/delsub.json" --tenant root
need "its certificate ends: the controller drops its chain" "the domain delete's plan"
need "left behind: the certificate key's secret tls-sub" "the domain delete's plan"
say "$OUT" | grep -E 'renewal|certificate ends|left behind' | sed 's/^/    /'
nx 0 delete domain sub --tenant root
waitfor 15 '^\[\]$' get certificate sub --tenant root --field names
nx 0 get certificate sub --tenant root --field chain
[ -z "$OUT" ] || fail "the deleted domain's certificate still holds its chain"
nx 0 get certificate sub --tenant root --field serial
say "deleted; its certificate ends: no names, no chain, serial $OUT kept on record"

# fakeup: the fake node again, serving page, for the steps below.
fakeup() {
	NEXTGEN_TOKEN="$TOKEN_node" "$BIN" fake run --server "http://$(cat "$D/nextgen.addr")" --node fake-t --dir "$WORK/fake" --script page=listen:8080 >>"$WORK/fake/log" 2>&1 &
	FPID=$!
}
# fakewait SECS PATTERN: wait until the fake node's log, from line FROM on, matches PATTERN.
fakewait() {
	local i=0
	until tail -n +"$FROM" "$WORK/fake/log" | grep -Eq "$2"; do
		i=$((i + 1))
		[ $i -gt $(($1 * 2)) ] && fail "after $1 s the fake node shows no /$2/: $(tail -n +"$FROM" "$WORK/fake/log" | tail -20)"
		sleep 0.5
	done
}
notafter() { tail -n +"$FROM" "$WORK/fake/log" | grep "^certificate $1:" | tail -1 | sed 's/.*not after \([^,]*\),.*/\1/'; }

step "4c. A domain below its zone's apex declared without its zone: the zone is named, not the credential"
domain nozone tsig "nz.$TESTBED_PARENT_ZONE"
nx 0 apply -f "$WORK/nozone.json" --tenant root
id=$(NEXTGEN_TOKEN=$TOKEN_owner "$BIN" get domain nozone --tenant root --field id --dir "$D")
waitfor 20 'R0401' decisions --from 1.0 --target "$id" --kind diagnosis
need "nz.$TESTBED_PARENT_ZONE is not a zone: it is inside zone $TESTBED_PARENT_ZONE" "R0401 of a domain without its zone"
need "the credential is not known to be at fault" "R0401 of a domain without its zone"
say "$OUT" | grep R0401 | cut -c1-300 | sed 's/^/    /'
nx 0 delete domain nozone --tenant root
n0=$(grep -c 'domain nozone:.*next attempt' "$D.out")
sleep 4
[ "$(grep -c 'domain nozone:.*next attempt' "$D.out")" = "$n0" ] || fail "the deleted domain is still tried"
say "deleted: its retries end"

step "4d. A domain declared at a served route's host: the route keeps its certificate until the new one exists"
FROM=$(($(wc -l <"$WORK/fake/log") + 1))
fakeup
fakewait 30 "served with the certificate of $TESTBED_ZONE"
domain pg tsig "page.$TESTBED_ZONE" "$TESTBED_ZONE"
nx 0 plan -f "$WORK/pg.json" --tenant root
need "route root/t1/page (page.$TESTBED_ZONE) moves to this domain's certificate once it is issued; until then it keeps $TESTBED_ZONE's" "the domain's plan"
say "$OUT" | grep 'moves to' | sed 's/^/    /'
FROM=$(($(wc -l <"$WORK/fake/log") + 1))
nx 0 apply -f "$WORK/pg.json" --tenant root
fakewait 120 "served with the certificate of page.$TESTBED_ZONE"
fakewait 5 "^certificate page.$TESTBED_ZONE: \*\.page.$TESTBED_ZONE,page.$TESTBED_ZONE, not after .*, its key held"
# Every assignment the fake node held since the apply kept the route, with a certificate.
tail -n +"$FROM" "$WORK/fake/log" | awk '/^  route page / { r = 1; next } r && !/^    served with/ { bad = 1 } { r = 0 } END { exit bad }' ||
	fail "the route was held without a certificate: $(tail -n +"$FROM" "$WORK/fake/log")"
tail -n +"$FROM" "$WORK/fake/log" | grep -q '^gateway edge .* 0 routes' && fail "the route left the gateway"
tail -n +"$FROM" "$WORK/fake/log" | grep -E '^(  route|    served|certificate)' | tail -3 | sed 's/^/    /'
nx 0 delete domain pg --tenant root
kill -TERM "$FPID"; wait "$FPID" 2>/dev/null; FPID=""

# servedby ROUTE: the domain whose certificate the fake node last showed for ROUTE, from FROM.
servedby() { tail -n +"$FROM" "$WORK/fake/log" | awk -v r="$1" '$1 == "route" && $2 == r { want = 1; d = "none"; next } want && /^    served with the certificate of / { d = $NF; next } want { want = 0; last = d } END { if (want) last = d; print last }'; }

step "4f. A domain whose routes would wait for another domain's certificate is not deleted"
printf '{"changes":[{"op":"put","kind":"route","name":"deep","fields":{"host":"deep.%s","to":"page","port":8080,"who":"public"}}]}' "$TESTBED_ZONE" >"$WORK/deep-route.json"
nx 0 apply -f "$WORK/deep-route.json" --tenant t1
FROM=$(($(wc -l <"$WORK/fake/log") + 1))
fakeup
fakewait 30 "served with the certificate of $TESTBED_ZONE"
[ "$(servedby t1/deep)" = "$TESTBED_ZONE" ] || fail "route deep is served by $(servedby t1/deep), want $TESTBED_ZONE"
# One changeset that declares the inner domain and deletes the outer one.
domain deep tsig "deep.$TESTBED_ZONE" "$TESTBED_ZONE"
python3 -I - "$WORK/deep.json" >"$WORK/swap.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
d["changes"].append({"op": "delete", "kind": "domain", "name": "tb"})
print(json.dumps(d))
PY
nx 2 plan -f "$WORK/swap.json" --tenant root
need "R0409" "the plan of a changeset that declares the inner domain and deletes the outer"
need "root/t1/deep (deep.$TESTBED_ZONE) would move to domain deep.$TESTBED_ZONE's certificate, which is not issued" "R0409"
say "$OUT" | grep -A1 R0409 | sed 's/^/    /'
# The inner domain declared without its zone: its self-check never passes. Then the delete.
domain deep tsig "deep.$TESTBED_ZONE"
nx 0 apply -f "$WORK/deep.json" --tenant root
sleep 3
nx 2 delete domain tb --tenant root
need "R0409" "delete domain tb while deep's certificate is not issued"
say "    delete domain tb: $(say "$OUT" | grep R0409 | head -1)"
nx 0 get domain tb --tenant root --field domain
[ "$(servedby t1/deep)" = "$TESTBED_ZONE" ] || fail "route deep is served by $(servedby t1/deep) after the refused delete"
say "route deep is still served with $TESTBED_ZONE's certificate"
nx 0 delete domain deep --tenant root
nx 0 delete route deep --tenant t1
kill -TERM "$FPID"; wait "$FPID" 2>/dev/null; FPID=""

step "4e. Renewal reaching its time: a second test authority issues certificates valid for 150 s"
TB=$(dirname "$(dirname "$TESTBED_ISSUING_ROOT")")
mkdir -p "$WORK/pebble2"
python3 -I - "$TB/pebble/config.json" >"$WORK/pebble2/config.json" <<'EOF'
import json, sys
c = json.load(open(sys.argv[1]))
p = c["pebble"]
p["listenAddress"], p["managementListenAddress"] = "127.0.0.1:14100", "127.0.0.1:15100"
p["httpPort"], p["tlsPort"] = 5012, 5011
p["profiles"] = {"default": {"description": "short", "validityPeriod": 150}}
print(json.dumps(c))
EOF
PEBBLE_VA_NOSLEEP=1 "$TB/bin/pebble" -config "$WORK/pebble2/config.json" -dnsserver "$TESTBED_DNS:$TESTBED_DNS_PORT" -strict=false >"$WORK/pebble2/log" 2>&1 &
P2PID=$!
sleep 2
kill -0 "$P2PID" || fail "the second authority did not start: $(tail -3 "$WORK/pebble2/log")"
domain short tsig "short.$TESTBED_ZONE" "$TESTBED_ZONE" "https://127.0.0.1:14100/dir"
nx 0 apply -f "$WORK/short.json" --tenant root
printf '{"changes":[{"op":"put","kind":"route","name":"short","fields":{"host":"short.%s","to":"page","port":8080,"who":"public"}}]}' "$TESTBED_ZONE" >"$WORK/short-route.json"
nx 0 apply -f "$WORK/short-route.json" --tenant t1
FROM=$(($(wc -l <"$WORK/fake/log") + 1))
fakeup
fakewait 120 "^certificate short.$TESTBED_ZONE: .*, not after .*, its key held"
first=$(notafter "short.$TESTBED_ZONE")
nx 0 get certificate short --tenant root --field renew_at
say "    the first certificate, for the route at the domain's own host: not after $first, renew at $OUT"
id=$(NEXTGEN_TOKEN=$TOKEN_owner "$BIN" get domain short --tenant root --field id --dir "$D")
waitfor 200 '^2$' decisions --from 1.0 --target "$id" --kind certificate --count
renewed=$(date -u +%s)
[ "$renewed" -lt "$(date -u -d "$first" +%s)" ] || fail "renewed only after the first certificate expired"
i=0
until [ "$(notafter "short.$TESTBED_ZONE")" != "$first" ]; do
	i=$((i + 1))
	[ $i -gt 40 ] && fail "the fake node did not receive the renewed certificate (still not after $first)"
	sleep 0.5
done
second=$(notafter "short.$TESTBED_ZONE")
nx 0 decisions --from 1.0 --target "$id" --kind certificate
say "$OUT" | cut -c1-220 | sed 's/^/    /'
grep -q 'P0203' "$D.out" && fail "a decision was refused with P0203: $(grep P0203 "$D.out" | head -2)"
say "renewed before the first expired; the fake node received the new certificate (not after $second)"

step "4g. A wrong zone is self-checked at once; at expiry the route is served with the outer domain's valid certificate"
domain short tsig "short.$TESTBED_ZONE" "$TESTBED_PARENT_ZONE" "https://127.0.0.1:14100/dir"
nx 0 plan -f "$WORK/short.json" --tenant root
need "the DNS set-up changes (zone): the controller self-checks it at once after the change, and a failure opens R0401 on the domain" "the zone change's plan"
say "$OUT" | grep 'DNS set-up changes' | sed 's/^/    /'
t0=$(date +%s)
nx 0 apply -f "$WORK/short.json" --tenant root
waitfor 30 'R0401' decisions --from 1.0 --target "$id" --kind diagnosis
say "    R0401 opened $(($(date +%s) - t0)) s after the change: $(say "$OUT" | grep R0401 | tail -1 | cut -c1-200)"
[ "$(servedby t1/short)" = "short.$TESTBED_ZONE" ] || fail "before expiry route short is served by $(servedby t1/short)"
left=$(($(date -u -d "$second" +%s) - $(date -u +%s)))
say "    waiting $left s for the inner certificate to expire"
FROM=$(($(wc -l <"$WORK/fake/log") + 1))
i=0
until [ "$(servedby t1/short)" = "$TESTBED_ZONE" ]; do
	i=$((i + 1))
	[ $i -gt $(((left + 30) * 2)) ] && fail "after the inner certificate expired, route short is served by $(servedby t1/short), want $TESTBED_ZONE"
	sleep 0.5
done
[ "$(date -u +%s)" -ge "$(date -u -d "$second" +%s)" ] || fail "route short moved to the outer certificate before the inner one expired"
say "at expiry route short moved to $TESTBED_ZONE's certificate, which is valid and names it"
kill -TERM "$FPID"; wait "$FPID" 2>/dev/null; FPID=""
nx 0 delete route short --tenant t1
nx 0 delete domain short --tenant root
kill "$P2PID"; wait "$P2PID" 2>/dev/null
stop

step "4h. The records half: a route's DNS record comes unasked, goes with the route, and a record the cluster did not write is left alone"
serve "$D"
digA() { dig +short +norecurse -p "$TESTBED_DNS_PORT" @"$TESTBED_DNS" "$1" A; }
# untilA SECS NAME VALUE: wait until the test bed answers NAME's A record with VALUE ("" for none).
untilA() {
	local i=0
	until [ "$(digA "$2")" = "$3" ]; do
		i=$((i + 1))
		[ $i -gt $(($1 * 2)) ] && fail "after $1 s, $2 A is \"$(digA "$2")\", want \"$3\""
		sleep 0.5
	done
}
nsup() { printf 'server %s %s\nzone %s\n%s\nsend\n' "$TESTBED_DNS" "$TESTBED_DNS_PORT" "$TESTBED_ZONE" "$1" |
	nsupdate -k "$TESTBED_TSIG_FILE" || fail "nsupdate $1"; }
[ -z "$(digA "page.$TESTBED_ZONE")" ] || fail "page.$TESTBED_ZONE already has an A record before the records half"
python3 -I - "$WORK/tb.json" >"$WORK/tbrec.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
d["changes"][0]["fields"]["records"] = "dns"
print(json.dumps(d))
PY
nx 0 plan -f "$WORK/tbrec.json" --tenant root
need "records: dns through rfc2136: controller:records keeps one A or AAAA record, TTL 300 s" "the records half's plan"
say "$OUT" | grep 'records: dns' | cut -c1-200 | sed 's/^/    /'
t0=$(date +%s)
nx 0 apply -f "$WORK/tbrec.json" --tenant root
untilA 30 "page.$TESTBED_ZONE" 192.0.2.10
grep -q "domain tb: the records half's DNS self-check through rfc2136 passed" "$D.out" || fail "no records self-check line in the server's log"
say "the half's self-check passed, and page.$TESTBED_ZONE A 192.0.2.10 (gateway edge's address) is answered $(($(date +%s) - t0)) s after the apply, with nothing set on the route"
nx 0 decisions --from 1.0 --kind dns_record
need "A page.$TESTBED_ZONE -> 192.0.2.10, TTL 300 s, in zone $TESTBED_ZONE, for route t1/page" "the record's decision"
say "$OUT" | grep 'page\.' | cut -c1-200 | sed 's/^/    /'
printf '{"changes":[{"op":"put","kind":"route","name":"fresh","fields":{"host":"fresh.%s","to":"page","port":8080,"who":"public"}}]}' "$TESTBED_ZONE" >"$WORK/fresh.json"
nx 0 plan -f "$WORK/fresh.json" --tenant t1
need "record: A fresh.$TESTBED_ZONE -> 192.0.2.10, TTL 300 s, written in zone $TESTBED_ZONE through rfc2136 by domain tb" "a new route's plan"
say "    a new route's plan: $(say "$OUT" | grep 'record:' | cut -c1-160)"
nsup "update add taken.$TESTBED_ZONE 300 A 198.51.100.7"
printf '{"changes":[{"op":"put","kind":"route","name":"taken","fields":{"host":"taken.%s","to":"page","port":8080,"who":"public"}}]}' "$TESTBED_ZONE" >"$WORK/taken.json"
nx 0 apply -f "$WORK/taken.json" --tenant t1
rid=$(NEXTGEN_TOKEN=$TOKEN_owner "$BIN" get route taken --tenant t1 --field id --dir "$D")
waitfor 30 'R0213' decisions --from 1.0 --target "$rid" --kind diagnosis
say "    $(say "$OUT" | grep R0213 | tail -1 | cut -c1-240)"
sleep 3
[ "$(digA "taken.$TESTBED_ZONE")" = 198.51.100.7 ] || fail "the foreign record was changed: $(digA "taken.$TESTBED_ZONE")"
say "a name that already held another record is left alone (198.51.100.7), and R0213 opens on the route"
printf '{"changes":[{"op":"delete","kind":"route","name":"page"}]}' >"$WORK/delpage.json"
nx 0 plan -f "$WORK/delpage.json" --tenant t1
need "record removed: A page.$TESTBED_ZONE -> 192.0.2.10, at the DNS host, by domain tb's records half" "the route delete's plan"
say "    the delete's plan: $(say "$OUT" | grep 'record removed' | cut -c1-160)"
t0=$(date +%s)
nx 0 delete route page --tenant t1
untilA 30 "page.$TESTBED_ZONE" ""
say "the route deleted: its record is gone from the zone's server $(($(date +%s) - t0)) s later"
nx 0 delete route taken --tenant t1
waitfor 30 'R0213 ends' decisions --from 1.0 --kind diagnosis
[ "$(digA "taken.$TESTBED_ZONE")" = 198.51.100.7 ] || fail "the foreign record was removed with the route"
say "the route at the foreign name deleted: R0213 ends, and the foreign record stays"
nsup "update delete taken.$TESTBED_ZONE A"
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
