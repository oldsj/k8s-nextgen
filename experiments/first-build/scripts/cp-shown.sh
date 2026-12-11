#!/usr/bin/env bash
# cp-shown.sh: what the control plane had not shown after level 2 (plans/home-trial.md, "Build
# log: shown after level 2 (control plane)"). One server, the test bed's DNS and authority, and
# a fake node. Each step prints one line of result, or FAIL.
#
#   1  records: none on a live domain, and the records half removed: the plan lists what goes,
#      the records go, a foreign record stays
#   2  a gateway whose address changes: every record follows, and the name never answers nothing
#   3  AAAA for a gateway with an IPv6 address
#   4  the records self-check failing (a key that may write TXT but not A) and recovering
#   5  the certificates controller meeting a tls-* secret it did not make, and R0606 ending
#      once the sign-in key someone chose is destroyed
#   6  an agent's commands on the control plane's own secrets (after step 5, in its store)
#   7  ownership records (the third independent check, D1 to D5): an explicit record under a
#      wildcard, a name holding only MX or TXT, a name changed by hand, a store restored from
#      before its record, and a domain's apex
#   8  two control planes from one backup on one zone (the re-check at 887c4e1, N3): neither
#      removes the other's records; each lists them in R0411; a person's remove_records removes
#      one, and a wildcard companion (N4) does not stall the domain
#   9  a restored control plane holds its outward writes (N3 (b)): backed up and restored as
#      the drill does; while held a new route, a deleted route and a new domain reach neither
#      the zone nor the test authority; a node's token cannot lift the hold; a person's can,
#      and then the writes and the order happen with no restart
#
# It needs the test bed up (TESTBED_NO_VG=1 scripts/home-trial/testbed.sh up > tb.env, as root
# on Linux; a container will do), its variables in the environment, and root, because step 4
# changes the test bed's update policy for a minute and puts it back.
#   set -a; . ./tb.env; set +a; NEXTGEN=bin/nextgen scripts/cp-shown.sh [STEP...]
set -uo pipefail

cd "$(dirname "$0")/.."
BIN=${NEXTGEN:-bin/nextgen}
for v in TESTBED_ZONE TESTBED_DNS TESTBED_DNS_PORT TESTBED_TSIG_NAME TESTBED_TSIG_FILE TESTBED_TSIG_SECRET_FILE TESTBED_ACME_DIRECTORY TESTBED_API_ROOT; do
	[ -n "${!v:-}" ] || { echo "cp-shown: $v is not set; bring the test bed up and load its variables" >&2; exit 1; }
done
STEPS=${*:-1 2 3 4 5 6 7 8 9}
WORK=$(mktemp -d "${TMPDIR:-/tmp}/cp-shown.XXXXXX")
TOK=$WORK/tokens
AUTH="$TESTBED_DNS:$TESTBED_DNS_PORT"
TB=${TESTBED_DIR:-/var/tmp/ng-testbed}
Z=$TESTBED_ZONE
PID="" FPID="" STEP="" SERVER_ENV=""

say() { printf '%s\n' "$*"; }
step() { STEP=$1; say ""; say "== $1"; }
fail() {
	say "FAIL in step \"$STEP\": $*" >&2
	say "work directory kept: $WORK" >&2
	kill -TERM $$ 2>/dev/null
	exit 1
}
trap 'exit 1' TERM
policy() { sed -i "s/grant $TESTBED_TSIG_NAME zonesub [A-Z ]*;/grant $TESTBED_TSIG_NAME zonesub $1;/" "$TB/dns/named.conf" && pkill -HUP -x named; }
cleanup() {
	for p in $FPID $PID ${PPID5:-}; do kill -9 "$p" 2>/dev/null; done
	wait 2>/dev/null
	grep -q "zonesub TXT;" "$TB/dns/named.conf" 2>/dev/null && policy "TXT A AAAA MX"
}
trap cleanup EXIT

serve() {
	local dir=$1 i=0
	mkdir -p "$dir"
	rm -f "$dir/nextgen.addr"
	env $SERVER_ENV "$BIN" server --dir "$dir" --tokens "$TOK" --secret-key "$dir.secrets.key" --dns-authority "$AUTH" >>"$dir.out" 2>>"$dir.err" &
	PID=$!
	while [ ! -f "$dir/nextgen.addr" ]; do
		kill -0 "$PID" 2>/dev/null || fail "server exited while starting: $(tail -3 "$dir.err")"
		i=$((i + 1))
		[ $i -gt 300 ] && fail "server not ready within 30 s"
		sleep 0.1
	done
	DIR=$dir
	URL="http://$(cat "$dir/nextgen.addr")"
}
stop() { kill -TERM "$PID"; wait "$PID" || fail "server did not stop cleanly"; PID=""; }
OUT="" CODE=0
nx() {
	local want=$1
	shift
	OUT=$(NEXTGEN_TOKEN=$TOKEN_owner "$BIN" "$@" --dir "$DIR" 2>&1)
	CODE=$?
	[ "$want" = any ] || [ "$CODE" = "$want" ] || fail "nextgen $* exited $CODE, want $want: $OUT"
}
need() { case $OUT in *"$1"*) ;; *) fail "${2:-output} lacks \"$1\": $OUT" ;; esac; }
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
dq() { dig +short +norecurse -p "$TESTBED_DNS_PORT" @"$TESTBED_DNS" "$1" "${2:-A}" | sort | paste -sd, -; }
# until SECS NAME TYPE VALUE: wait until the test bed answers NAME TYPE with VALUE ("" for none).
until_dns() {
	local i=0
	until [ "$(dq "$2" "$3")" = "$4" ]; do
		i=$((i + 1))
		[ $i -gt $(($1 * 4)) ] && fail "after $1 s, $2 $3 is \"$(dq "$2" "$3")\", want \"$4\""
		sleep 0.25
	done
}
nsup() { printf 'server %s %s\nzone %s\n%s\nsend\n' "$TESTBED_DNS" "$TESTBED_DNS_PORT" "$Z" "$1" | nsupdate -k "$TESTBED_TSIG_FILE" || fail "nsupdate $1"; }
# domain RECORDS: the bed's zone as domain tb, certificates from the test authority, with the
# records half (RECORDS, or - for no records field).
domain() {
	python3 -I - "$1" "$Z" "$AUTH" "$TESTBED_TSIG_NAME" "$TESTBED_ACME_DIRECTORY" "$TESTBED_API_ROOT" <<'EOF' >"$WORK/tb.json"
import json, sys
records, zone, server, key, directory, root = sys.argv[1:]
f = {"domain": zone, "dns": "rfc2136", "credential": "tsig", "dns_server": server, "dns_key_name": key,
     "directory": directory, "directory_root": open(root).read()}
if records != "-":
    f["records"] = records
print(json.dumps({"changes": [{"op": "put", "kind": "domain", "name": "tb", "fields": f}]}))
EOF
}
gateway() { printf '{"changes":[{"op":"put","kind":"gateway","name":"edge","fields":{"node":"fake-t","address":"%s"}}]}' "$1" >"$WORK/gw.json"; nx 0 apply -f "$WORK/gw.json" --tenant root; }
tenant() {
	printf '{"changes":[{"op":"put","kind":"tenant","name":"t1","fields":{"description":"cp-shown","gateway":"edge"}}]}' >"$WORK/t1.json"
	nx 0 apply -f "$WORK/t1.json" --tenant root
	printf '{"changes":[{"op":"put","kind":"workload","name":"page","fields":{"image":"docker.io/library/busybox:1.37","ports":[{"port":8080}]}}]}' >"$WORK/page.json"
	nx 0 apply -f "$WORK/page.json" --tenant t1
}
route() { printf '{"changes":[{"op":"put","kind":"route","name":"%s","fields":{"host":"%s.%s","to":"page","port":8080,"who":"public"}}]}' "$1" "$1" "$Z" >"$WORK/r-$1.json"; nx 0 apply -f "$WORK/r-$1.json" --tenant t1; }

TOKEN_owner=$("$BIN" token add --file "$TOK" --person owner --role admin | tail -1)
TOKEN_node=$("$BIN" token add --file "$TOK" --node fake-t | tail -1)
[ -n "$TOKEN_owner" ] && [ -n "$TOKEN_node" ] || fail "token add printed no token"

# The set-up all record steps share: domain tb with records dns, gateway edge, tenant t1 and
# routes a and b, with their records answered; and a foreign record at other.ZONE.
setup() {
	serve "$WORK/main"
	NEXTGEN_TOKEN=$TOKEN_owner "$BIN" secret set tsig --tenant root --dir "$DIR" <"$TESTBED_TSIG_SECRET_FILE" >/dev/null || fail "secret set tsig"
	gateway 192.0.2.10
	tenant
	domain dns
	nx 0 apply -f "$WORK/tb.json" --tenant root
	route a
	route b
	nsup "update add other.$Z 300 A 198.51.100.7"
	until_dns 30 "a.$Z" A 192.0.2.10
	until_dns 30 "b.$Z" A 192.0.2.10
}

# fresh: each step starts with a new store, so the names an earlier step's store wrote would
# be foreign to it; they are cleared first.
fresh() { for n in a b c other nas wild mail note late gone one two three four nine late9 "*"; do nsup "update delete $n.$Z"; nsup "update delete _nextgen.$n.$Z"; done; nsup "update delete _nextgen.$Z"; nsup "update delete $Z A"; }

for s in $STEPS; do fresh; case $s in
1)
	step "1. records: none on a live domain, and the records half removed"
	setup
	domain none
	nx 0 plan -f "$WORK/tb.json" --tenant root
	need "a.$Z" "the plan for records: none"
	need "b.$Z" "the plan for records: none"
	say "$OUT" | grep -E "a\.$Z|b\.$Z|records" | cut -c1-200 | sed 's/^/    plan: /'
	t0=$(date +%s)
	nx 0 apply -f "$WORK/tb.json" --tenant root
	until_dns 30 "a.$Z" A ""
	until_dns 30 "b.$Z" A ""
	[ "$(dq "other.$Z")" = 198.51.100.7 ] || fail "the foreign record was touched: $(dq "other.$Z")"
	nx 0 decisions --from 1.0 --kind dns_record
	n=$(say "$OUT" | grep -c "records half is set to none")
	[ "$n" = 2 ] || fail "$n removals give the reason, want 2: $OUT"
	say "PASS records: none: both records gone in $(($(date +%s) - t0)) s, each removal a decision; the foreign record stays"
	domain dns
	nx 0 apply -f "$WORK/tb.json" --tenant root
	until_dns 30 "a.$Z" A 192.0.2.10
	domain -
	nx 0 plan -f "$WORK/tb.json" --tenant root
	need "a.$Z" "the plan for the half removed"
	say "$OUT" | grep -E "a\.$Z|b\.$Z" | cut -c1-200 | sed 's/^/    plan: /'
	t0=$(date +%s)
	nx 0 apply -f "$WORK/tb.json" --tenant root
	until_dns 30 "a.$Z" A ""
	until_dns 30 "b.$Z" A ""
	[ "$(dq "other.$Z")" = 198.51.100.7 ] || fail "the foreign record was touched"
	say "PASS the half removed (records no longer in the object): both records gone in $(($(date +%s) - t0)) s, written again before; the foreign record stays"
	stop
	;;
2)
	step "2. A gateway whose address changes"
	setup
	# Watch both names four times a second through the move.
	(while :; do printf '%s %s %s\n' "$(date +%s.%N)" "$(dq "a.$Z")" "$(dq "b.$Z")"; sleep 0.25; done) >"$WORK/watch" &
	WPID=$!
	t0=$(date +%s)
	gateway 192.0.2.20
	until_dns 30 "a.$Z" A 192.0.2.20
	until_dns 30 "b.$Z" A 192.0.2.20
	sleep 1
	kill "$WPID"; wait "$WPID" 2>/dev/null
	empty=$(awk 'NF < 3' "$WORK/watch" | wc -l | tr -d ' ')
	both=$(grep -c '192.0.2.10,192.0.2.20' "$WORK/watch")
	total=$(wc -l <"$WORK/watch" | tr -d ' ')
	[ "$empty" = 0 ] || fail "a name answered nothing in $empty of $total samples: $(awk 'NF < 3' "$WORK/watch" | head -3)"
	nx 0 decisions --from 1.0 --kind dns_record
	need "now points at 192.0.2.20, not 192.0.2.10" "the move's decision"
	say "PASS both records follow the gateway to 192.0.2.20 in $(($(date +%s) - t0)) s; of $total samples of the two names, none empty, $both with both values"
	stop
	;;
3)
	step "3. AAAA for a gateway with an IPv6 address"
	setup
	gateway 2001:db8::10
	until_dns 30 "a.$Z" AAAA 2001:db8::10
	until_dns 30 "a.$Z" A ""
	until_dns 30 "b.$Z" AAAA 2001:db8::10
	nx 0 decisions --from 1.0 --kind dns_record
	need "AAAA a.$Z now points at 2001:db8::10, not 192.0.2.10" "the move to IPv6"
	route c
	until_dns 30 "c.$Z" AAAA 2001:db8::10
	nx 0 decisions --from 1.0 --kind dns_record
	need "AAAA c.$Z -> 2001:db8::10, TTL 300 s" "a new route's AAAA"
	say "PASS an IPv6 gateway: the A records become AAAA 2001:db8::10 and a new route gets AAAA; no A is left"
	stop
	;;
4)
	step "4. The records self-check failing, with a key that may write TXT but not A, and recovering"
	policy "TXT"
	serve "$WORK/four"
	NEXTGEN_TOKEN=$TOKEN_owner "$BIN" secret set tsig --tenant root --dir "$DIR" <"$TESTBED_TSIG_SECRET_FILE" >/dev/null || fail "secret set tsig"
	gateway 192.0.2.10
	tenant
	domain dns
	nx 0 apply -f "$WORK/tb.json" --tenant root
	route a
	id=$(NEXTGEN_TOKEN=$TOKEN_owner "$BIN" get domain tb --tenant root --field id --dir "$DIR")
	t0=$(date +%s)
	waitfor 30 'R0410' decisions --from 1.0 --target "$id" --kind diagnosis
	say "$OUT" | grep R0410 | tail -1 | cut -c1-300 | sed 's/^/    /'
	[ -z "$(dq "a.$Z")" ] || fail "a record was written while the self-check fails"
	say "PASS R0410 opens $(($(date +%s) - t0)) s after the apply, and nothing is written"
	policy "TXT A AAAA MX"
	t0=$(date +%s)
	until_dns 150 "a.$Z" A 192.0.2.10
	waitfor 10 'R0410 ends' decisions --from 1.0 --target "$id" --kind diagnosis
	say "PASS the key given A and AAAA: R0410 ends and a.$Z is written $(($(date +%s) - t0)) s later, at the next attempt after the backoff, with nothing changed in the store"
	stop
	;;
5)
	step "5. A tls-* secret the certificates controller did not make; R0606 ending"
	# A store from before the reserved names may hold a person's tls-tb: the hook lets plan
	# accept one, as scripts/sign-in-cp.sh does for sign-in-key, and the server then runs
	# without it.
	SERVER_ENV="NEXTGEN_TEST_HOOKS=1 NEXTGEN_TEST_SKIP_OWN_SECRET_CHECK=1"
	serve "$WORK/five"
	head -c 32 /dev/urandom | base64 >"$WORK/chosen"
	nx 0 secret set tls-tb --tenant root <"$WORK/chosen"
	nx 0 secret set sign-in-key --tenant root <"$WORK/chosen"
	stop
	SERVER_ENV="NEXTGEN_TEST_HOOKS=1 NEXTGEN_SIGNIN_REFRESH=3s NEXTGEN_SIGNIN_ALLOW_LOOPBACK=1"
	serve "$WORK/five"
	NEXTGEN_TOKEN=$TOKEN_owner "$BIN" secret set tsig --tenant root --dir "$DIR" <"$TESTBED_TSIG_SECRET_FILE" >/dev/null || fail "secret set tsig"
	domain -
	nx 0 apply -f "$WORK/tb.json" --tenant root
	id=$(NEXTGEN_TOKEN=$TOKEN_owner "$BIN" get domain tb --tenant root --field id --dir "$DIR")
	t0=$(date +%s)
	waitfor 90 'R0402|R0401' decisions --from 1.0 --target "$id" --kind diagnosis
	say "$OUT" | grep -E 'R040[12]' | tail -1 | sed 's/ \[.*//' | cut -c1-400 | sed 's/^/    /'
	need "nothing is ordered, since the certificate's key could not be kept" "R0402 for a person's tls-tb"
	nx 0 decisions --from 1.0 --kind certificate --count
	[ "$OUT" = 0 ] || fail "a certificate was decided with a key under a name the owner made"
	say "PASS a person's tls-tb is not used: R0402 opens $(($(date +%s) - t0)) s after the apply, before any order is placed, and gives the command that clears the name"
	grep 'controller:certificates' "$DIR.out" | tail -3 | cut -c1-260 | sed 's/^/    log: /'
	nx 0 secret show tls-tb --tenant root
	say "$OUT" | head -3 | sed 's/^/    show: /'
	nx 0 secret destroy tls-tb --version 1 --tenant root
	t0=$(date +%s)
	waitfor 200 'certificate \*\.' decisions --from 1.0 --kind certificate
	say "PASS its version destroyed by the owner: the certificate is issued $(($(date +%s) - t0)) s later, its key kept by controller:certificates in the next version of tls-tb"
	nx 0 get certificate tb --tenant root --field key_version
	say "    key_version: $OUT"
	# R0606: a person's sign-in-key, then destroyed.
	P5=$((20000 + RANDOM % 20000))
	ISS="https://127.0.0.1:$P5"
	printf 'not-a-real-client-secret' >"$WORK/client-secret"
	"$BIN" debug oidc-provider --listen "127.0.0.1:$P5" --issuer "$ISS" --client-id nextgen-test --client-secret-file "$WORK/client-secret" \
		--redirect-uri "https://sign-in.$Z/.nextgen/sign-in/callback" --ca-out "$WORK/provider-root.pem" >"$WORK/provider.log" 2>&1 &
	PPID5=$!
	i=0
	until [ -s "$WORK/provider-root.pem" ]; do i=$((i + 1)); [ $i -gt 100 ] && fail "the test provider did not start: $(cat "$WORK/provider.log")"; sleep 0.1; done
	nx 0 secret set oidc --tenant root <"$WORK/client-secret"
	python3 -I - "$ISS" "$WORK/provider-root.pem" <<'PY' >"$WORK/idp.json"
import json, sys
issuer, ca = sys.argv[1:]
print(json.dumps({"changes": [{"op": "put", "kind": "identity_provider", "name": "home", "fields":
    {"issuer": issuer, "client_id": "nextgen-test", "client_secret": "oidc", "key_rotations": 0, "ca": open(ca).read()}}]}))
PY
	nx 0 apply -f "$WORK/idp.json" --tenant root
	pid=$(NEXTGEN_TOKEN=$TOKEN_owner "$BIN" get identity_provider home --tenant root --field id --dir "$DIR")
	waitfor 30 'R0606 open' decisions --from 1.0 --target "$pid" --kind diagnosis
	nx 0 secret destroy sign-in-key --version 1 --tenant root
	t0=$(date +%s)
	waitfor 60 'R0606 ends' decisions --from 1.0 --target "$pid" --kind diagnosis
	say "$OUT" | grep 'R0606 ends' | tail -1 | sed 's/ \[.*//' | cut -c1-300 | sed 's/^/    /'
	nx 0 secret show sign-in-key --tenant root
	need "made by controller:sign-in" "the new sign-in key"
	say "PASS R0606 opens on a person's sign-in-key and ends $(($(date +%s) - t0)) s after its version is destroyed (refresh 3 s in this run), the key then made by controller:sign-in"
	kill "$PPID5"; PPID5=""
	stop
	SERVER_ENV=""
	;;
6)
	step "6. An agent's commands on the control plane's own secrets"
	[ -d "$WORK/five" ] || fail "step 6 runs after step 5, in its store"
	TOKEN_agent=$("$BIN" token add --file "$TOK" --person owner --agent helper --role admin | tail -1)
	serve "$WORK/five"
	ax() { OUT=$(NEXTGEN_TOKEN=$TOKEN_agent "$BIN" "$@" --dir "$DIR" 2>&1 </dev/null); CODE=$?; }
	printf 'x' >"$WORK/in"
	n=0
	for cmd in "secret reveal sign-in-key" "secret set sign-in-key" "secret set sign-in-key --stage" "secret roll sign-in-key" "secret destroy sign-in-key --version 2" \
		"secret generate sign-in-key" "secret reveal tls-tb" "secret set tls-tb" "secret roll tls-tb" "secret destroy tls-tb --version 2" "secret set tls-not-made-yet" \
		"secret reveal acme-account" "secret generate acme-account"; do
		OUT=$(NEXTGEN_TOKEN=$TOKEN_agent "$BIN" $cmd --tenant root --dir "$DIR" 2>&1 <"$WORK/in"); CODE=$?
		[ "$CODE" != 0 ] || fail "the agent's $cmd was not refused: $OUT"
		case $cmd in
		*reveal*) need "error[S0403] agents are not shown secret values" "the agent's $cmd" ;;
		*) need "error[P0507]" "the agent's $cmd" ;;
		esac
		n=$((n + 1))
	done
	say "    $(say "$OUT" | grep P0507 | head -1 | cut -c1-200)"
	printf '{"changes":[{"op":"put","kind":"workload","name":"keythief","fields":{"image":"docker.io/library/busybox:1.37","secrets":[{"secret":"tls-tb","field":"value","path":"/run/secrets/k"}]}}]}' >"$WORK/thief.json"
	ax apply -f "$WORK/thief.json" --tenant root
	[ "$CODE" != 0 ] || fail "the agent's workload naming tls-tb was applied"
	need "error[P0507] keythief.secrets[0].secret: secret tls-tb is the control plane's own" "the agent's workload"
	nx 0 secret show sign-in-key --tenant root
	need "latest: v2" "the sign-in key after the agent's commands"
	nx 0 secret show tls-tb --tenant root
	need "latest: v2" "tls-tb after the agent's commands"
	say "PASS an agent's $n commands (reveal, set, stage, roll, destroy, generate on sign-in-key, tls-tb, a tls- name not made yet and acme-account) and a workload naming tls-tb: each refused, reveal with S0403 (no agent is shown a value) and the rest with P0507, and nothing changed"
	stop
	;;
7)
	step "7. Ownership records: what the zone holds decides, not what a resolver answers"
	setup
	own=$(dig +short +norecurse -p "$TESTBED_DNS_PORT" @"$TESTBED_DNS" "_nextgen.a.$Z" TXT)
	echo "$own" | grep -Eq '^"nextgen cluster=[0-9a-f-]{36} v=[0-9a-f]{16}"$' || fail "the ownership record beside a.$Z is not the cluster and a token alone: $own"
	say "    _nextgen.a.$Z TXT $own"
	rid() { NEXTGEN_TOKEN=$TOKEN_owner "$BIN" get route "$1" --tenant t1 --field id --dir "$DIR"; }
	# D1: an explicit record under a wildcard, with the wildcard's value, is the owner's.
	nsup "update add *.$Z 300 A 198.51.100.7"
	nsup "update add nas.$Z 300 A 198.51.100.7"
	route nas
	route wild
	waitfor 30 'R0213' decisions --from 1.0 --target "$(rid nas)" --kind diagnosis
	until_dns 30 "wild.$Z" A 192.0.2.10
	[ "$(dq "nas.$Z")" = 198.51.100.7 ] || fail "nas.$Z was changed: $(dq "nas.$Z")"
	say "PASS D1: under a wildcard, an explicit nas.$Z with the wildcard's value is left alone with R0213; wild.$Z, which only the wildcard answered, gets the gateway's record"
	# D2: a name that holds only MX, or only TXT.
	nsup "update add mail.$Z 300 MX 10 mx.other.example.test."
	nsup "update add note.$Z 300 TXT \"v=spf1 -all\""
	route mail
	route note
	waitfor 30 'R0213' decisions --from 1.0 --target "$(rid mail)" --kind diagnosis
	say "$OUT" | grep R0213 | tail -1 | sed 's/ \[.*//' | cut -c1-240 | sed 's/^/    /'
	waitfor 30 'R0213' decisions --from 1.0 --target "$(rid note)" --kind diagnosis
	[ -z "$(dq "mail.$Z")$(dq "note.$Z")" ] || fail "an address was written at a name holding MX or TXT"
	say "PASS D2: names holding only MX or only TXT get no address, and R0213 opens on each route"
	nsup "update delete *.$Z A"
	# D3: the owner repoints a name the cluster wrote; the first pass after a start checks.
	nsup "update delete a.$Z A 192.0.2.10"
	nsup "update add a.$Z 300 A 198.51.100.9"
	stop
	serve "$WORK/main"
	waitfor 30 'R0213' decisions --from 1.0 --target "$(rid a)" --kind diagnosis
	need "198.51.100.9" "the diagnosis names the owner's value"
	need "A 192.0.2.10" "the diagnosis names the cluster's value"
	sleep 3
	[ "$(dq "a.$Z")" = 198.51.100.9 ] || fail "a.$Z was written over: $(dq "a.$Z")"
	say "PASS D3: a name repointed by hand is not written over; R0213 names both values"
	nsup "update delete a.$Z A 198.51.100.9"
	stop
	serve "$WORK/main"
	until_dns 30 "a.$Z" A 192.0.2.10
	waitfor 30 'R0213 ends' decisions --from 1.0 --target "$(rid a)" --kind diagnosis
	say "PASS D3: the owner deleted their record; the cluster's is written again and R0213 ends"
	# D5: a domain's apex.
	printf '{"changes":[{"op":"put","kind":"route","name":"apex","fields":{"host":"%s","to":"page","port":8080,"who":"public"}}]}' "$Z" >"$WORK/apex.json"
	nx 2 plan -f "$WORK/apex.json" --tenant t1
	need "error[R0214]" "an apex route in tenant t1"
	say "$OUT" | grep R0214 | head -1 | cut -c1-200 | sed 's/^/    /'
	printf '{"changes":[{"op":"put","kind":"workload","name":"page","fields":{"image":"docker.io/library/busybox:1.37","ports":[{"port":8080}]}},{"op":"put","kind":"route","name":"apex","fields":{"host":"%s","to":"page","port":8080,"who":"public","gateway":"edge"}}]}' "$Z" >"$WORK/apex-root.json"
	nx 0 apply -f "$WORK/apex-root.json" --tenant root
	until_dns 30 "$Z" A 192.0.2.10
	say "PASS D5: a route at the apex is refused in tenant t1 (R0214) and written for the root tenant"
	nx 0 delete route apex --tenant root
	until_dns 30 "$Z" A ""
	# D4: a store restored from before its record was decided.
	domain none
	nx 0 apply -f "$WORK/tb.json" --tenant root
	until_dns 30 "b.$Z" A ""
	route late
	sleep 3 # let the controllers' decisions in flight commit before the stop
	stop
	cp -a "$WORK/main" "$WORK/main.backup"
	serve "$WORK/main"
	domain dns
	nx 0 apply -f "$WORK/tb.json" --tenant root
	until_dns 30 "late.$Z" A 192.0.2.10
	route gone
	until_dns 30 "gone.$Z" A 192.0.2.10
	nsup "update add gone.$Z 300 A 198.51.100.11"
	sleep 3
	stop
	rm -rf "$WORK/main"
	mv "$WORK/main.backup" "$WORK/main"
	serve "$WORK/main"
	nx 0 decisions --from 1.0 --kind dns_record
	nx 0 apply -f "$WORK/tb.json" --tenant root
	waitfor 30 "late.$Z -> 192.0.2.10.*taken back" decisions --from 1.0 --kind dns_record
	say "$OUT" | grep "late\." | tail -1 | sed 's/ \[.*//' | cut -c1-260 | sed 's/^/    /'
	nx 0 decisions --from 1.0 --kind diagnosis
	say "$OUT" | grep -q "R0213.*late\." && fail "the cluster's own record was called foreign after the restore"
	waitfor 30 "R0411.*gone.$Z A 192.0.2.10" decisions --from 1.0 --kind diagnosis
	say "$OUT" | grep R0411 | tail -1 | sed 's/ \[.*//' | cut -c1-260 | sed 's/^/    /'
	[ "$(dq "gone.$Z")" = "192.0.2.10,198.51.100.11" ] || fail "gone.$Z changed: $(dq "gone.$Z")"
	[ -n "$(dig +short +norecurse -p "$TESTBED_DNS_PORT" @"$TESTBED_DNS" "_nextgen.gone.$Z" TXT)" ] || fail "the ownership record of gone.$Z went"
	say "PASS N3: gone.$Z, written after the backup for a route the restored store lacks, is left exactly as it is and listed in R0411"
	domain dns
	python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1])); d["changes"][0]["fields"]["remove_records"]=[sys.argv[2]]; json.dump(d,open(sys.argv[1],"w"))' "$WORK/tb.json" "gone.$Z A 192.0.2.10"
	nx 0 plan -f "$WORK/tb.json" --tenant root
	need "remove_records: controller:records removes gone.$Z A 192.0.2.10" "the plan lists the record to remove"
	nx 0 apply -f "$WORK/tb.json" --tenant root
	until_dns 30 "gone.$Z" A 198.51.100.11
	[ -z "$(dig +short +norecurse -p "$TESTBED_DNS_PORT" @"$TESTBED_DNS" "_nextgen.gone.$Z" TXT)" ] || fail "the ownership record of gone.$Z stayed"
	waitfor 30 "R0411 ends" decisions --from 1.0 --kind diagnosis
	say "PASS N3: named in remove_records, which the plan lists, gone.$Z's record and ownership record go; the owner's value stays and R0411 ends"
	domain dns
	nx 0 apply -f "$WORK/tb.json" --tenant root
	nsup "update delete gone.$Z A"
	gateway 192.0.2.30
	until_dns 30 "late.$Z" A 192.0.2.30
	nx 0 delete route late --tenant t1
	until_dns 30 "late.$Z" A ""
	[ -z "$(dig +short +norecurse -p "$TESTBED_DNS_PORT" @"$TESTBED_DNS" "_nextgen.late.$Z" TXT)" ] || fail "the ownership record of late.$Z stayed"
	say "PASS D4: a store restored from before late.$Z's record finds it by its ownership record and takes it back; it then follows the gateway and goes with the route, ownership record and all"
	stop
	;;
8)
	step "8. Two control planes from one backup on one zone"
	setup
	route one
	until_dns 30 "one.$Z" A 192.0.2.10
	sleep 3
	stop
	cp -a "$WORK/main" "$WORK/two"
	cp -p "$WORK/main.secrets.key" "$WORK/two.secrets.key"
	serve "$WORK/main"
	P1=$PID
	serve "$WORK/two"
	P2=$PID
	PPID5="$P1 $P2"
	# Each lists the zone at its next write, so the writes alternate: two (the clone), three
	# (the live one, which then sees two), four (the clone, which then sees three).
	DIR=$WORK/two
	route two
	until_dns 30 "two.$Z" A 192.0.2.10
	DIR=$WORK/main
	route three
	until_dns 30 "three.$Z" A 192.0.2.10
	waitfor 30 "R0411.*two.$Z A 192.0.2.10" decisions --from 1.0 --kind diagnosis
	say "$OUT" | grep R0411 | tail -1 | sed 's/ \[.*//' | cut -c1-300 | sed 's/^/    /'
	# N4: an ownership-looking TXT at the wildcard companion name stalls nothing.
	nsup "update add _nextgen.*.$Z 300 TXT \"$(dig +short +norecurse -p "$TESTBED_DNS_PORT" @"$TESTBED_DNS" "_nextgen.one.$Z" TXT | tr -d '"')\""
	DIR=$WORK/two
	route four
	until_dns 30 "four.$Z" A 192.0.2.10
	waitfor 30 "R0411.*three.$Z A 192.0.2.10" decisions --from 1.0 --kind diagnosis
	say "PASS N4: with a TXT naming this cluster at _nextgen.*.$Z, the clone still writes four.$Z"
	t0=$(date +%s)
	sleep 20
	for h in one two three four; do [ "$(dq "$h.$Z")" = 192.0.2.10 ] || fail "$h.$Z was removed: $(dq "$h.$Z")"; done
	grep -h "removed" "$WORK/main.out" "$WORK/two.out" | grep -E "(two|three|four)\.$Z" && fail "a control plane removed the other's record"
	say "PASS N3: two control planes from one backup, a route each, for $(($(date +%s) - t0)) s and more: neither removed the other's record; each lists the other's in R0411"
	kill -TERM "$P2"; wait "$P2"
	PID=$P1 DIR=$WORK/main PPID5=""
	domain dns
	python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1])); d["changes"][0]["fields"]["remove_records"]=sys.argv[2:]; json.dump(d,open(sys.argv[1],"w"))' "$WORK/tb.json" "two.$Z A 192.0.2.10" "four.$Z A 192.0.2.10"
	nx 0 apply -f "$WORK/tb.json" --tenant root
	until_dns 30 "two.$Z" A ""
	until_dns 30 "four.$Z" A ""
	[ "$(dq "three.$Z")" = 192.0.2.10 ] || fail "three.$Z went"
	say "PASS N3: the clone stopped, the owner names its records in remove_records and they go; the live cluster's stay"
	nsup "update delete _nextgen.*.$Z TXT"
	for h in one two three four; do nsup "update delete $h.$Z"; nsup "update delete _nextgen.$h.$Z"; done
	stop
	;;
9)
	step "9. A restored control plane holds its outward writes until a person lifts the hold"
	setup
	waitfor 120 "serial" get certificate tb --tenant root
	NEXTGEN_TOKEN=$TOKEN_owner bash scripts/home-trial/backup.sh --target "$WORK/backups" --dir "$WORK/main" --tokens "$TOK" \
		--secret-key "$WORK/main.secrets.key" --bin "$BIN" >"$WORK/backup9.out" 2>&1 || fail "backup.sh: $(tail -3 "$WORK/backup9.out")"
	B9=$(ls -d "$WORK"/backups/nextgen-* | tail -1)
	# After the backup the live one writes a record the backup does not have (late9), then
	# stops, as for a drill on the live machine's day.
	route late9
	until_dns 30 "late9.$Z" A 192.0.2.10
	sleep 3
	stop
	"$BIN" restore --from "$B9" --secret-key "$WORK/main.secrets.key" --secret-key-to "$WORK/r9.secrets.key" --dir "$WORK/r9" \
		--tokens "$WORK/tok9" >"$WORK/restore9.out" 2>&1 || fail "restore: $(tail -5 "$WORK/restore9.out")"
	MAINTOK=$TOK
	TOK=$WORK/tok9
	orders() { grep -c -i 'new-order\|order.*created\|POST /order-plz' "$TB/pebble/pebble.log"; }
	zone() { dig +norecurse -p "$TESTBED_DNS_PORT" @"$TESTBED_DNS" -k "$TESTBED_TSIG_FILE" "$Z" AXFR | grep -v -E '^;|SOA|TSIG|^$' | sort; }
	o0=$(orders)
	z0=$(zone)
	serve "$WORK/r9"
	nx 0 decisions --from 1.0 --kind diagnosis
	d0=$(say "$OUT" | grep -c .)
	# While held: a new route, a deleted route, and a new domain that needs a certificate.
	route nine
	nx 0 delete route b --tenant t1
	printf '{"changes":[{"op":"put","kind":"domain","name":"sub","fields":{"domain":"sub.%s","zone":"%s","dns":"rfc2136","credential":"tsig","dns_server":"%s","dns_key_name":"%s","directory":"%s","directory_root":%s}}]}' \
		"$Z" "$Z" "$AUTH" "$TESTBED_TSIG_NAME" "$TESTBED_ACME_DIRECTORY" "$(python3 -I -c 'import json,sys; print(json.dumps(open(sys.argv[1]).read()))' "$TESTBED_API_ROOT")" >"$WORK/sub.json"
	nx 0 apply -f "$WORK/sub.json" --tenant root
	sleep 7 # three passes of each controller (2 s apart)
	[ "$(zone)" = "$z0" ] || { diff <(say "$z0") <(zone) | head -6; fail "the zone changed while held"; }
	say "PASS held: three passes after a new route, a deleted route and a new domain, the zone is record for record as before (listed by a transfer)"
	[ "$(orders)" = "$o0" ] || fail "the test authority saw an order while held ($o0 -> $(orders))"
	say "PASS held: the test authority's log shows no new order ($o0 order lines before and after)"
	nx 0 decisions --from 1.0 --kind diagnosis
	[ "$(say "$OUT" | grep -c .)" = "$d0" ] || fail "a diagnosis changed while held: $(say "$OUT" | tail -2)"
	grep -q "next attempt in\|next self-check in" "$WORK/r9.out" && fail "a failure was counted while held: $(grep 'next attempt in' "$WORK/r9.out" | tail -1)"
	say "PASS held: no diagnosis opened or ended, and no failure counted (no backoff line)"
	nr=$(grep -c "controller:records: this control plane was restored" "$WORK/r9.out")
	nc=$(grep -c "controller:certificates: this control plane was restored" "$WORK/r9.out")
	[ "$nr" = 1 ] && [ "$nc" = 1 ] || fail "the hold was logged $nr times by records and $nc by certificates, not once each"
	grep "controller:records: this control plane was restored" "$WORK/r9.out" | cut -c1-230 | sed 's/^/    /'
	nx 0 status
	# The figure named held, whose value is the hold's sentence. The word alone is also in
	# failed_held, controller_failures_held and held_NAME, which every status prints.
	say "$OUT" | grep -q '^held  *this control plane was restored' || fail "status while held lacks the figure held: $OUT"
	say "$OUT" | grep '^held  *this control plane was restored' | head -1 | cut -c1-200 | sed 's/^/    status: /'
	for g in "domain tb" "route nine" "certificate tb"; do
		nx 0 get $g --tenant "$([ "${g%% *}" = route ] && echo t1 || echo root)"
		need "held" "get $g while held"
	done
	say "PASS held: logged once by each controller; status and get of a domain, a route and a certificate say held"
	# A node's token may not lift the hold.
	OUT=$(NEXTGEN_TOKEN=$TOKEN_node "$BIN" restore live --dir "$DIR" 2>&1) && fail "a node's token lifted the hold: $OUT"
	say "    node: $(say "$OUT" | head -1 | cut -c1-200)"
	nx 0 status
	say "$OUT" | grep -q '^held  *this control plane was restored' || fail "status after a node's refused lift lacks the figure held: $OUT"
	say "PASS a node's token is refused for the lift, and the hold stays"
	t0=$(date +%s)
	nx 0 restore live
	say "    $(say "$OUT" | head -1 | cut -c1-200)"
	until_dns 30 "nine.$Z" A 192.0.2.10
	until_dns 30 "b.$Z" A ""
	waitfor 120 "serial" get certificate sub --tenant root
	[ "$(orders)" -gt "$o0" ] || fail "no order reached the test authority after the lift"
	waitfor 30 "R0411.*late9.$Z A 192.0.2.10" decisions --from 1.0 --kind diagnosis
	[ "$(dq "late9.$Z")" = 192.0.2.10 ] || fail "late9.$Z was removed"
	nx 0 status
	say "$OUT" | grep -q '^held  *this control plane was restored' && fail "status still has the figure held: $OUT"
	say "PASS lifted by a person, with no restart: within $(($(date +%s) - t0)) s nine.$Z is written, b.$Z (its route deleted in this store) removed, sub's certificate ordered and issued; late9.$Z, written after the backup, is left alone and listed in R0411"
	stop
	TOK=$MAINTOK
	;;
*) fail "no step $s" ;;
esac; done
say ""
say "PASS: steps $STEPS"
rm -rf "$WORK"
