#!/usr/bin/env bash
# Sign-in at the gateway (plans/c4-sign-in.md), shown with no person and no browser. A test
# person signs in through `nextgen debug oidc-provider`, the app receives who they are in
# headers, a second route's host gets its own cookie, and then the attacks of the plan's
# "Threats" list that need no browser are run. Each check prints one PASS or FAIL line; the
# last line is the count, and the exit status is 0 only when nothing failed.
#
#   NEXTGEN=/path/to/nextgen scripts/home-sign-in.sh             MODE=hook, the default
#   . ../local.env; MODE=node scripts/home-sign-in.sh            on the laptop: inside STAGE4_VM
#   MODE=node NEXTGEN=/path/to/nextgen scripts/home-sign-in.sh   on a Linux machine, as root
#   OLD_NEXTGEN=/path/to/an-older-nextgen   optional: a binary from before sign-in (see below)
#   KEEP=1                                  keep the work directory and its logs
#
# MODE=hook: the gateway alone. Everything runs here, on loopback, as ordinary processes. The
# gateway takes its snapshot from a file through its test hook (NEXTGEN_TEST_HOOKS=1), listens
# on high ports and needs no agent and no control plane. It refuses to run as root, so as root
# it is started as `nobody`. OLD_NEXTGEN is a gateway from before sign-in, with the test flags,
# for the check that it answers 404 on a signed-in route. Linux, bash, curl, openssl, awk.
#
# MODE=node: the whole path on one machine, as scripts/home1.sh sets one up: the server, the
# agent and the gateway installed as units, the test bed's authority and DNS, a domain and its
# wildcard, an identity provider declared once against the test provider on the node's
# loopback, two signed-in routes and a public one. It then runs the checks that still apply,
# and the ones only a node can show: the node's rules, restarts, a key rotation and the
# provider going away. The test provider is on the node's loopback, where an agent never lets
# the gateway's user go: the script shows that refusal first, then sets NEXTGEN_TEST_HOOKS=1
# in the agent's environment, which allows loopback and nothing else. OLD_NEXTGEN is then a binary whose agent is from before sign-in: the
# script installs it first, shows that its node is not sent the signed-in routes, and installs
# NEXTGEN over it. It refuses a machine marked live and a machine that has an installation,
# and removes its own installation at the end, pass or fail. As root on Linux with runsc, or
# on the laptop with orb and STAGE4_VM.
set -u
MODE=${MODE:-hook}
case $MODE in hook | node) ;; *)
	echo "home-sign-in: MODE is hook or node" >&2
	exit 2
	;;
esac
ROOT=$(cd "$(dirname "$0")/.." && pwd)
if [ "$MODE" = node ] && ! { [ "$(uname -s)" = Linux ] && [ "$(id -u)" = 0 ]; }; then
	# On the laptop: build if no binary was named, then run inside the machine.
	command -v orb >/dev/null 2>&1 || { echo "SKIP home-sign-in: MODE=node needs a Linux machine as root, or orb and STAGE4_VM"; exit 0; }
	VM=${STAGE4_VM:-}
	case $VM in nextgen-*) ;; *)
		echo "SKIP home-sign-in: STAGE4_VM is not set to a machine whose name starts with nextgen- (export it from experiments/local.env)"
		exit 0
		;;
	esac
	[ "$(orb list 2>/dev/null | awk -v m="$VM" '$1 == m { print $2 }')" = running ] || { echo "SKIP home-sign-in: the machine is not running; this script does not start it"; exit 0; }
	if [ -z "${NEXTGEN:-}" ]; then
		case $(orb -m "$VM" uname -m) in aarch64 | arm64) ARCH=arm64 ;; *) ARCH=amd64 ;; esac
		NEXTGEN=$ROOT/bin/nextgen-linux-$ARCH
		(cd "$ROOT" && GOOS=linux GOARCH=$ARCH nice -n 19 go build -p 2 -o "$NEXTGEN" ./cmd/nextgen) || { echo "FAIL: go build" >&2; exit 1; }
	fi
	exec orb -m "$VM" -u root env MODE=node NEXTGEN="$NEXTGEN" OLD_NEXTGEN="${OLD_NEXTGEN:-}" KEEP="${KEEP:-}" TMPDIR=/var/tmp bash "$ROOT/scripts/home-sign-in.sh"
fi
BIN=${NEXTGEN:?set NEXTGEN to a nextgen binary}
[ "$(uname -s)" = Linux ] || { echo "SKIP home-sign-in: MODE=hook needs Linux"; exit 0; }

ZONE=trial.example.test
R1=web.$ZONE R2=other.$ZONE PUB=pub.$ZONE S=sign-in.$ZONE
IDH=id.example.test # resolves nowhere: the gateway reaches it only through token_addrs
GWS=18443 GWP=18080 PP=19443 A1=19081 A2=19082 A3=19083 OGS=18444 OGP=18081
ISSUER=https://$IDH:$PP
CLIENT=nextgen-trial
SECRET='SECRET-MARKER s3cr+t%41:&=/x' # the characters RFC 6749's form-encoding exists for

W=$(mktemp -d "${TMPDIR:-/tmp}/home-sign-in.XXXXXX")
mkdir -p "$W/hdr"
chmod 755 "$W"
PIDS=""
NODE_UP=0 TBOURS=0
cleanup() {
	for p in $PIDS; do kill "$p" 2>/dev/null; done
	[ "$NODE_UP" = 1 ] && node_down
	[ "${KEEP:-}" = 1 ] && echo "kept $W" || rm -rf "$W"
}
trap cleanup EXIT

PASSN=0 FAILN=0 SKIPN=0
pass() { PASSN=$((PASSN + 1)); echo "PASS $*"; }
fail() { FAILN=$((FAILN + 1)); echo "FAIL $*"; }
skip() { SKIPN=$((SKIPN + 1)); echo "NOT SHOWN $*"; }
# t DESCRIPTION COMMAND: one PASS or FAIL line from a shell condition.
t() {
	local d=$1
	shift
	if eval "$*" >/dev/null 2>&1; then pass "$d"; else fail "$d"; fi
}

# ---- curl -------------------------------------------------------------------------------
CT=()
for h in $R1 $R2 $PUB $S; do CT+=(--connect-to "$h:443:127.0.0.1:$GWS" --connect-to "$h:80:127.0.0.1:$GWP"); done
CT+=(--connect-to "$IDH:$PP:127.0.0.1:$PP")
# SRC is the address requests come from. In MODE=hook each new jar, a new browser, gets its own
# loopback address, so the gateway's bound on code exchanges per source is met as separate
# people meet it. In MODE=node it is empty: every request comes from the node's one address.
SRC=() SRCN=0
cu() { curl -sS --max-time 10 --cacert "$W/roots.pem" "${CT[@]}" "${SRC[@]}" "$@"; }
# A WebSocket handshake's headers (RFC 6455, with the RFC's own sample key and its answer).
WS=(-H 'Connection: Upgrade' -H 'Upgrade: websocket' -H 'Sec-WebSocket-Version: 13' -H 'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==')
WSACCEPT='s3pPLMBiTxaQ9kYGzzhZRbK+xOo=' 
N=0 H=/dev/null B=/dev/null CODE=""
# req CURL-ARGS: one request, redirects not followed; headers in $H, body in $B, status in $CODE.
req() {
	N=$((N + 1))
	H=$W/hdr/$N.h B=$W/hdr/$N.b
	CODE=$(cu -o "$B" -D "$H" -w '%{http_code}' "$@" 2>>"$W/curl.err") || true
}
hdr() { tr -d '\r' <"$H" | awk -v k="$(printf '%s' "$1" | tr 'A-Z' 'a-z'):" 'tolower($1)==k{sub(/^[^:]*: */,""); print}'; }
loc() { hdr location | tail -1; }
setc() { hdr set-cookie | grep "^$1=" | tail -1; }
param() { printf '%s' "$1" | sed 's/^[^?]*?//' | tr '&' '\n' | awk -F= -v k="$2" '$1==k{print substr($0,length(k)+2)}'; }
newjar() {
	J=$W/jar.$1
	: >"$J"
	if [ "$MODE" = hook ]; then
		SRCN=$((SRCN + 1))
		SRC=(--interface "127.0.$((1 + SRCN / 250)).$((1 + SRCN % 250))")
	fi
}
# cookie JAR HOST NAME: a cookie's value in a curl jar.
cookie() { awk -F'\t' -v h="$2" -v n="$3" '($1==h || $1=="#HttpOnly_" h) && $6==n {print $7}' "$1" | tail -1; }
saw() { grep -qi -- "$1" "$B"; }          # the app's echo of the request it received has this
sawline() { tr -d '\r' <"$B" | grep -qix -- "$1"; } # ... has exactly this line

# The four hops of a sign-in, one function each, so a check can stop or meddle between them.
start() { # start JAR URL [curl args]: a page load at R; AUTH is where it is sent
	local jar=$1 url=$2
	shift 2
	req -b "$jar" -c "$jar" -H 'Accept: text/html' "$@" "$url"
	AUTH=$(loc)
	[ "$CODE" = 302 ]
}
authz() { req "$1"; CB=$(loc); [ "$CODE" = 302 ]; }                     # at the provider
callback() { req "$1"; DONE=$(loc); CBCODE=$CODE; [ "$CODE" = 303 ]; }  # at the sign-in host
finish() { req -b "$1" -c "$1" "$2"; FINAL=$(loc); [ "$CODE" = 303 ]; } # the hand-over at R
signin() { # signin JAR URL [curl args for the first request]
	local jar=$1 url=$2
	shift 2
	start "$jar" "$url" "$@" && authz "$AUTH" && callback "$CB" && finish "$jar" "$DONE"
}

# lie FAULT STATUS REASON: the provider tells one lie during a sign-in; the callback must
# answer STATUS with no ticket and no cookie, log REASON once, and send nothing to the app.
lie() {
	local f=$1 want=$2 reason=$3 n0 r0
	fault "$f"
	n0=$(reqs 1) r0=$(refused "$reason")
	newjar lie
	start "$J" "https://$R1/" && authz "$AUTH"
	callback "$CB"
	fault none
	if [ "$CBCODE" = "$want" ] && [ -z "$DONE" ] && [ -z "$(hdr set-cookie)" ] && [ "$(refused "$reason")" = $((r0 + 1)) ] && [ "$(reqs 1)" = "$n0" ] && ! grep -q DESCRIPTION-MARKER "$B"; then
		pass "lie $f: $(grep -h "^$f:" "$W/faults" | cut -d' ' -f2-): refused, $want, reason $reason, no ticket, no cookie, nothing to the app"
	else
		fail "lie $f: status $CBCODE (want $want), ticket '${DONE:+issued}', reason $reason logged $(($(refused "$reason") - r0)) times"
	fi
}
lies() {
	for f in iss aud azp azp-other nonce no-nonce expired iat-future iat-old alg-none hs256 unknown-key unknown-kid bad-signature sub-control sub-empty groups-many groups-comma groups-string no-id-token token-redirect token-500 email-unverified no-kid error reuse-code no-pkce; do
		cu -X POST "$ISSUER/test/fault?name=$f" >>"$W/faults"
	done
	fault none
	lie iss 403 iss
	lie aud 403 aud
	lie azp 403 aud
	lie azp-other 403 aud
	lie nonce 403 nonce
	lie no-nonce 403 nonce
	lie expired 403 time
	lie iat-future 403 time
	lie iat-old 403 time
	lie alg-none 403 alg
	lie hs256 403 alg
	lie unknown-key 403 signature
	lie unknown-kid 403 signature
	lie bad-signature 403 signature
	lie sub-control 403 sub
	lie sub-empty 403 sub
	lie groups-many 403 size
	lie groups-comma 403 claim
	lie groups-string 403 claim
	lie no-id-token 502 exchange
	lie token-redirect 502 exchange
	lie token-500 502 exchange
}

# ---- the provider, the apps and the gateway ---------------------------------------------
prov() { cu -o /dev/null -X POST "$ISSUER/test/$1"; }
fault() { prov "fault?name=$1"; }
tokens() { cu "$ISSUER/test/count"; }
reqs() { grep -c ': request ' "$W/app$1.log"; }
gwlog() { cat "$W/gw.log"; }
refused() { gwlog | grep -c "sign-in refused: .*: $1"; }
jstr() { awk 'BEGIN{ORS=""} {gsub(/\\/,"\\\\"); gsub(/"/,"\\\""); print $0 "\\n"}' "$1"; }
uuid() { cat /proc/sys/kernel/random/uuid; }
key() { head -c 32 /dev/urandom | base64 | tr -d '\n'; }
# The gateway refuses to run as root, so root starts it as nobody. ASGW is a prefix, not a
# function, so that $! is the gateway's own process and a kill reaches it.
ASGW=(env)
[ "$(id -u)" = 0 ] && ASGW=(setpriv --reuid 65534 --regid 65534 --clear-groups)

# The snapshot is written from these; a check changes one and calls reconf.
snapvars() {
	K1=$(key) K2=$(key) K3=$(key)
	SI_KEYS="{\"id\":\"1\",\"key\":\"$K1\"}" SI_LIFE=43200000 SI_NAME=sub SI_AUTH=basic SI_CLIENT=$CLIENT SI_SECRET=$SECRET
	SI_AUTHZ=$ISSUER/authorize SI_TOKEN=$ISSUER/token SI_CA=$W/provider-root.pem SI_ADDRS='"127.0.0.1"' SI_ALGS='"ES384","RS256"'
	CERT_KEY=$W/gw.key SI_ON=1 R1_ID=$(uuid) R2_ID=$(uuid) R1_LIST=signed R1_WHO=signed-in EXTRA_PUBLIC="" EXTRA_SIGNED=""
}
route() { printf '{"name":"%s","host":"%s","who":"%s","id":"%s","backends":[{"addr":"127.0.0.1:%s","ready":true}]}' "$@"; }
snapshot() {
	local pub signed si=""
	pub=$(route pub "$PUB" public "" $A3)$EXTRA_PUBLIC
	signed=$(route other "$R2" signed-in "$R2_ID" $A2)$EXTRA_SIGNED
	if [ "$R1_LIST" = signed ]; then signed="$signed,$(route web "$R1" "$R1_WHO" "$R1_ID" $A1)"; else pub="$pub,$(route web "$R1" "$R1_WHO" "$R1_ID" $A1)"; fi
	[ "$SI_ON" = 1 ] && si=$(printf '{"gateway":"home","host":"%s","provider":"test","issuer":"%s","client_id":"%s","client_secret":"%s","token_auth":"%s","authorization_endpoint":"%s","token_endpoint":"%s","end_session_endpoint":"%s","scopes":["openid","profile","email","groups"],"algs":[%s],"jwks":"%s","ca_pem":"%s","name_claim":"%s","signed_in_for_ms":%s,"keys":[%s],"token_addrs":[%s]}' \
		"$S" "$ISSUER" "$SI_CLIENT" "$SI_SECRET" "$SI_AUTH" "$SI_AUTHZ" "$SI_TOKEN" "$ISSUER/end-session" "$SI_ALGS" "$(jstr "$W/jwks.json")" "$(jstr "$SI_CA")" "$SI_NAME" "$SI_LIFE" "$SI_KEYS" "$SI_ADDRS")
	printf '{"gateways":[{"name":"home","address":"127.0.0.1","routes":[%s],"signed_in_routes":[%s]}],"certs":[{"names":["*.%s"],"cert_pem":"%s","key_pem":"%s"}],"sign_ins":[%s]}\n' \
		"$pub" "$signed" "$ZONE" "$(jstr "$W/gw.pem")" "$(jstr "$CERT_KEY")" "$si"
}
# reconf: write the snapshot and wait until the gateway has loaded it.
reconf() {
	snapshot >"$W/snap.tmp"
	if [ -f "$W/snap.json" ] && cmp -s "$W/snap.tmp" "$W/snap.json"; then return 0; fi
	local n i
	n=$(gwlog 2>/dev/null | grep -c 'loaded:')
	mv "$W/snap.tmp" "$W/snap.json"
	for i in $(seq 50); do
		[ "$(gwlog | grep -c 'loaded:')" -gt "$n" ] && return 0
		sleep 0.1
	done
	echo "the gateway did not load the snapshot" >&2
	return 1
}
gwstart() {
	NEXTGEN_TEST_HOOKS=1 "${ASGW[@]}" "$BIN" gateway --test-snapshot "$W/snap.json" --test-https $GWS --test-http $GWP >>"$W/gw.log" 2>&1 &
	GWPID=$!
	PIDS="$PIDS $GWPID"
	local i
	for i in $(seq 50); do
		cu -o /dev/null "https://$PUB/" 2>/dev/null && return 0
		sleep 0.1
	done
	echo "the gateway did not start: $(tail -3 "$W/gw.log")" >&2
	return 1
}
gwrestart() {
	kill "$GWPID" && wait "$GWPID" 2>/dev/null
	kill -0 "$GWPID" 2>/dev/null && return 1
	gwstart
}

setup() {
	# The gateway's certificate, as a domain's wildcard would be.
	openssl ecparam -name prime256v1 -genkey -noout -out "$W/ca.key" 2>/dev/null
	openssl req -x509 -new -key "$W/ca.key" -subj "/CN=home-sign-in test root" -days 2 -out "$W/ca.pem" 2>/dev/null
	openssl ecparam -name prime256v1 -genkey -noout -out "$W/gw.key" 2>/dev/null
	openssl req -new -key "$W/gw.key" -subj "/CN=*.$ZONE" -out "$W/gw.csr" 2>/dev/null
	printf 'subjectAltName=DNS:*.%s\n' "$ZONE" >"$W/gw.ext"
	openssl x509 -req -in "$W/gw.csr" -CA "$W/ca.pem" -CAkey "$W/ca.key" -CAcreateserial -days 2 -extfile "$W/gw.ext" -out "$W/gw.pem" 2>/dev/null
	printf '%s' "$SECRET" >"$W/client-secret"
	"$BIN" debug oidc-provider --listen 127.0.0.1:$PP --issuer "$ISSUER" --client-id "$CLIENT" --client-secret-file "$W/client-secret" \
		--redirect-uri "https://$S/.nextgen/sign-in/callback" --ca-out "$W/provider-root.pem" >"$W/provider.log" 2>&1 &
	PIDS="$PIDS $!"
	"$BIN" debug oidc-echo --listen 127.0.0.1:$A1 --name web >"$W/app1.log" 2>&1 &
	PIDS="$PIDS $!"
	"$BIN" debug oidc-echo --listen 127.0.0.1:$A2 --name other >"$W/app2.log" 2>&1 &
	PIDS="$PIDS $!"
	"$BIN" debug oidc-echo --listen 127.0.0.1:$A3 --name pub >"$W/app3.log" 2>&1 &
	PIDS="$PIDS $!"
	local i
	for i in $(seq 50); do [ -s "$W/provider-root.pem" ] && break; sleep 0.1; done
	cat "$W/ca.pem" "$W/provider-root.pem" >"$W/roots.pem"
	for i in $(seq 50); do cu -o "$W/jwks.json" "$ISSUER/keys" 2>/dev/null && break; sleep 0.1; done
	# What the control plane will do: read the provider's own description. Here the script
	# does it, and checks the endpoints it is about to hand the gateway.
	cu "$ISSUER/.well-known/openid-configuration" >"$W/discovery.json" || return 1
	grep -q "\"token_endpoint\":\"$ISSUER/token\"" "$W/discovery.json" || return 1
	snapvars
	snapshot >"$W/snap.json"
	chmod 644 "$W"/*.pem "$W/snap.json" "$W/jwks.json" "$W/ca.key"
	: >"$W/gw.log"
	chmod 666 "$W/gw.log"
	gwstart
}

if [ "$MODE" = node ]; then
	# ---- MODE=node: the same person and the same attacks, through an installed node --------
	[ -e /etc/nextgen/live ] && { echo "FAIL: /etc/nextgen/live marks this machine live; home-sign-in does not run here" >&2; exit 1; }
	for f in /etc/systemd/system/nextgen-server.service /etc/systemd/system/nextgen-agent.service /usr/local/bin/nextgen /etc/nextgen /var/lib/nextgen; do
		[ -e "$f" ] && { echo "FAIL: $f exists: this machine has an installation, and home-sign-in does not run over one" >&2; exit 1; }
	done
	command -v runsc >/dev/null 2>&1 || { echo "FAIL: no runsc (scripts/stage4-vm.sh install installs it)" >&2; exit 1; }
	TB=$ROOT/scripts/home-trial/testbed.sh INSTALL=$ROOT/scripts/home-trial/install.sh EX=$ROOT/examples/home1
	OLD=${OLD_NEXTGEN:-}
	T0=$(date '+%Y-%m-%d %H:%M:%S')
	NODE=node-1
	node_down() {
		NODE_UP=0
		echo "cleaning up: $(bash "$INSTALL" remove --purge 2>&1 | tail -1)"
		if [ "$TBOURS" = 1 ]; then TESTBED_NO_VG=1 bash "$TB" down >/dev/null 2>&1 && echo "the test bed is down" || echo "testbed.sh down failed"; fi
	}
	die() { echo "FAIL setup: $*" >&2; KEEP=1; exit 1; }
	OUT=""
	# nx ARGS: a client command against the installed server, as the owner; its output in $OUT.
	nx() {
		local rc
		OUT=$(NEXTGEN_TOKEN=$(cat /etc/nextgen/owner.token) "$BIN" "$@" --server http://127.0.0.1:7600 2>&1)
		rc=$?
		printf '$ nextgen %s\n%s\n' "$*" "$OUT" >>"$W/outputs"
		return $rc
	}
	# waitfor SECS PATTERN ARGS: run the client command until its output matches.
	waitfor() {
		local secs=$1 pat=$2 i=0
		shift 2
		until nx "$@" && printf '%s\n' "$OUT" | grep -Eq -- "$pat"; do
			i=$((i + 1))
			[ $i -gt $((secs * 2)) ] && return 1
			sleep 0.5
		done
	}
	put() { printf '{"changes":[{"op":"put","kind":"%s","name":"%s","fields":%s}]}' "$1" "$2" "$3" >"$W/put.json"; nx apply -f "$W/put.json" --tenant "$4"; }
	fill() {
		python3 -I - "$1" "$ZONE" "$TESTBED_DNS:$TESTBED_DNS_PORT" "$TESTBED_TSIG_NAME" "$TESTBED_ACME_DIRECTORY" "$TESTBED_API_ROOT" "$NODE" "$ADDR" <<'PY'
import json, sys
path, zone, dns, key, directory, root, node, addr = sys.argv[1:]
doc = json.load(open(path))
values = {"ZONE": zone, "DNS_SERVER": dns, "KEY_NAME": key, "DIRECTORY": directory, "ROOT_PEM": open(root).read(), "NODE": node, "ADDRESS": addr}
for c in doc["changes"]:
    for k, v in c["fields"].items():
        if isinstance(v, str) and v in values:
            c["fields"][k] = values[v]
print(json.dumps(doc))
PY
	}
	# idp LIFETIME ROTATIONS: the one identity provider, declared in the root tenant.
	idp() {
		python3 -I - "$ISSUER" "$CLIENT" "$W/provider-root.pem" "$1" "$2" >"$W/idp.json" <<'PY'
import json, sys
issuer, client, ca, life, rot = sys.argv[1:]
print(json.dumps({"changes": [{"op": "put", "kind": "identity_provider", "name": "home", "fields": {
    "issuer": issuer, "client_id": client, "client_secret": "oidc", "ca": open(ca).read(), "signed_in_for": life, "key_rotations": int(rot)}}]}))
PY
		nx apply -f "$W/idp.json" --tenant root
	}
	# install_bin BINARY: install or replace, with the sign-in controller reading the provider
	# every 5 s (10 min otherwise), so the step where the provider goes away takes seconds.
	# The server refuses an issuer on loopback unless it has both test variables below.
	install_bin() {
		bash "$INSTALL" install --bin "$1" --node "$NODE" --secret-key "$W/secrets.key" \
			--server-flags "--dns-authority $TESTBED_DNS:$TESTBED_DNS_PORT" >>"$W/install.out" 2>&1 || return 1
		printf 'NEXTGEN_TEST_HOOKS=1\nNEXTGEN_SIGNIN_ALLOW_LOOPBACK=1\nNEXTGEN_SIGNIN_REFRESH=5s\n' >>/etc/nextgen/server.env
		systemctl restart nextgen-server
	}
	vf() { nx view workload "$1" --tenant home --field "$2" >/dev/null; printf '%s' "$OUT"; }
	eid() { printf '%s-%010d' "$(vf "$1" instance.id)" "$(vf "$1" instance.generation)"; }
	rs() { runsc --root /run/nextgen/runsc "$@"; }
	reqs() {
		local w=pub
		case $1 in 1) w=web ;; 2) w=other ;; esac
		rs exec "$(eid $w)" sh -c 'wc -l </tmp/reqs' 2>/dev/null | tr -d ' '
	}
	gwlog() { journalctl -u nextgen-gateway --since "$T0" --no-pager -o cat; }
	aglog() { journalctl -u nextgen-agent --since "$T0" --no-pager -o cat; }
	held() { gwlog | grep 'loaded:' | tail -1 | grep -o '[0-9]* keys held'; }
	# until_code SECS WANT CURL-ARGS: ask until the status is WANT.
	until_code() {
		local secs=$1 want=$2 i=0
		shift 2
		until req "$@" && [ "$CODE" = "$want" ]; do
			i=$((i + 1))
			[ $i -gt $((secs * 4)) ] && return 1
			sleep 0.25
		done
	}
	# steady SECS CURL-ARGS: ask five times a second for SECS; the count of answers that were not 200.
	steady() {
		local n=$(($1 * 5)) bad=0 i
		shift
		for i in $(seq $n); do
			req "$@"
			[ "$CODE" = 200 ] || bad=$((bad + 1))
			sleep 0.2
		done
		echo $bad
	}

	echo "== setup: the test bed, an installation, a domain, the test provider, five workloads and three routes"
	if TESTBED_NO_VG=1 bash "$TB" status >/dev/null 2>&1; then echo "   the test bed is already up; it is left up"; else TBOURS=1; fi
	NODE_UP=1
	TESTBED_NO_VG=1 bash "$TB" up >"$W/tb.env" 2>"$W/tb.err" || die "testbed.sh up: $(tail -3 "$W/tb.err")"
	set -a
	. "$W/tb.env"
	set +a
	ZONE=$TESTBED_ZONE
	R1=web.$ZONE R2=other.$ZONE PUB=pub.$ZONE S=sign-in.$ZONE
	IDH=localhost PP=19443
	ISSUER=https://$IDH:$PP
	ADDR=$(ip -4 -o addr show scope global | awk '{ split($4, a, "/"); print a[1]; exit }')
	[ -n "$ADDR" ] || die "no global IPv4 address for the gateway"
	CT=()
	for h in $R1 $R2 $PUB $S; do CT+=(--connect-to "$h:443:$ADDR:443" --connect-to "$h:80:$ADDR:80"); done
	first=$BIN
	[ -n "$OLD" ] && first=$OLD
	install_bin "$first" || die "install.sh: $(tail -5 "$W/install.out")"
	for u in nextgen-server nextgen-agent nextgen-gateway; do
		[ "$(systemctl is-active $u)" = active ] || die "$u is not active: $(journalctl -u $u -n 5 --no-pager -o cat)"
	done
	fill "$EX/edge.json" >"$W/edge.json"
	nx apply -f "$W/edge.json" --tenant root || die "$OUT"
	nx secret set tsig --tenant root <"$TESTBED_TSIG_SECRET_FILE" || die "$OUT"
	fill "$EX/domain.json" >"$W/domain.json"
	nx apply -f "$W/domain.json" --tenant root || die "$OUT"
	waitfor 120 'certificate \*\.' decisions --from 1.0 --kind certificate || die "no certificate within 120 s: $OUT"
	put gateway home "{\"node\":\"$NODE\",\"address\":\"$ADDR\",\"sign_in_host\":\"$S\"}" root || die "$OUT"
	(umask 077 && printf '%s' "$SECRET" >"$W/client-secret")
	"$BIN" debug oidc-provider --listen 127.0.0.1:$PP --issuer "$ISSUER" --client-id "$CLIENT" --client-secret-file "$W/client-secret" \
		--redirect-uri "https://$S/.nextgen/sign-in/callback" --ca-out "$W/provider-root.pem" >"$W/provider.log" 2>&1 &
	PROV=$!
	PIDS="$PIDS $PROV"
	for i in $(seq 50); do [ -s "$W/provider-root.pem" ] && break; sleep 0.1; done
	cat "$TESTBED_ISSUING_ROOT" "$W/provider-root.pem" >"$W/roots.pem"
	nx secret set oidc --tenant root <"$W/client-secret" || die "$OUT"
	idp 12h 0 || die "$OUT"
	nx get identity_provider home --tenant root --field id || die "$OUT"
	IDP=$OUT
	waitfor 30 provider_metadata decisions --from 1.0 --target "$IDP" --kind provider_metadata || die "the provider was not read: $OUT"
	echo "   the identity provider is declared once, in the root tenant; the control plane read it: $(printf '%s\n' "$OUT" | grep provider_metadata | tail -1 | cut -c1-160)"
	python3 -I - "$ZONE" >"$W/apps.json" <<'PY'
import json, sys
zone = sys.argv[1]
def app(name, calls=()):
    # The app answers with the request it received, byte for byte, below a line naming itself.
    script = """cat > /tmp/app.sh <<'EOF'
#!/bin/sh
b=
while IFS= read -r l; do l=${l%?}; [ -z "$l" ] && break; b="$b$l
"; done
[ -n "$b" ] || exit 0
echo x >> /tmp/reqs
printf 'HTTP/1.1 200 OK\\r\\nContent-Type: text/plain\\r\\nConnection: close\\r\\n\\r\\napp: NAME\\n%s' "$b"
EOF
chmod 755 /tmp/app.sh; : > /tmp/reqs; exec nc -n -v -lk -p 8080 -e /tmp/app.sh 2>>/tmp/nc.log""".replace("NAME", name)
    f = {"image": "docker.io/library/busybox:1.37", "user": "1000", "command": ["sh", "-c", script], "ports": [{"port": 8080}]}
    if calls:
        f["calls"] = list(calls)
    return {"op": "put", "kind": "workload", "name": name, "fields": f}
def route(name, who):
    return {"op": "put", "kind": "route", "name": name, "fields": {"host": name + "." + zone, "to": name, "port": 8080, "who": who}}
print(json.dumps({"changes": [app("web"), app("other"), app("pub"), app("caller", ["web"]), app("stranger"),
                              route("web", "signed-in"), route("other", "signed-in"), route("pub", "public")]}))
PY
	nx plan -f "$W/apps.json" --tenant home || die "$OUT"
	printf '%s\n' "$OUT" >"$W/plan.out"
	nx apply -f "$W/apps.json" --tenant home || die "$OUT"
	for w in web other pub caller stranger; do
		waitfor 120 '^ready$' view workload $w --tenant home --field ready || die "workload $w is not ready: $OUT"
	done
	until_code 60 200 "https://$PUB/" || die "the public route does not answer: $CODE $(tail -2 "$W/curl.err")"
	echo "   work directory $W; gateway at $ADDR; routes $R1 and $R2 (signed-in), $PUB (public); sign-in host $S; provider $ISSUER"
	t "the plan of the signed-in route says who is let in, where they sign in, what the app receives, and which workload can send the headers itself" 'grep -q "who: signed-in: anyone that identity provider home" "$W/plan.out" && grep -q "https://$S/.nextgen/sign-in/callback" "$W/plan.out" && grep -q "caller declares a call to it" "$W/plan.out"'

	echo "== 1. an agent from before sign-in (the capability gate)"
	if [ -n "$OLD" ]; then
		t "its node is not sent the signed-in routes: \`nextgen node\` says each is not served there" 'waitfor 30 "route home/web .*is not sent to node $NODE and not served there" node $NODE && printf "%s" "$OUT" | grep -q "route home/other .*not served there"'
		nx get route web --tenant home --field id
		RID=$OUT
		t "the route has diagnosis R0212" 'waitfor 30 "R0212" decisions --from 1.0 --target "$RID" --kind diagnosis'
		req -H 'Accept: text/html' "https://$R1/"
		c1=$CODE
		req "https://$PUB/"
		t "its gateway answers 404 on the signed-in route's host, and serves the public route" '[ "$c1" = 404 ] && [ "$CODE" = 200 ] && saw "^app: pub"'
		install_bin "$BIN" || die "install.sh, the second time: $(tail -5 "$W/install.out")"
		t "the binary replaced by one whose agent enforces sign-in: the route answers 401 to a plain request" 'until_code 90 401 "https://$R1/"'
		t "... R0212 ends, and \`nextgen node\` lists nothing as not served" 'waitfor 30 "R0212.*ended" decisions --from 1.0 --target "$RID" --kind diagnosis && nx node $NODE && ! printf "%s" "$OUT" | grep -q "not served"'
	else
		skip "an agent from before sign-in is not sent signed-in routes: set OLD_NEXTGEN to such a binary"
		until_code 60 401 "https://$R1/" || die "the signed-in route does not answer 401: $CODE"
	fi
	until_code 60 200 "https://$PUB/" || die "the public route does not answer after the install"
	# The test provider is on the node's loopback, where a real agent never lets the gateway's
	# user go. First as a real agent runs, then with the test hook that this set-up needs.
	newjar lo
	start "$J" "https://$R1/" && authz "$AUTH"
	callback "$CB"
	t "an agent as installed refuses loopback for the token endpoint, whatever the name resolves to: it says so, the rule's sets are empty, the gateway has no address to call, and a sign-in fails at the exchange with 502" 'gwlog | grep "loaded:" | tail -1 | grep -q ", 0 token endpoint addresses" && aglog | grep -q "token endpoint.s host localhost resolves to 127.0.0.1: loopback; the gateway.s user is not let out to it" && ! nft list set inet nextgen provider4 | grep -q elements && ! nft list set inet nextgen provider6 | grep -q elements && [ "$CBCODE" = 502 ]'
	printf 'NEXTGEN_TEST_HOOKS=1\n' >>/etc/nextgen/agent.env
	systemctl restart nextgen-agent
	i=0
	until nft list set inet nextgen provider4 2>/dev/null | grep -q "127.0.0.1 . $PP" || [ $i -gt 120 ]; do i=$((i + 1)); sleep 0.25; done
	i=0 # ... and until the gateway has loaded the entry with those addresses
	until gwlog | grep "loaded:" | tail -1 | grep -q ", 2 token endpoint addresses" || [ $i -gt 120 ]; do i=$((i + 1)); sleep 0.25; done
	until_code 30 200 "https://$PUB/" || die "the public route does not answer after the agent's restart"
	t "with NEXTGEN_TEST_HOOKS=1 on the agent, for this script's provider only: the agent resolved the token endpoint's host, and the gateway holds one sign-in" 'aglog | grep -q "sign-in: the token endpoint.s host localhost is at \[127.0.0.1 ::1\]" && gwlog | grep "loaded:" | tail -1 | grep -q "sign-in home: host $S, provider home ($ISSUER), 1 keys held"'

	echo "== 2. no sign-in, then a test person signs in"
	n0=$(reqs 1)
	req "https://$R1/"
	t "a request that is not a page load gets 401 and no redirect" '[ "$CODE" = 401 ] && [ -z "$(loc)" ] && grep -q "sign-in required: open https://$R1/ in a browser" "$B"'
	req --http1.1 "${WS[@]}" "https://$R1/ws"
	t "a WebSocket upgrade with no cookie gets 401" '[ "$CODE" = 401 ]'
	newjar a
	start "$J" "https://$R1/some/path?q=1"
	t "a page load gets 302 to the provider's authorization endpoint, with the client, S256 PKCE, a state, a nonce and the callback on the sign-in host" '[ "$CODE" = 302 ] && [ "${AUTH%%\?*}" = "$ISSUER/authorize" ] && [ "$(param "$AUTH" client_id)" = "$CLIENT" ] && [ "$(param "$AUTH" code_challenge_method)" = S256 ] && [ -n "$(param "$AUTH" state)" ] && [ -n "$(param "$AUTH" nonce)" ] && [ "$(param "$AUTH" redirect_uri)" = "https%3A%2F%2F$S%2F.nextgen%2Fsign-in%2Fcallback" ]'
	t "the app received none of these requests" '[ "$(reqs 1)" = "$n0" ]'
	authz "$AUTH"
	CB1=$CB
	callback "$CB"
	[ "$CODE" = 303 ] || echo "   the callback answered $CODE: $(head -c 200 "$B" | tr '\n' ' ')"
	t "the callback on the sign-in host answers 303 to the route's host with a ticket, and sets no cookie there" '[ "$CODE" = 303 ] && [ "${DONE%%\?*}" = "https://$R1/.nextgen/sign-in/done" ] && [ -n "$(param "$DONE" t)" ] && [ -z "$(hdr set-cookie)" ]'
	DONE1=$DONE
	finish "$J" "$DONE"
	c=$(setc __Host-nextgen-sign-in)
	t "the hand-over answers 303 to the path first asked for, with the sign-in cookie: __Host- name, Path=/, Max-Age=43200, HttpOnly, Secure, SameSite=Lax, no Domain" '[ "$CODE" = 303 ] && [ "$FINAL" = "https://$R1/some/path?q=1" ] && printf %s "$c" | grep -q "; Path=/; Max-Age=43200; HttpOnly; Secure; SameSite=Lax$" && ! printf %s "$c" | grep -qi domain'
	JA=$J
	COOKIE1=$(cookie "$JA" $R1 __Host-nextgen-sign-in)
	req -b "$JA" "$FINAL"
	t "the page then loads: 200 from the app, at the same path" '[ "$CODE" = 200 ] && saw "^GET /some/path?q=1 HTTP/1.1" && saw "^app: web"'
	t "the app received X-Nextgen-User, -Subject, -Issuer, -Email and -Groups with the test person's values, and no cookie of the gateway's" 'sawline "X-Nextgen-User: test-person-1" && sawline "X-Nextgen-Subject: test-person-1" && sawline "X-Nextgen-Issuer: $ISSUER" && sawline "X-Nextgen-Email: tester@example.test" && sawline "X-Nextgen-Groups: family,admins" && ! saw "__Host-nextgen"'
	WEBADDR=$(vf web address)
	src=$(rs exec "$(eid web)" tail -1 /tmp/nc.log 2>/dev/null | sed -n 's/.* from \([^ ]*\).*/\1/p')
	xff=$(tr -d '\r' <"$B" | sed -n 's/^X-Forwarded-For: //p')
	NODE6=$(ip -6 -o addr show dev nextgen0 scope global 2>/dev/null | awk '{ split($4, a, "/"); print a[1]; exit }')
	echo "   the app, at [$WEBADDR]:8080, saw the request come from $src; the node's own address on the instances' network is $NODE6; X-Forwarded-For said $xff"
	t "the source address the app sees is the node's own, never the client's; the client's is in X-Forwarded-For" '[ -n "$NODE6" ] && case "$src" in *"$NODE6"*) true ;; *) false ;; esac && [ "$xff" = "$ADDR" ]'
	t "the gateway logged one line for the sign-in: the route and the subject" '[ "$(gwlog | grep -c "signed in: home/web: test-person-1$")" = 1 ]'

	echo "== 3. forged identity headers (threat 5)"
	FORGED=(-H 'X-Nextgen-User: forged1' -H 'x-nextgen-user: forged2' -H 'X_Nextgen_User: forged3' -H 'X-Nextgen_User: forged4'
		-H 'X-Nextgen-Subject: forged5' -H 'x_nextgen_groups: forged6' -H 'X-NEXTGEN-EMAIL: forged7' -H 'X-Nextgen-Issuer: forged8'
		-H 'X-Nextgen-Anything: forged9' -H 'Remote-User: forged10' -H 'Remote_User: forged11' -H 'REMOTE_GROUPS: forged12'
		-H 'X-Forwarded-User: forged13' -H 'X_Forwarded_User: forged14' -H 'X-Forwarded-Email: forged15' -H 'x_forwarded_groups: forged16'
		-H 'X-Auth-Request-User: forged17' -H 'X_Auth_Request_Email: forged18' -H 'X-Auth-Request-Anything: forged19'
		-H 'X_Remote_User: forged20' -H 'X_WEBAUTH_USER: forged21' -H 'X-Webauth-Role: forged22' -H 'X-Nextgen-User: forged23'
		-H 'X-Forwarded-Preferred-Username: forged24' -H 'X_Forwarded_Access_Token: forged25' -H 'Remote-Name: forged26' -H 'Remote_Email: forged27')
	for proto in --http1.1 --http2; do
		req -b "$JA" $proto "${FORGED[@]}" "https://$R1/"
		t "signed-in route, ${proto#--}: 27 forged headers in every spelling; the app sees none, and the gateway's own once each" '[ "$CODE" = 200 ] && ! saw forged && [ "$(grep -ci "^x[-_]nextgen[-_]user:" "$B")" = 1 ] && sawline "X-Nextgen-User: test-person-1" && [ "$(grep -ci "nextgen[-_]" "$B")" = 5 ]'
		req $proto "${FORGED[@]}" -H "Cookie: __Host-nextgen-sign-in=$COOKIE1" "https://$PUB/"
		t "public route, ${proto#--}: the same headers; the app sees none, no identity header at all, and no gateway cookie" '[ "$CODE" = 200 ] && saw "^app: pub" && ! saw forged && ! saw nextgen'
	done

	echo "== 4. a second route's host; a public route (threats 2 and 3)"
	tk=$(tokens)
	req -b "$JA" "https://$R2/"
	t "the first host's cookie is not sent to the second host, which answers 401" '[ "$CODE" = 401 ]'
	signin "$JA" "https://$R2/two"
	t "the second host signs the same browser in through the hand-over, with one more code redeemed" '[ "$CODE" = 303 ] && [ "$FINAL" = "https://$R2/two" ] && [ "$(tokens)" = $((tk + 1)) ]'
	COOKIE2=$(cookie "$JA" $R2 __Host-nextgen-sign-in)
	req -b "$JA" "https://$R2/two"
	t "each host has its own cookie, and the second app received the person's headers" '[ -n "$COOKIE2" ] && [ "$COOKIE1" != "$COOKIE2" ] && [ "$CODE" = 200 ] && saw "^app: other" && sawline "X-Nextgen-User: test-person-1"'
	n2=$(reqs 2)
	req -H "Cookie: __Host-nextgen-sign-in=$COOKIE1" "https://$R2/"
	c1=$CODE
	req -H "Cookie: __Host-nextgen-sign-in=$COOKIE2" "https://$R1/"
	t "one route's cookie presented by hand to the other counts as no cookie, both ways: 401, and the app receives nothing" '[ "$c1" = 401 ] && [ "$CODE" = 401 ] && [ "$(reqs 2)" = "$n2" ]'
	req "https://$PUB/open"
	t "the public route is unaffected: 200 with no cookie, no redirect, no identity header" '[ "$CODE" = 200 ] && saw "^app: pub" && ! saw nextgen && [ -z "$(hdr set-cookie)" ]'

	echo "== 5. replays, redirects, plain HTTP, tampered cookies (threats 1, 6, 7, 8, 10)"
	tk=$(tokens)
	req "$CB1"
	t "the same callback address a second time: 400, and no call to the provider" '[ "$CODE" = 400 ] && [ -z "$(loc)" ] && [ "$(tokens)" = "$tk" ]'
	req "https://$S/.nextgen/sign-in/callback?code=abc&state=v1.1.$(head -c 120 /dev/urandom | base64 | tr -d '\n=' | tr '+/' '-_')"
	t "a state the gateway did not issue: 400, no call" '[ "$CODE" = 400 ] && [ "$(tokens)" = "$tk" ]'
	newjar b
	start "$J" "https://$R1/" && authz "$AUTH"
	st=$(param "$CB" state)
	flip=$(printf %s "$st" | awk '{m=int(length($0)/2); c=substr($0,m,1); r=(c=="A")?"B":"A"; print substr($0,1,m-1) r substr($0,m+1)}')
	req "https://$S/.nextgen/sign-in/callback?code=$(param "$CB" code)&state=$flip"
	t "a real state with one character changed: 400, no call" '[ "$CODE" = 400 ] && [ "$(tokens)" = "$tk" ]'
	callback "$CB"
	DONEB=$DONE JB=$W/jar.b
	newjar d
	req -b "$J" -c "$J" "$DONEB"
	t "a ticket presented by a browser that did not start it: 400, no cookie" '[ "$CODE" = 400 ] && grep -q "this sign-in was not started in this browser" "$B" && [ -z "$(setc __Host-nextgen-sign-in)" ]'
	req -b "$JB" "https://$R2/.nextgen/sign-in/done?t=$(param "$DONEB" t)"
	t "a ticket for route web sent to route other's done path: 400" '[ "$CODE" = 400 ]'
	finish "$JB" "$DONEB"
	t "the browser that started it then finishes with the same ticket" '[ "$CODE" = 303 ] && [ -n "$(cookie "$JB" $R1 __Host-nextgen-sign-in)" ]'
	for p in '//evil.example/x' '/%5Cevil.example' '/x?next=https://evil.example/&rd=//evil.example'; do
		newjar g
		signin "$J" "https://$R1$p" --path-as-is
		t "a sign-in started at $p ends on the route's own host" '[ "$CODE" = 303 ] && case "$FINAL" in "https://$R1/"*) true;; *) false;; esac && ! printf %s "$FINAL" | grep -q "^https://$R1[^/]" && ! printf %s "$FINAL" | grep -qF "\\"'
	done
	req -H 'Accept: text/html' "http://$R1/x?y=1"
	t "a page load over http gets 308 to https, and no cookie" '[ "$CODE" = 308 ] && [ "$(loc)" = "https://$R1/x?y=1" ] && [ -z "$(hdr set-cookie)" ]'
	bad() { req -H "Cookie: __Host-nextgen-sign-in=$1" "https://$R1/"; [ "$CODE" = 401 ]; }
	mid=$(printf %s "$COOKIE1" | awk '{m=int(length($0)/2); c=substr($0,m,1); r=(c=="A")?"B":"A"; print substr($0,1,m-1) r substr($0,m+1)}')
	t "a cookie with one character changed, cut short, or with a ticket's value: 401 each; the untouched one still opens" 'bad "$mid" && bad "${COOKIE1%????????}" && bad "$(param "$DONE1" t)" && req -b "$JA" "https://$R1/" && [ "$CODE" = 200 ]'
	for p in / /x /.nextgen/ /.nextgen/sign-in/done /.nextgen/sign-out; do
		req "https://$S$p"
		[ "$CODE" = 404 ] || break
	done
	t "the sign-in host answers 404 on every path but the callback" '[ "$CODE" = 404 ]'

	n0=$(reqs 1) n3=$(reqs 3)
	req -b "$JA" --http1.1 -H 'Connection: Upgrade, HTTP2-Settings' -H 'Upgrade: h2c' -H 'HTTP2-Settings: AAMAAABkAAQAAP__' "https://$R1/"
	c1=$CODE
	req --http1.1 -H 'Connection: Upgrade, HTTP2-Settings' -H 'Upgrade: h2c' -H 'HTTP2-Settings: AAMAAABkAAQAAP__' "https://$PUB/"
	t "an upgrade to HTTP/2 over clear text (h2c) is refused with 400, on the signed-in route with a cookie and on the public route, and the apps receive nothing" '[ "$c1" = 400 ] && [ "$CODE" = 400 ] && [ "$(reqs 1)" = "$n0" ] && [ "$(reqs 3)" = "$n3" ]'
	newjar s1
	start "$J" "https://$R1/" && authz "$AUTH"
	req "https://$S/.nextgen/sign-in/callback?state=$(param "$CB" state)"
	c1=$CODE
	callback "$CB"
	c2=$CODE
	req "$CB"
	t "a callback with a real state and no code uses nothing up (400); the real code then works once (303) and never twice (400)" '[ "$c1" = 400 ] && [ "$c2" = 303 ] && [ "$CODE" = 400 ]'

	echo "== 6. a lying provider (threat 9, and each line of D5)"
	lies
	fault error
	newjar err
	start "$J" "https://$R1/" && authz "$AUTH"
	callback "$CB"
	fault none
	t "the provider sends an error back: a page with its code, never its description, and no ticket" '[ "$CBCODE" = 403 ] && grep -q "the identity provider refused the sign-in: access_denied" "$B" && ! grep -q DESCRIPTION-MARKER "$B" && [ -z "$DONE" ]'

	echo "== 7. the node's rules: who reaches the app, and where the gateway's user may go (threat 11)"
	t "an instance with no declared call cannot reach the app at its address" '! rs exec "$(eid stranger)" wget -q -T 2 -O /dev/null "http://[$WEBADDR]:8080/"'
	out=$(rs exec "$(eid caller)" wget -q -T 3 -O - --header 'X-Nextgen-User: forged-by-caller' "http://[$WEBADDR]:8080/" 2>&1)
	t "an instance with a declared call reaches the app without the gateway, and the app receives the identity header that caller wrote: sign-in does not cover a declared caller, as the route's plan says" 'printf "%s\n" "$out" | tr -d "\r" | grep -qx "X-Nextgen-User: forged-by-caller"'
	GU=(setpriv --reuid nextgen-gw --regid nextgen-gw --clear-groups)
	t "the gateway's user reaches the provider's token endpoint" '"${GU[@]}" curl -s -m 3 -o /dev/null --cacert "$W/provider-root.pem" "$ISSUER/keys"'
	t "... and not the control plane on the same loopback address, which root reaches" 'curl -s -m 2 -o /dev/null http://127.0.0.1:7600/; r=$?; "${GU[@]}" curl -s -m 2 -o /dev/null http://127.0.0.1:7600/; g=$?; [ "$r" != 28 ] && [ "$r" != 7 ] && [ "$g" = 28 ]'
	drops() { nft list chain inet nextgen output | sed -n 's/.*counter packets \([0-9]*\).*drop.*/\1/p'; }
	d0=$(drops)
	"${GU[@]}" curl -sk -m 2 -o /dev/null "$TESTBED_ACME_DIRECTORY"
	a=$?
	d1=$(drops)
	"${GU[@]}" curl -s -m 2 -o /dev/null http://192.0.2.1/
	b=$?
	t "... nor the test bed's authority on loopback, nor an address outside the node: each attempt is dropped by the node's rule, whose counter rises" '[ "$a" != 0 ] && [ "$b" != 0 ] && [ "$d1" -gt "$d0" ] && [ "$(drops)" -gt "$d1" ]'
	echo "   the rule's sets: $(nft list set inet nextgen provider4 | grep elements | tr -s ' \t' ' ');$(nft list set inet nextgen provider6 | grep elements | tr -s ' \t' ' ')"
	t "the provider sets hold the token endpoint's addresses with its one port, and nothing else" '[ "$(nft -j list set inet nextgen provider4 | grep -o "\"concat\"" | wc -l)" = 1 ] && nft list set inet nextgen provider4 | grep -q "127.0.0.1 . $PP" && ! nft list set inet nextgen provider6 | grep "elements" | grep -v "::1 . $PP"'

	echo "== 8. restarts: the agent killed, the gateway restarted, the server restarted"
	newjar r1
	start "$J" "https://$R1/kill"
	apid=$(systemctl show -p MainPID --value nextgen-agent)
	tk0=$(date '+%Y-%m-%d %H:%M:%S')
	kill -9 "$apid"
	authz "$AUTH" && callback "$CB" && finish "$J" "$DONE"
	t "the agent killed with kill -9 between the start and the callback: the sign-in completes" '[ "$CODE" = 303 ] && [ "$FINAL" = "https://$R1/kill" ]'
	t "across the kill, the new agent's start and its first assignment (10 s), a person signed in before is never refused" '[ "$(steady 10 -b "$JA" "https://$R1/")" = 0 ] && [ "$(systemctl show -p MainPID --value nextgen-agent)" != "$apid" ] && journalctl -u nextgen-agent --since "$tk0" --no-pager -o cat | grep -q "^took back"'
	newjar r2
	start "$J" "https://$R1/gw" && authz "$AUTH"
	gpid=$(systemctl show -p MainPID --value nextgen-gateway)
	systemctl restart nextgen-gateway
	until_code 20 200 "https://$PUB/"
	callback "$CB" && finish "$J" "$DONE"
	t "the gateway restarted between the provider and the callback: the sign-in completes at the new process" '[ "$CODE" = 303 ] && [ "$FINAL" = "https://$R1/gw" ] && [ "$(systemctl show -p MainPID --value nextgen-gateway)" != "$gpid" ]'
	req -b "$JA" "https://$R1/"
	c1=$CODE
	req -b "$JA" "https://$R2/two"
	t "people signed in before the gateway's restart stay signed in, on both hosts: its keys come from the agent again, never from disk" '[ "$c1" = 200 ] && [ "$CODE" = 200 ]'
	systemctl restart nextgen-server
	t "the server restarted: for 10 s after, a person signed in is never refused" '[ "$(steady 10 -b "$JA" "https://$R1/")" = 0 ]'
	newjar r3
	signin "$J" "https://$R1/after"
	t "... and a new sign-in works" '[ "$CODE" = 303 ] && [ "$FINAL" = "https://$R1/after" ]'

	echo "== 9. sign-out"
	newjar out
	signin "$J" "https://$R1/"
	JO=$J
	req -b "$JO" -H 'Sec-Fetch-Site: cross-site' "https://$R1/.nextgen/sign-out"
	t "sign-out asked for by another site: 403, and the cookie is not cleared" '[ "$CODE" = 403 ] && [ -z "$(hdr set-cookie)" ]'
	req -b "$JO" -c "$JO" -H 'Sec-Fetch-Site: same-origin' "https://$R1/.nextgen/sign-out"
	c1=$CODE
	req -b "$JO" "https://$R1/"
	t "sign-out clears the cookie, and the browser then has no sign-in on that host; another host's is untouched" '[ "$c1" = 200 ] && [ "$CODE" = 401 ] && req -b "$JA" "https://$R2/two" && [ "$CODE" = 200 ]'

	echo "== 10. the sign-in key rotated by key_rotations, with signed_in_for at its shortest, 1m"
	newjar k0
	signin "$J" "https://$R1/"
	JK0=$J # a 12 h cookie, made before anything below
	n=$(gwlog | grep -c 'loaded:')
	idp 1m 0 || fail "the identity provider with signed_in_for 1m: $OUT"
	i=0
	until [ "$(gwlog | grep -c 'loaded:')" -gt "$n" ] || [ $i -gt 60 ]; do i=$((i + 1)); sleep 0.5; done
	newjar k1
	signin "$J" "https://$R1/"
	JK1=$J
	t "signed_in_for lowered to 1m reaches the gateway: a new sign-in's cookie has Max-Age=60" 'setc __Host-nextgen-sign-in | grep -q "; Max-Age=60; "'
	idp 1m 1 || fail "key_rotations raised: $OUT"
	i=0
	until [ "$(held)" = "2 keys held" ] || [ $i -gt 60 ]; do i=$((i + 1)); sleep 0.5; done
	TR=$(date +%s)
	t "key_rotations raised by one: the gateway holds two keys" '[ "$(held)" = "2 keys held" ]'
	req -b "$JK0" "https://$R1/"
	c1=$CODE
	req -b "$JK1" "https://$R1/"
	t "cookies sealed before the rotation still open: the 12 h one and the 1 min one" '[ "$c1" = 200 ] && [ "$CODE" = 200 ]'
	newjar k2
	signin "$J" "https://$R1/"
	t "a new sign-in is sealed under the new key" 'case "$(cookie "$J" $R1 __Host-nextgen-sign-in)" in v1.2.*) true;; *) false;; esac'
	i=0
	until [ "$(held)" = "1 keys held" ] || [ $i -gt 240 ]; do i=$((i + 1)); sleep 0.5; done
	gone=$(($(date +%s) - TR))
	t "one lifetime after the rotation the control plane stops sending the earlier key: the gateway holds one key ($gone s after the rotation)" '[ "$(held)" = "1 keys held" ] && [ "$gone" -ge 55 ]'
	req -b "$JK0" "https://$R1/"
	c1=$CODE
	req -b "$JK1" "https://$R1/"
	t "the cookies sealed before the rotation no longer open: the 12 h one because the key that sealed it is gone (its own expiry is hours away), the 1 min one for both reasons" '[ "$c1" = 401 ] && [ "$CODE" = 401 ]'
	idp 12h 1 || fail "the identity provider back at 12h: $OUT"
	sleep 3

	echo "== 11. the provider goes away"
	newjar p1
	signin "$J" "https://$R1/"
	JP=$J
	newjar p2
	start "$J" "https://$R1/" && authz "$AUTH"
	r0=$(refused 'exchange (connect)')
	kill "$PROV"
	wait "$PROV" 2>/dev/null
	callback "$CB"
	t "the provider gone before the code is redeemed: a plain error page, 502, no ticket, no cookie, logged as exchange (connect)" '[ "$CBCODE" = 502 ] && grep -q "sign-in failed: the identity provider did not redeem the sign-in code" "$B" && [ -z "$DONE" ] && [ -z "$(hdr set-cookie)" ] && [ "$(refused "exchange (connect)")" = $((r0 + 1)) ]'
	req -b "$JP" "https://$R1/"
	t "a person signed in before the provider went away stays signed in" '[ "$CODE" = 200 ] && sawline "X-Nextgen-User: test-person-1"'
	t "the identity provider gets a diagnosis within a minute" 'waitfor 60 "R0601" decisions --from 1.0 --target "$IDP" --kind diagnosis'
	echo "   $(printf '%s\n' "$OUT" | grep R0601 | tail -1 | cut -c1-260)"
	req -b "$JP" "https://$R1/"
	c1=$CODE
	newjar p3
	start "$J" "https://$R2/"
	t "with the diagnosis open the gateway keeps its settings: the person stays in, and a new page load is still sent to the provider's address, which does not answer" '[ "$c1" = 200 ] && [ "$CODE" = 302 ] && [ "${AUTH%%\?*}" = "$ISSUER/authorize" ]'

	echo "== 12. every Set-Cookie of the run, and where secrets are not (threats 10 and 12)"
	all=$(cat "$W"/hdr/*.h | tr -d '\r' | grep -i '^set-cookie:' | sort -u)
	t "every Set-Cookie the gateway sent ($(printf '%s\n' "$all" | wc -l | tr -d ' ') distinct) has a __Host- name, Path=/, HttpOnly, Secure, SameSite=Lax and no Domain" '[ -n "$all" ] && ! printf "%s\n" "$all" | grep -Ev "^[Ss]et-[Cc]ookie: __Host-nextgen-sign-in(-start)?=[A-Za-z0-9._-]*; Path=/; Max-Age=[0-9]+; HttpOnly; Secure; SameSite=Lax$"'
	t "no redirect in this whole run names another host than the routes', the sign-in host's and the provider's" '! cat "$W"/hdr/*.h | tr -d "\r" | grep -i "^location:" | grep -Ev "^[Ll]ocation: https://($R1|$R2|$S|$IDH:$PP)/"'
	t "every refusal the gateway logged gave a reason from the fixed list" '! gwlog | grep "sign-in refused:" | grep -Ev ": (state|used|route|exchange|alg|signature|iss|aud|time|nonce|sub|claim|size|browser|provider|busy)( \(.*\))?$"'
	# What must be nowhere: the client secret (as text, as base64, and as sent in the token
	# request), and one each of a code, a state, a ticket, a cookie and any token.
	{
		printf '%s\n' 'SECRET-MARKER'
		printf '%s' "$SECRET" | base64 | cut -c1-24
		printf '%s' "$CLIENT:$SECRET" | base64 | cut -c1-24
		param "$CB1" code
		param "$CB1" state
		param "$DONE1" t
		printf '%s\n' "$COOKIE1" "$COOKIE2"
	} >"$W/secret.pat"
	journalctl -u nextgen-server -u nextgen-agent -u nextgen-gateway --since "$T0" --no-pager -o cat >"$W/journal.txt"
	t "the three units' journals hold no client secret, code, state, ticket, cookie value or token" '[ -s "$W/journal.txt" ] && ! grep -qFf "$W/secret.pat" "$W/journal.txt" && ! grep -q "eyJ" "$W/journal.txt" && ! grep -q "ACCESS-TOKEN-MARKER" "$W/journal.txt"'
	hits=$(grep -rlFf "$W/secret.pat" /var/lib/nextgen /etc/nextgen /run/nextgen 2>/dev/null)
	t "the store, the agent's state on disk, /etc/nextgen and /run/nextgen hold none of them as text: the client secret is in the store only as the secrets provider keeps it${hits:+ (found in: $hits)}" '[ -z "$hits" ]'
	t "the agent's state on disk holds no sign-in settings at all: no file names a client secret or a gateway key" '! grep -rlE "client_secret|sign_ins|\"keys\"" /var/lib/nextgen/agent 2>/dev/null | grep -q .'
	procs=$(for p in /proc/[0-9]*; do tr '\0' '\n' <"$p/environ" 2>/dev/null; tr '\0' '\n' <"$p/cmdline" 2>/dev/null; done | grep -cFf "$W/secret.pat")
	t "no process's environment or command line holds any of them" '[ "$procs" = 0 ]'
	t "the provider's log holds paths only: no code and no secret" '! grep -qFf "$W/secret.pat" "$W/provider.log"'
	echo "   not searched for: the gateway's keys and the sign-in key themselves, which nothing outside the control plane and the two processes' memory can read to compare"

	node_down
	left=""
	for f in /etc/nextgen /var/lib/nextgen /usr/local/bin/nextgen /etc/systemd/system/nextgen-agent.service /run/nextgen/gateway.sock; do [ -e "$f" ] && left="$left $f"; done
	ip link show nextgen0 >/dev/null 2>&1 && left="$left nextgen0"
	nft list table inet nextgen >/dev/null 2>&1 && left="$left table-inet-nextgen"
	pgrep -f '/usr/local/bin/nextgen|oidc-provider' >/dev/null && left="$left a-process"
	t "the machine is left as it was found: no installation, no device, no rule table, no process${left:+ (left:$left)}" '[ -z "$left" ]'
	echo "== not shown here: everything that needs a real browser (the build log lists the steps for a person), a provider this project did not write, two gateways, and an address outside the node trying the app"
	echo "$PASSN passed, $FAILN failed, $SKIPN not shown, in $SECONDS s"
	[ "$FAILN" = 0 ]
	exit $?
fi

echo "== setup: a test provider, three apps and the gateway, all on loopback"
setup || { echo "FAIL setup"; exit 1; }
echo "   work directory $W; gateway as uid $("${ASGW[@]}" id -u)"

# ---- 1. A request with no sign-in -------------------------------------------------------
echo "== 1. no sign-in"
n0=$(reqs 1)
req "https://$R1/"
t "a request that is not a page load gets 401 and no redirect" '[ "$CODE" = 401 ] && [ -z "$(loc)" ] && grep -q "sign-in required: open https://$R1/ in a browser" "$B"'
t "the 401 carries no-store, no-referrer, nosniff and HSTS, and sets no cookie" '[ "$(hdr cache-control)" = no-store ] && [ "$(hdr referrer-policy)" = no-referrer ] && [ "$(hdr x-content-type-options)" = nosniff ] && [ "$(hdr strict-transport-security)" = "max-age=31536000" ] && [ -z "$(hdr set-cookie)" ]'
req -X POST -H 'Accept: text/html' -d a=b "https://$R1/form"
t "a POST that accepts text/html gets 401, not a redirect" '[ "$CODE" = 401 ]'
req -H 'Accept: text/html' -H 'Sec-Fetch-Mode: cors' "https://$R1/"
t "a fetch (Sec-Fetch-Mode: cors) that accepts text/html gets 401" '[ "$CODE" = 401 ]'
req --http1.1 "${WS[@]}" "https://$R1/ws"
t "a WebSocket upgrade with no cookie gets 401" '[ "$CODE" = 401 ]'
newjar a
start "$J" "https://$R1/some/path?q=1"
t "a page load gets 302 to the provider's authorization endpoint" '[ "$CODE" = 302 ] && [ "${AUTH%%\?*}" = "$ISSUER/authorize" ]'
t "... with response_type=code, the client, S256 PKCE, a state, a nonce and the callback on the sign-in host" '[ "$(param "$AUTH" response_type)" = code ] && [ "$(param "$AUTH" client_id)" = "$CLIENT" ] && [ "$(param "$AUTH" code_challenge_method)" = S256 ] && [ -n "$(param "$AUTH" state)" ] && [ -n "$(param "$AUTH" nonce)" ] && [ "$(param "$AUTH" code_challenge | wc -c)" -ge 43 ] && [ "$(param "$AUTH" redirect_uri)" = "https%3A%2F%2F$S%2F.nextgen%2Fsign-in%2Fcallback" ]'
t "... and nothing else: no prompt, no max_age" '! printf %s "$AUTH" | grep -Eq "[?&](prompt|max_age|login_hint)="'
c=$(setc __Host-nextgen-sign-in-start)
t "the start cookie: __Host- name, Path=/, Max-Age=600, HttpOnly, Secure, SameSite=Lax, no Domain" 'printf %s "$c" | grep -q "; Path=/; Max-Age=600; HttpOnly; Secure; SameSite=Lax$" && ! printf %s "$c" | grep -qi domain'
t "the app received none of these requests" '[ "$(reqs 1)" = "$n0" ]'

# ---- 2. A sign-in, and what the app receives ---------------------------------------------
echo "== 2. a test person signs in"
authz "$AUTH"
t "the provider sends the browser to the callback on the sign-in host with a code" '[ "${CB%%\?*}" = "https://$S/.nextgen/sign-in/callback" ] && [ -n "$(param "$CB" code)" ]'
CB1=$CB
callback "$CB"
t "the callback answers 303 to the route's host with a ticket, and sets no cookie on the sign-in host" '[ "$CODE" = 303 ] && [ "${DONE%%\?*}" = "https://$R1/.nextgen/sign-in/done" ] && [ -n "$(param "$DONE" t)" ] && [ -z "$(hdr set-cookie)" ]'
DONE1=$DONE
finish "$J" "$DONE"
t "the hand-over answers 303 to the path first asked for, query included" '[ "$CODE" = 303 ] && [ "$FINAL" = "https://$R1/some/path?q=1" ]'
c=$(setc __Host-nextgen-sign-in)
t "the sign-in cookie: __Host- name, Path=/, Max-Age=43200 (12 h), HttpOnly, Secure, SameSite=Lax, no Domain" 'printf %s "$c" | grep -q "; Path=/; Max-Age=43200; HttpOnly; Secure; SameSite=Lax$" && ! printf %s "$c" | grep -qi domain'
t "the start cookie is cleared with the same attributes" 'setc __Host-nextgen-sign-in-start | grep -q "^__Host-nextgen-sign-in-start=; Path=/; Max-Age=0; HttpOnly; Secure; SameSite=Lax$"'
JA=$J
COOKIE1=$(cookie "$JA" $R1 __Host-nextgen-sign-in)
req -b "$JA" "$FINAL"
t "the page then loads: 200 from the app, at the same path" '[ "$CODE" = 200 ] && saw "^GET /some/path?q=1 HTTP/1.1" && saw "^app: web"'
t "the app received X-Nextgen-User, -Subject, -Issuer, -Email and -Groups with the test person's values" 'sawline "X-Nextgen-User: test-person-1" && sawline "X-Nextgen-Subject: test-person-1" && sawline "X-Nextgen-Issuer: $ISSUER" && sawline "X-Nextgen-Email: tester@example.test" && sawline "X-Nextgen-Groups: family,admins"'
t "the app received no cookie of the gateway's" '! saw "__Host-nextgen"'
echo "   the app saw the request come from: $(grep '^remote:' "$B" | cut -d' ' -f2)"
req -H "Cookie: mine=1; __Host-nextgen-sign-in=$COOKIE1; __HOST-NEXTGEN-other=x; theirs=2" "https://$R1/"
t "the app's own cookies pass, and only the gateway's are removed from the Cookie header" '[ "$CODE" = 200 ] && sawline "Cookie: mine=1; theirs=2"'
req -b "$JA" --http2 "https://$R1/"
h2=$(head -1 "$H" | tr -d '\r ')
req -b "$JA" --http1.1 "https://$R1/"
t "the same over HTTP/2 and over HTTP/1.1" '[ "$h2" = "HTTP/2200" ] && head -1 "$H" | grep -q "^HTTP/1.1 200" && sawline "X-Nextgen-User: test-person-1"'
t "the gateway logged one line for the sign-in: the route and the subject" '[ "$(gwlog | grep -c "^gateway: signed in: web: test-person-1$")" = 1 ]'

# ---- 3. Forged identity headers ----------------------------------------------------------
echo "== 3. forged identity headers (threat 5)"
FORGED=(-H 'X-Nextgen-User: forged1' -H 'x-nextgen-user: forged2' -H 'X_Nextgen_User: forged3' -H 'X-Nextgen_User: forged4'
	-H 'X-Nextgen-Subject: forged5' -H 'x_nextgen_groups: forged6' -H 'X-NEXTGEN-EMAIL: forged7' -H 'X-Nextgen-Issuer: forged8'
	-H 'X-Nextgen-Anything: forged9' -H 'Remote-User: forged10' -H 'Remote_User: forged11' -H 'REMOTE_GROUPS: forged12'
	-H 'X-Forwarded-User: forged13' -H 'X_Forwarded_User: forged14' -H 'X-Forwarded-Email: forged15' -H 'x_forwarded_groups: forged16'
	-H 'X-Auth-Request-User: forged17' -H 'X_Auth_Request_Email: forged18' -H 'X-Auth-Request-Anything: forged19'
	-H 'X_Remote_User: forged20' -H 'X_WEBAUTH_USER: forged21' -H 'X-Webauth-Role: forged22' -H 'X-Nextgen-User: forged23'
	-H 'X-Forwarded-Preferred-Username: forged24' -H 'X_Forwarded_Access_Token: forged25' -H 'Remote-Name: forged26' -H 'Remote_Email: forged27')
for proto in --http1.1 --http2; do
	req -b "$JA" $proto "${FORGED[@]}" "https://$R1/"
	t "signed-in route, ${proto#--}: 27 forged headers in every spelling; the app sees none, and the gateway's own once each" '[ "$CODE" = 200 ] && ! saw forged && [ "$(grep -ci "^x[-_]nextgen[-_]user:" "$B")" = 1 ] && sawline "X-Nextgen-User: test-person-1" && [ "$(grep -ci "nextgen[-_]" "$B")" = 5 ]'
	req $proto "${FORGED[@]}" -H "Cookie: __Host-nextgen-sign-in=$COOKIE1" "https://$PUB/"
	t "public route, ${proto#--}: the same headers; the app sees none, no identity header at all, and no gateway cookie" '[ "$CODE" = 200 ] && saw "^app: pub" && ! saw forged && ! saw nextgen'
done
req -b "$JA" --http1.1 -H 'Connection: close, X-Nextgen-User, X-Nextgen-Subject' "https://$R1/"
t "a Connection header that names X-Nextgen-User does not remove the gateway's" 'sawline "X-Nextgen-User: test-person-1" && sawline "X-Nextgen-Subject: test-person-1"'
out=$(printf 'GET / HTTP/1.1\r\nHost: %s\r\nCookie: __Host-nextgen-sign-in=%s\r\nX-Nextgen-User : forged\r\nConnection: close\r\n\r\n' "$R1" "$COOKIE1" | openssl s_client -quiet -connect 127.0.0.1:$GWS -servername $R1 -CAfile "$W/roots.pem" 2>/dev/null | tr -d '\r')
t "a header name with a space before the colon is refused whole: 400" 'printf %s "$out" | head -1 | grep -q "^HTTP/1.1 400" && ! printf %s "$out" | grep -q "^app:"'
out=$(printf 'GET / HTTP/1.1\r\nHost: %s\r\nCookie: __Host-nextgen-sign-in=%s\r\nAccept: x\r\n X-Nextgen-User: forged\r\nConnection: close\r\n\r\n' "$R1" "$COOKIE1" | openssl s_client -quiet -connect 127.0.0.1:$GWS -servername $R1 -CAfile "$W/roots.pem" 2>/dev/null | tr -d '\r')
t "a header line that starts with a space is folded into the header before it, never a header of its own" 'printf %s "$out" | grep -q "^X-Nextgen-User: test-person-1$" && [ "$(printf %s "$out" | grep -ci "^x-nextgen-user:")" = 1 ]'

# ---- 4. A second route's host -------------------------------------------------------------
echo "== 4. a second route's host, and one route's cookie on another (threats 2 and 3)"
tk=$(tokens)
req -b "$JA" "https://$R2/"
t "the first host's cookie is not sent to the second host, which answers 401" '[ "$CODE" = 401 ]'
signin "$JA" "https://$R2/two"
t "the second host signs the same browser in through the hand-over, with one more code redeemed" '[ "$CODE" = 303 ] && [ "$FINAL" = "https://$R2/two" ] && [ "$(tokens)" = $((tk + 1)) ]'
COOKIE2=$(cookie "$JA" $R2 __Host-nextgen-sign-in)
t "each host has its own cookie, and they differ" '[ -n "$COOKIE1" ] && [ -n "$COOKIE2" ] && [ "$COOKIE1" != "$COOKIE2" ]'
req -b "$JA" "https://$R2/two"
t "the second app received the person's headers and no gateway cookie" '[ "$CODE" = 200 ] && saw "^app: other" && sawline "X-Nextgen-User: test-person-1" && ! saw "__Host-nextgen"'
n2=$(reqs 2)
req -H "Cookie: __Host-nextgen-sign-in=$COOKIE1" "https://$R2/"
t "route web's cookie presented by hand to route other counts as no cookie: 401, and the app receives nothing" '[ "$CODE" = 401 ] && [ "$(reqs 2)" = "$n2" ]'
req -H "Cookie: __Host-nextgen-sign-in=$COOKIE2" "https://$R1/"
t "and route other's cookie on route web: 401" '[ "$CODE" = 401 ]'
req -b "$JA" "https://$R1/set-cookie"
t "an app's Set-Cookie under the gateway's names is removed, in three spellings; its own cookie passes" '[ "$CODE" = 200 ] && [ "$(hdr set-cookie)" = "app=kept; Path=/" ]'

# ---- 5. Replays ---------------------------------------------------------------------------
echo "== 5. replays: a code, a state, a ticket (threats 6, 7, 8)"
tk=$(tokens)
req "$CB1"
t "the same callback address a second time: 400, and no call to the provider" '[ "$CODE" = 400 ] && [ -z "$(loc)" ] && [ "$(tokens)" = "$tk" ]'
st=$(param "$CB1" state)
req "https://$S/.nextgen/sign-in/callback?code=$(param "$CB1" code)&state=$(printf %s "$st" | sed 's/\(.\{40\}\)/\1%0A/')"
t "the used state respelt with a line feed inside it: 400, no call" '[ "$CODE" = 400 ] && [ "$(tokens)" = "$tk" ]'
req "https://$S/.nextgen/sign-in/callback?code=abc&state=v1.1.$(head -c 120 /dev/urandom | base64 | tr -d '\n=' | tr '+/' '-_')"
t "a state the gateway did not issue (random): 400, no call" '[ "$CODE" = 400 ] && [ "$(tokens)" = "$tk" ]'
req "https://$S/.nextgen/sign-in/callback?code=abc"
t "a callback with no state: 400, no call" '[ "$CODE" = 400 ] && [ "$(tokens)" = "$tk" ]'
newjar b
start "$J" "https://$R1/" && authz "$AUTH"
CBB=$CB
st=$(param "$CB" state)
flip=$(printf %s "$st" | awk '{m=int(length($0)/2); c=substr($0,m,1); r=(c=="A")?"B":"A"; print substr($0,1,m-1) r substr($0,m+1)}')
req "https://$S/.nextgen/sign-in/callback?code=$(param "$CB" code)&state=$flip"
t "a real state with one character changed: 400, no call" '[ "$CODE" = 400 ] && [ "$(tokens)" = "$tk" ]'
last=$(printf %s "$st" | awk '{c=substr($0,length($0),1); r=(c=="A")?"B":"A"; print substr($0,1,length($0)-1) r}')
req "https://$S/.nextgen/sign-in/callback?code=$(param "$CB" code)&state=$last"
t "a real state with its last character changed: 400, no call" '[ "$CODE" = 400 ] && [ "$(tokens)" = "$tk" ]'
old=$SI_KEYS
SI_KEYS="{\"id\":\"1\",\"key\":\"$K3\"}"; reconf
newjar c
start "$J" "https://$R1/" && authz "$AUTH"
CBX=$CB
SI_KEYS=$old; reconf
req "$CBX"
t "a state sealed under another gateway key, with the same key id: 400, no call" '[ "$CODE" = 400 ] && [ "$(tokens)" = "$tk" ]'
callback "$CBB" # jar b's untouched state still works after all of that
t "the untouched state then works once" '[ "$CODE" = 303 ]'
DONEB=$DONE JB=$W/jar.b
newjar d
req -b "$J" -c "$J" "$DONEB"
t "its ticket presented by a browser that did not start it: 400, not started in this browser, no cookie" '[ "$CODE" = 400 ] && grep -q "this sign-in was not started in this browser" "$B" && [ -z "$(setc __Host-nextgen-sign-in)" ]'
start "$J" "https://$R1/"
req -b "$J" -c "$J" "$DONEB"
t "... and by a browser with a start cookie of its own on that host: 400, no cookie" '[ "$CODE" = 400 ] && [ -z "$(setc __Host-nextgen-sign-in)" ]'
req -b "$JB" "https://$R2/.nextgen/sign-in/done?t=$(param "$DONEB" t)"
t "a ticket for route web sent to route other's done path: 400" '[ "$CODE" = 400 ]'
req -b "$JB" "https://$R1/.nextgen/sign-in/done?t=$(param "$DONE1" t)x"
t "a ticket with a character added: 400" '[ "$CODE" = 400 ]'
finish "$JB" "$DONEB"
t "the browser that started it then finishes with the same ticket" '[ "$CODE" = 303 ] && [ -n "$(cookie "$JB" $R1 __Host-nextgen-sign-in)" ]'
req -b "$JB" -c "$JB" "$DONEB"
t "the ticket again in that browser, now signed in: 303 to / on the host, and no new cookie" '[ "$CODE" = 303 ] && [ "$(loc)" = "https://$R1/" ] && [ -z "$(hdr set-cookie)" ]'
stops=$(gwlog | grep -c "^gateway: stopping")
gwrestart
t "the gateway restarts (one process stopped, a new one serves), and the earlier cookie still opens" '[ "$(gwlog | grep -c "^gateway: stopping")" = $((stops + 1)) ] && req -b "$JA" "https://$R1/" && [ "$CODE" = 200 ]'
tk=$(tokens)
req "$CB1"
t "after the restart the first callback address is refused by the provider instead: 502, one call, no ticket" '[ "$CODE" = 502 ] && [ -z "$(loc)" ] && [ "$(tokens)" = $((tk + 1)) ]'

# ---- 6. Steering a code across routes -----------------------------------------------------
echo "== 6. a code steered from one route to another (threat 4)"
steer() { # two browsers start, one on each route; the code is asked for with B's state and A's challenge and nonce
	newjar e; start "$J" "https://$R1/"; A=$AUTH
	newjar f; start "$J" "https://$R2/"; Bq=$AUTH
	authz "$ISSUER/authorize?response_type=code&client_id=$CLIENT&redirect_uri=$(param "$A" redirect_uri)&scope=openid&state=$(param "$Bq" state)&nonce=$(param "$A" nonce)&code_challenge=$(param "$A" code_challenge)&code_challenge_method=S256"
	callback "$CB"
}
steer
t "the callback fails at the code exchange (the state's verifier is not the code's): 502, no ticket for any route" '[ "$CBCODE" = 502 ] && [ -z "$DONE" ]'
fault no-pkce
r0=$(refused nonce)
steer
fault none
t "with a provider that does not check PKCE, the gateway's own nonce check refuses it: 403, reason nonce, no ticket" '[ "$CBCODE" = 403 ] && [ -z "$DONE" ] && [ "$(refused nonce)" = $((r0 + 1)) ]'

# ---- 7. Open redirects --------------------------------------------------------------------
echo "== 7. open redirects (threat 1)"
for p in '//evil.example/x' '/%5Cevil.example' '/\evil.example' '/%2F%2Fevil.example' '/x?next=https://evil.example/&rd=//evil.example'; do
	newjar g
	signin "$J" "https://$R1$p" --path-as-is
	t "a sign-in started at $p ends on the route's own host" '[ "$CODE" = 303 ] && case "$FINAL" in "https://$R1/"*) true;; *) false;; esac && ! printf %s "$FINAL" | grep -q "^https://$R1[^/]" && ! printf %s "$FINAL" | grep -qF "\\"'
done
newjar h
start "$J" "https://$R1/" -H 'X-Forwarded-Host: evil.example' -H 'X-Forwarded-Proto: http' -H 'Forwarded: host=evil.example'
t "X-Forwarded-Host and Forwarded on the start change nothing: the redirect URI is still the sign-in host's" '[ "$(param "$AUTH" redirect_uri)" = "https%3A%2F%2F$S%2F.nextgen%2Fsign-in%2Fcallback" ]'
authz "$AUTH"
callback "$CB&rd=https://evil.example/&redirect_uri=https://evil.example/&return_to=//evil.example&next=https://evil.example/"
t "redirect parameters on the callback are ignored: it still answers 303 to the route's done path" '[ "$CODE" = 303 ] && [ "${DONE%%\?*}" = "https://$R1/.nextgen/sign-in/done" ] && ! printf %s "$DONE" | grep -q evil'
finish "$J" "$DONE&rd=https://evil.example/&redirect_uri=https://evil.example/&return=//evil.example&next=https://evil.example/"
t "redirect parameters on the done path are ignored: 303 to the path first asked for" '[ "$CODE" = 303 ] && [ "$FINAL" = "https://$R1/" ]'
req -b "$J" "https://$R1/.nextgen/sign-out?rd=https://evil.example/&redirect_uri=https://evil.example/&post_logout_redirect_uri=https://evil.example/&next=//evil.example"
t "redirect parameters on sign-out are ignored: a plain page, no redirect" '[ "$CODE" = 200 ] && [ -z "$(loc)" ] && ! grep -q evil "$B"'
newjar i
start "$J" "https://$R1/"
req "$(printf %s "$AUTH" | sed 's#redirect_uri=[^&]*#redirect_uri=https%3A%2F%2Fevil.example%2Fcb#')"
t "a hand-edited redirect_uri is refused by the provider with no redirect, so no code leaves" '[ "$CODE" = 400 ] && [ -z "$(loc)" ]'
t "no redirect in this whole run names another host than the routes', the sign-in host's and the provider's" '! cat "$W"/hdr/*.h | tr -d "\r" | grep -i "^location:" | grep -Ev "^[Ll]ocation: https://($R1|$R2|$S|$IDH:$PP)/"'

# ---- 8. Plain HTTP ------------------------------------------------------------------------
echo "== 8. plain HTTP (threat 10)"
req -H 'Accept: text/html' "http://$R1/x?y=1"
t "a page load over http gets 308 to https, and no cookie" '[ "$CODE" = 308 ] && [ "$(loc)" = "https://$R1/x?y=1" ] && [ -z "$(hdr set-cookie)" ]'
tk=$(tokens)
req "http://$S/.nextgen/sign-in/callback?code=x&state=y"
t "the callback over http gets 308 to https; nothing is processed and no call is made" '[ "$CODE" = 308 ] && [ "$(loc)" = "https://$S/.nextgen/sign-in/callback?code=x&state=y" ] && [ -z "$(hdr set-cookie)" ] && [ "$(tokens)" = "$tk" ]'
for f in SI_TOKEN SI_AUTHZ; do
	eval "old=\$$f"
	eval "$f=http://$IDH:$PP/x"; reconf
	n0=$(reqs 1)
	req -b "$JA" -H 'Accept: text/html' "https://$R1/"
	t "settings with an http:// ${f#SI_} endpoint are refused whole: the signed-in route answers 503, cookie or not, and the app receives nothing" '[ "$CODE" = 503 ] && grep -q "sign-in is not ready" "$B" && [ "$(reqs 1)" = "$n0" ]'
	eval "$f=\$old"; reconf
	eval "$f=https://elsewhere.example.test:$PP/x"; reconf
	req -b "$JA" -H 'Accept: text/html' "https://$R1/"
	t "settings with a ${f#SI_} endpoint off the issuer's origin are refused whole: 503" '[ "$CODE" = 503 ] && grep -q "sign-in is not ready" "$B" && gwlog | tail -3 | grep -q "endpoint is not on the issuer.s origin"'
	eval "$f=\$old"; reconf
done

# ---- 9. A lying provider ------------------------------------------------------------------
echo "== 9. a lying provider (threat 9, and each line of D5)"
# lie FAULT STATUS REASON: one sign-in attempt under one lie.
lies
fault error
newjar err
start "$J" "https://$R1/" && authz "$AUTH"
callback "$CB"
fault none
t "the provider sends an error back: a page with its code, never its description, and no ticket" '[ "$CBCODE" = 403 ] && grep -q "the identity provider refused the sign-in: access_denied" "$B" && ! grep -q DESCRIPTION-MARKER "$B" && [ -z "$DONE" ]'
fault reuse-code
newjar reuse
start "$J" "https://$R1/" && authz "$AUTH"
tk=$(tokens)
callback "$CB"; first=$CBCODE
req "$CB"
fault none
t "a provider that redeems a code twice: the gateway's own list refuses the second callback, with one call made" '[ "$first" = 303 ] && [ "$CODE" = 400 ] && [ "$(tokens)" = $((tk + 1)) ]'
old=$SI_SECRET; SI_SECRET=wrong; reconf
newjar ws
start "$J" "https://$R1/" && authz "$AUTH"; callback "$CB"
SI_SECRET=$old; reconf
t "a wrong client secret: the exchange fails, 502, no ticket" '[ "$CBCODE" = 502 ] && [ -z "$DONE" ]'
old=$SI_CA; SI_CA=$W/ca.pem; reconf
r0=$(refused 'exchange (certificate)')
newjar wc
start "$J" "https://$R1/" && authz "$AUTH"; callback "$CB"
SI_CA=$old; reconf
t "a token endpoint whose certificate is not under the system's roots or ca_pem: 502, logged as certificate" '[ "$CBCODE" = 502 ] && [ "$(refused "exchange (certificate)")" = $((r0 + 1)) ]'
old=$SI_ADDRS; SI_ADDRS=''; reconf
r0=$(refused 'exchange (connect)')
newjar na
start "$J" "https://$R1/" && authz "$AUTH"; callback "$CB"
req -b "$JA" "https://$R1/"
SI_ADDRS=$old; reconf
t "with no address for the token endpoint (the agent could not resolve it): a new sign-in fails, 502, and a sign-in already made still opens" '[ "$CBCODE" = 502 ] && [ "$(refused "exchange (connect)")" = $((r0 + 1)) ] && [ "$CODE" = 200 ]'
old=$SI_ALGS; SI_ALGS='"RS256"'; reconf
req -b "$JA" -H 'Accept: text/html' "https://$R1/"
SI_ALGS=$old; reconf
t "settings that allow only RS256 while the provider's one key says it is for ES384: no key is usable, and the settings are refused whole, 503" '[ "$CODE" = 503 ] && grep -q "sign-in is not ready" "$B" && gwlog | grep -q "jwks: no public signing key"'
old=$SI_ALGS; SI_ALGS='"none","HS256"'; reconf
req -b "$JA" "https://$R1/"
SI_ALGS=$old; reconf
t "settings that allow only none and HS256 are refused whole: 503" '[ "$CODE" = 503 ]'
fault no-kid
newjar nk; signin "$J" "https://$R1/"; fault none
t "a token with no kid is accepted, because the key set holds exactly one key" '[ "$CODE" = 303 ]'
fault email-unverified
newjar eu; signin "$J" "https://$R1/"; fault none
req -b "$J" "https://$R1/"
t "an unverified email signs in, and the app receives no X-Nextgen-Email" '[ "$CODE" = 200 ] && sawline "X-Nextgen-User: test-person-1" && ! saw "x-nextgen-email"'
SI_NAME=email; reconf
fault email-unverified
r0=$(refused claim)
newjar en; start "$J" "https://$R1/" && authz "$AUTH"; callback "$CB"; fault none
t "name_claim email with an unverified email: refused, 403, with a page that names the claim" '[ "$CBCODE" = 403 ] && grep -q "no usable email claim" "$B" && [ "$(refused claim)" = $((r0 + 1)) ]'
newjar en2; signin "$J" "https://$R1/"; req -b "$J" "https://$R1/"
t "name_claim email with a verified one: X-Nextgen-User is the email, X-Nextgen-Subject still the subject" 'sawline "X-Nextgen-User: tester@example.test" && sawline "X-Nextgen-Subject: test-person-1"'
SI_NAME=preferred_username; reconf
newjar pu; signin "$J" "https://$R1/"; req -b "$J" "https://$R1/"
t "name_claim preferred_username: X-Nextgen-User is that name" 'sawline "X-Nextgen-User: tester" && sawline "X-Nextgen-Subject: test-person-1"'
SI_NAME=sub; reconf
prov "person?sub=test-person-2&email=two@example.test"
newjar p2; signin "$J" "https://$R1/"; req -b "$J" "https://$R1/"
prov "person?sub=test-person-1&username=tester&email=tester@example.test"
t "a second person in a second browser is that person to the app" 'sawline "X-Nextgen-User: test-person-2" && sawline "X-Nextgen-Email: two@example.test"'
req -b "$JA" "https://$R1/"
t "and the first browser is still the first person" 'sawline "X-Nextgen-User: test-person-1"'
SI_AUTH=post; reconf
newjar post; signin "$J" "https://$R1/"
SI_AUTH=basic; reconf
t "token_auth post, the secret in the body: a sign-in works (basic, with a secret of + % : & = and a space, is every other sign-in here)" '[ "$CODE" = 303 ]'
newjar clean; signin "$J" "https://$R1/"
t "with no lie, a clean sign-in works again" '[ "$CODE" = 303 ] && req -b "$J" "https://$R1/" && [ "$CODE" = 200 ]'

# ---- 10. Tampered and expired cookies, keys, and what a sign-in is bound to ----------------
echo "== 10. tampered and expired cookies; rotation; what a sign-in is bound to"
bad() { req -H "Cookie: __Host-nextgen-sign-in=$1" "https://$R1/"; [ "$CODE" = 401 ]; }
mid=$(printf %s "$COOKIE1" | awk '{m=int(length($0)/2); c=substr($0,m,1); r=(c=="A")?"B":"A"; print substr($0,1,m-1) r substr($0,m+1)}')
t "a cookie with one character changed: 401" 'bad "$mid"'
t "a cookie cut short: 401" 'bad "${COOKIE1%????????}"'
t "a cookie with its key id changed: 401" 'bad "v1.2.${COOKIE1#v1.1.}"'
t "a cookie with a character added: 401" 'bad "${COOKIE1}A"'
t "the start cookie's value sent as the sign-in cookie: 401" 'bad "$(cookie "$W/jar.i" $R1 __Host-nextgen-sign-in-start)"'
t "a ticket's value sent as the sign-in cookie: 401" 'bad "$(param "$DONE1" t)"'
t "the untouched cookie still opens" 'req -H "Cookie: __Host-nextgen-sign-in=$COOKIE1" "https://$R1/" && [ "$CODE" = 200 ]'
SI_KEYS="{\"id\":\"2\",\"key\":\"$K2\"},{\"id\":\"1\",\"key\":\"$K1\"}"; reconf
t "after one key rotation the old cookie still opens" 'req -b "$JA" "https://$R1/" && [ "$CODE" = 200 ]'
newjar k2; signin "$J" "https://$R1/"; JK2=$J
t "a new sign-in is sealed under the new key" 'case "$(cookie "$JK2" $R1 __Host-nextgen-sign-in)" in v1.2.*) true;; *) false;; esac'
SI_KEYS="{\"id\":\"3\",\"key\":\"$K3\"},{\"id\":\"2\",\"key\":\"$K2\"}"; reconf
t "after a second rotation the oldest cookie is refused and the middle one opens" 'req -b "$JA" "https://$R1/" && [ "$CODE" = 401 ] && req -b "$JK2" "https://$R1/" && [ "$CODE" = 200 ]'
SI_KEYS="{\"id\":\"1\",\"key\":\"$K1\"}"; reconf
old=$R1_ID; R1_ID=$(uuid); reconf
t "a route deleted and made again (a new identity) refuses the old route's cookie, same name and host" 'req -b "$JA" "https://$R1/" && [ "$CODE" = 401 ]'
R1_ID=$old; reconf
R1_LIST=public R1_WHO=public; reconf
req "https://$R1/"
t "the route changed to public: anyone reaches the app, which receives no identity header even with a cookie" '[ "$CODE" = 200 ] && req -b "$JA" "https://$R1/" && ! saw nextgen'
R1_LIST=signed R1_WHO=signed-in; reconf
t "changed back to signed-in: no cookie is 401, and the old cookie opens, since the identity did not change" 'req "https://$R1/" && [ "$CODE" = 401 ] && req -b "$JA" "https://$R1/" && [ "$CODE" = 200 ]'
old=$SI_CLIENT; SI_CLIENT=another-client; reconf
t "a changed provider (another client ID) ends every sign-in" 'req -b "$JA" "https://$R1/" && [ "$CODE" = 401 ]'
SI_CLIENT=$old; reconf
t "a 12-hour sign-in holds an upgraded connection open (5 s watched)" 'cu --http1.1 -N --max-time 5 -o /dev/null -b "$JA" "${WS[@]}" "https://$R1/ws" 2>/dev/null; [ $? = 28 ]'
SI_LIFE=4000; reconf
newjar short; signin "$J" "https://$R1/deep/page?x=1"; JS=$J
t "with signed_in_for 4 s the cookie's Max-Age is 4" 'setc __Host-nextgen-sign-in | grep -q "; Max-Age=4; "'
t0=$(date +%s)
cu --http1.1 -N --max-time 20 -o /dev/null -b "$JS" "${WS[@]}" "https://$R1/ws" 2>/dev/null
rc=$? t1=$(date +%s)
t "an upgraded connection opened under it is closed when the sign-in ends (after $((t1 - t0)) s, not the 20 s watched)" '[ $rc != 28 ] && [ $((t1 - t0)) -le 6 ] && grep -q "upgrade closed after" "$W/app1.log"'
sleep 1
req -b "$JS" "https://$R1/deep/page?x=1"
t "the expired cookie: a request that is not a page load gets 401" '[ "$CODE" = 401 ]'
start "$JS" "https://$R1/deep/page?x=1"
t "the expired cookie: a page load is sent to sign in again" '[ "$CODE" = 302 ] && [ "${AUTH%%\?*}" = "$ISSUER/authorize" ]'
authz "$AUTH" && callback "$CB" && finish "$JS" "$DONE"
t "... and comes back to the same path" '[ "$FINAL" = "https://$R1/deep/page?x=1" ]'
SI_LIFE=43200000; reconf

# ---- 11. Sign-out -------------------------------------------------------------------------
echo "== 11. sign-out"
newjar out; signin "$J" "https://$R1/"; JO=$J
req -b "$JO" -H 'Sec-Fetch-Site: cross-site' "https://$R1/.nextgen/sign-out"
t "sign-out asked for by another site: 403, and the cookie is not cleared" '[ "$CODE" = 403 ] && [ -z "$(hdr set-cookie)" ]'
req -b "$JO" -H 'Sec-Fetch-Site: same-site' "https://$R1/.nextgen/sign-out"
t "sign-out asked for by a sibling host (same-site): 403" '[ "$CODE" = 403 ]'
n0=$(reqs 1)
req -b "$JO" -c "$JO" -H 'Sec-Fetch-Site: same-origin' "https://$R1/.nextgen/sign-out"
t "sign-out: a plain page, the cookie cleared with the same attributes, a line for the provider's own sign-out, nothing to the app" '[ "$CODE" = 200 ] && grep -q "^signed out of $R1$" "$B" && setc __Host-nextgen-sign-in | grep -q "^__Host-nextgen-sign-in=; Path=/; Max-Age=0; HttpOnly; Secure; SameSite=Lax$" && grep -q "sign out at the provider too: $ISSUER/end-session" "$B" && [ "$(reqs 1)" = "$n0" ]'
req -b "$JO" "https://$R1/"
t "the browser then has no sign-in on that host: 401" '[ "$CODE" = 401 ] && [ -z "$(cookie "$JO" $R1 __Host-nextgen-sign-in)" ]'
req -b "$JA" "https://$R2/two"
t "a sign-in on another host is untouched by it" '[ "$CODE" = 200 ]'

# ---- 12. Fail closed ----------------------------------------------------------------------
echo "== 12. fail closed, the sign-in host and the reserved path (threats 13 and 14)"
n0=$(reqs 1)
for p in / /.nextgen/sign-out /.nextgen/sign-in/done /.nextgen/sign-in/callbackx /.nextgen/; do
	req -b "$JA" -H 'Accept: text/html' "https://$S$p"
	[ "$CODE" = 404 ] || break
done
t "the sign-in host answers 404 on every path but the callback" '[ "$CODE" = 404 ] && [ "$p" = /.nextgen/ ]'
req -X POST "https://$S/.nextgen/sign-in/callback"
t "the callback takes GET only: a POST is 405" '[ "$CODE" = 405 ]'
EXTRA_PUBLIC=,$(route squat "$S" public "" $A1) EXTRA_SIGNED=,$(route squat2 "$S" signed-in "$(uuid)" $A1); reconf
req -H 'Accept: text/html' "https://$S/"
t "a route at the sign-in host, public or signed-in, is not served there: 404, nothing to its app" '[ "$CODE" = 404 ] && [ "$(reqs 1)" = "$n0" ]'
EXTRA_PUBLIC=,$(route wrong1 "wrong1.$ZONE" signed-in "$(uuid)" $A1),$(route wrong2 "wrong2.$ZONE" members "" $A1) EXTRA_SIGNED=,$(route wrong3 "wrong3.$ZONE" public "" $A1),$(route wrong4 "wrong4.$ZONE" members "$(uuid)" $A1),$(route wrong5 "wrong5.$ZONE" signed-in "" $A1); reconf
codes=""
for h in wrong1 wrong2 wrong3 wrong4 wrong5; do
	req --connect-to "$h.$ZONE:443:127.0.0.1:$GWS" -H 'Accept: text/html' -b "$JA" "https://$h.$ZONE/"
	codes="$codes$CODE "
done
t "routes whose who does not fit their list are not served (404), and a signed-in route with no identity answers 503: $codes" '[ "$codes" = "404 404 404 404 503 " ] && [ "$(reqs 1)" = "$n0" ]'
EXTRA_PUBLIC="" EXTRA_SIGNED=""; reconf
req -b "$JA" "https://$R1/.nextgen/other"
t "the reserved path on a route's host is the gateway's: 404, nothing to the app" '[ "$CODE" = 404 ] && [ "$(reqs 1)" = "$n0" ]'
req -b "$JA" --path-as-is "https://$R1/%2enextgen/sign-in/done"
t "the reserved path spelt /%2enextgen/ is the gateway's too: nothing to the app" '[ "$CODE" = 400 ] && [ "$(reqs 1)" = "$n0" ]'
SI_ON=0; reconf
req -b "$JA" -H 'Accept: text/html' "https://$R1/"
c1=$CODE
req "https://$S/.nextgen/sign-in/callback?code=x&state=y"
t "with no sign-in settings (the provider's check never passed): 503 on the route, cookie or not; 404 at the sign-in host; nothing to the app" '[ "$c1" = 503 ] && [ "$CODE" = 404 ] && [ "$(reqs 1)" = "$n0" ]'
req "https://$PUB/"
t "... while the public route is served as before" '[ "$CODE" = 200 ]'
SI_ON=1; reconf
t "the settings back: the earlier cookie opens" 'req -b "$JA" "https://$R1/" && [ "$CODE" = 200 ]'
CERT_KEY=$W/ca.key; reconf
req -b "$JA" "https://$R1/"
t "a snapshot whose certificate pair does not match is skipped and logged, and the certificate held before keeps serving" '[ "$CODE" = 200 ] && gwlog | grep -q "private key does not match public key; skipped" && gwlog | tail -3 | grep -q "kept from before"'
CERT_KEY=$W/gw.key; reconf
if [ -n "${OLD_NEXTGEN:-}" ]; then
	NEXTGEN_TEST_HOOKS=1 "${ASGW[@]}" "$OLD_NEXTGEN" gateway --test-snapshot "$W/snap.json" --test-https $OGS --test-http $OGP >"$W/old-gw.log" 2>&1 &
	PIDS="$PIDS $!"
	sleep 1.5
	n0=$(reqs 1)
	old() { curl -sS --max-time 10 --cacert "$W/roots.pem" --connect-to "$1:443:127.0.0.1:$OGS" -o /dev/null -w '%{http_code}' -b "$JA" -H 'Accept: text/html' "https://$1/"; }
	t "a gateway from before sign-in, given this snapshot: 404 for the signed-in route, never the app; the public route is served" '[ "$(old $R1)" = 404 ] && [ "$(old $R2)" = 404 ] && [ "$(old $PUB)" = 200 ] && [ "$(reqs 1)" = "$n0" ]'
else
	skip "a gateway from before sign-in, given this snapshot (set OLD_NEXTGEN)"
fi

# ---- 13. Every cookie, and nothing secret in a log ------------------------------------------
echo "== 14. fixes from the second independent check: floods, upgrades"
# A state is used up only by a code the provider redeemed.
newjar f1
start "$J" "https://$R1/" && authz "$AUTH"
tk=$(tokens)
req "https://$S/.nextgen/sign-in/callback?state=$(param "$CB" state)"
c1=$CODE
req "https://$S/.nextgen/sign-in/callback?code=junk&state=$(param "$CB" state)"
c2=$CODE
callback "$CB"
c3=$CODE
req "$CB"
t "a callback with a real state and no code (400), then with a made-up code (502, one call), uses nothing up: the real code then works once (303), and never twice (400)" '[ "$c1" = 400 ] && [ "$c2" = 502 ] && [ "$c3" = 303 ] && [ "$CODE" = 400 ] && grep -q "already used" "$B" && [ "$(tokens)" = $((tk + 2)) ]'
# flood N FIRST-OCTETS [CODE]: N page loads, then their N states sent to the callback in
# parallel, with a made-up code or none. FIRST-OCTETS "127.0.9" with COUNT sources.
harvest() { # harvest N FILE: N states from N page loads, no sign-in
	awk -v n="$1" -v u="https://$R1/" 'BEGIN{for(i=0;i<n;i++) print "url = \"" u "\"\noutput = \"/dev/null\""}' >"$W/starts.cfg"
	cu -H 'Accept: text/html' --parallel --parallel-max 64 -o /dev/null -w '%{redirect_url}\n' -K "$W/starts.cfg" 2>/dev/null | sed -n 's/.*[?&]state=\([^&]*\).*/\1/p' >"$2"
}
SRC=(--interface 127.0.9.1)
harvest 3000 "$W/states1"
tk=$(tokens)
awk -v u="https://$S/.nextgen/sign-in/callback?state=" '{print "url = \"" u $0 "\"\noutput = \"/dev/null\""}' "$W/states1" >"$W/cbs.cfg"
cu --parallel --parallel-max 64 -o /dev/null -w '%{http_code}\n' -K "$W/cbs.cfg" 2>/dev/null | sort | uniq -c >"$W/flood1"
newjar f2
signin "$J" "https://$R1/"
t "3,000 states harvested with no sign-in and spent at the callback with no code: each 400, no call to the provider, and a sign-in then completes ($(tr -s ' \n' ' ' <"$W/flood1"))" '[ "$(wc -l <"$W/states1")" = 3000 ] && [ "$(awk "{print \$2}" "$W/flood1")" = 400 ] && [ "$CODE" = 303 ] && [ "$(tokens)" = $((tk + 1)) ] && ! gwlog | grep -q "used states is full"'
# One source floods with made-up codes: the bound per source.
SRC=(--interface 127.0.9.1)
harvest 400 "$W/states2"
tk=$(tokens)
awk -v u="https://$S/.nextgen/sign-in/callback?code=junk&state=" '{print "url = \"" u $0 "\"\noutput = \"/dev/null\""}' "$W/states2" >"$W/cbs.cfg"
head -n 120 "$W/cbs.cfg" >"$W/drain.cfg"
t0=$SECONDS
cu --parallel --parallel-max 64 -o /dev/null -w '%{http_code}\n' -K "$W/cbs.cfg" 2>/dev/null | sort | uniq -c >"$W/flood2"
calls=$(($(tokens) - tk))
t "one source sends 400 callbacks with made-up codes: the provider is called $calls times (at most 30 and one a second), the rest answer 429 ($(tr -s ' \n' ' ' <"$W/flood2"))" '[ "$calls" -le $((31 + SECONDS - t0)) ] && [ "$calls" -ge 25 ] && [ "$(awk "\$2==429{print \$1}" "$W/flood2")" -ge 200 ] && ! grep -qv " 429$\| 502$\| 503$" "$W/flood2"'
newjar f3
signin "$J" "https://$R1/"
t "while that source is refused, a person at another address signs in" '[ "$CODE" = 303 ]'
SRC=(--interface 127.0.9.1)
J=$W/jar.f4
: >"$J"
start "$J" "https://$R1/" && authz "$AUTH"
cu --parallel --parallel-max 64 -o /dev/null -K "$W/drain.cfg" 2>/dev/null # the flood is still going
callback "$CB"
c1=$CODE
t "a person behind the flooding address is told to wait, and nothing of theirs is used up: 429, Retry-After, and a page that says to reload" '[ "$c1" = 429 ] && [ -n "$(hdr retry-after)" ] && grep -q "too many sign-ins from your network address just now" "$B" && grep -q "nothing was used up: reload this page in a few seconds" "$B"'
sleep 3
callback "$CB"
t "... and the same address, reloaded three seconds later, signs them in" '[ "$CODE" = 303 ]'
# Many sources flood with made-up codes: the bound over all sources. 40 addresses send 30
# each, so no address meets its own bound.
SRC=()
harvest 1200 "$W/states3"
tk=$(tokens)
t0=$SECONDS
fl=()
for i in $(seq 1 40); do
	awk -v i="$i" -v u="https://$S/.nextgen/sign-in/callback?code=junk&state=" 'NR % 40 == i - 1 {print "url = \"" u $0 "\"\noutput = \"/dev/null\""}' "$W/states3" >"$W/cbs.$i.cfg"
	curl -sS --max-time 20 --cacert "$W/roots.pem" "${CT[@]}" --interface "127.0.10.$i" --parallel --parallel-max 30 -o /dev/null -w '%{http_code}\n' -K "$W/cbs.$i.cfg" >"$W/flood3.$i" 2>/dev/null &
	fl+=($!)
done
wait "${fl[@]}"
cat "$W"/flood3.[0-9]* | sort | uniq -c >"$W/flood3"
calls=$(($(tokens) - tk))
t "1,200 callbacks with made-up codes from 40 addresses, 30 each: the provider is called $calls times (at most 60 and 20 a second), the rest answer 503 and none 429 ($(tr -s ' \n' ' ' <"$W/flood3"))" '[ "$calls" -le $((60 + 20 * (SECONDS - t0 + 1))) ] && [ "$calls" -ge 40 ] && [ "$(awk "\$2==503{print \$1}" "$W/flood3")" -ge 900 ] && ! grep -qv " 502$\| 503$" "$W/flood3"'
sleep 4
newjar f5
signin "$J" "https://$R1/"
t "four seconds after that flood stops, a sign-in completes: a flood from many addresses holds new sign-ins up only while it lasts" '[ "$CODE" = 303 ]'
req -b "$JA" "https://$R1/"
t "people already signed in were never held up by any of it" '[ "$CODE" = 200 ]'
t "the gateway logged the bound's refusals as a count, not a line each" '[ "$(gwlog | grep -c "busy (")" -le 6 ] && gwlog | grep -q "such refusals since the last line like this"'

# Upgrades: a WebSocket only.
n0=$(reqs 1) n3=$(reqs 3)
req -b "$JA" --http1.1 -H 'Connection: Upgrade, HTTP2-Settings' -H 'Upgrade: h2c' -H 'HTTP2-Settings: AAMAAABkAAQAAP__' "https://$R1/"
c1=$CODE
req --http1.1 -H 'Connection: Upgrade, HTTP2-Settings' -H 'Upgrade: h2c' -H 'HTTP2-Settings: AAMAAABkAAQAAP__' "https://$PUB/"
t "an upgrade to HTTP/2 over clear text (h2c) is refused with 400, on a signed-in route with a cookie and on a public route, and the apps receive nothing" '[ "$c1" = 400 ] && [ "$CODE" = 400 ] && [ "$(reqs 1)" = "$n0" ] && [ "$(reqs 3)" = "$n3" ]'
bad=0
for h in 'Upgrade: echo' 'Upgrade: websocket, h2c' 'Upgrade: h2c, websocket' 'Upgrade: TLS/1.3' 'HTTP2-Settings: AAMAAABkAAQAAP__' 'HTTP2_Settings: AAMAAABkAAQAAP__'; do
	req -b "$JA" --http1.1 -H 'Connection: Upgrade' -H "$h" -H 'Sec-WebSocket-Version: 13' -H 'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==' "https://$R1/"
	[ "$CODE" = 400 ] || bad=$((bad + 1))
done
req -b "$JA" --http1.1 -H 'Connection: Upgrade' -H 'Upgrade: websocket' "https://$R1/"
[ "$CODE" = 400 ] || bad=$((bad + 1))
req -b "$JA" --http1.1 -X CONNECT "https://$R1/"
t "every other upgrade token, a list of tokens, HTTP2-Settings in two spellings, a WebSocket upgrade with no handshake key, and CONNECT: 400 or 405 each, nothing to the app" '[ "$bad" = 0 ] && { [ "$CODE" = 400 ] || [ "$CODE" = 405 ]; } && [ "$(reqs 1)" = "$n0" ]'
out=$({ printf 'GET /ws HTTP/1.1\r\nHost: %s\r\nCookie: __Host-nextgen-sign-in=%s\r\nConnection: Upgrade\r\nUpgrade: websocket\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nX-Nextgen-User: forged\r\nX_Nextgen_Groups: forged\r\n\r\n' "$R1" "$COOKIE1"; sleep 1; printf 'bytes-after-the-handshake\n'; sleep 1; } | timeout 5 openssl s_client -quiet -connect 127.0.0.1:$GWS -servername $R1 -CAfile "$W/roots.pem" 2>/dev/null | tr -d '\r')
t "a WebSocket still works: 101 with the handshake's answer, and bytes pass both ways after it" 'printf "%s\n" "$out" | head -1 | grep -q "^HTTP/1.1 101" && printf "%s\n" "$out" | grep -qi "^Sec-WebSocket-Accept: $WSACCEPT$" && printf "%s\n" "$out" | grep -q "^bytes-after-the-handshake$"'
t "the handshake reached the app with the gateway's own X-Nextgen-User and none of the client's forged headers (the app sends the handshake's head back first)" 'printf "%s\n" "$out" | grep -q "^X-Nextgen-User: ." && printf "%s\n" "$out" | grep -q "^GET /ws HTTP/1.1$" && ! printf "%s\n" "$out" | grep -qi "forged"'
req -b "$JA" --http1.1 "${WS[@]}" "https://$R1/ws-no-accept"
t "an app that answers 101 without a WebSocket handshake's answer is not carried: 502" '[ "$CODE" = 502 ]'
echo "   after a WebSocket's 101 the gateway carries bytes it does not read. An app that answers a WebSocket handshake and then reads those bytes as HTTP requests would trust headers the gateway never saw; the gateway cannot cover that."

echo "== 13. every Set-Cookie of the run, and the logs (threats 10 and 12)"
all=$(cat "$W"/hdr/*.h | tr -d '\r' | grep -i '^set-cookie:' | grep -v '^[Ss]et-[Cc]ookie: app=kept' | sort -u)
t "every Set-Cookie the gateway sent ($(printf '%s\n' "$all" | wc -l | tr -d ' ') distinct) has a __Host- name, Path=/, HttpOnly, Secure, SameSite=Lax and no Domain" '[ -n "$all" ] && ! printf "%s\n" "$all" | grep -Ev "^[Ss]et-[Cc]ookie: __Host-nextgen-sign-in(-start)?=[A-Za-z0-9._-]*; Path=/; Max-Age=[0-9]+; HttpOnly; Secure; SameSite=Lax$"'
code1=$(param "$CB1" code)
leak() { cat "$W/gw.log" "$W"/app?.log | grep -cF -- "$1"; }
t "the gateway's log and the apps' logs hold no client secret, gateway key, code, state, ticket, cookie value or token" '[ "$(leak SECRET-MARKER)" = 0 ] && [ "$(leak "$K1")" = 0 ] && [ "$(leak "$code1")" = 0 ] && [ "$(leak "$(param "$CB1" state)")" = 0 ] && [ "$(leak "$(param "$DONE1" t)")" = 0 ] && [ "$(leak "$COOKIE1")" = 0 ] && [ "$(leak eyJ)" = 0 ] && [ "$(leak ACCESS-TOKEN-MARKER)" = 0 ] && [ "$(leak REFRESH-TOKEN-MARKER)" = 0 ] && [ "$(leak DESCRIPTION-MARKER)" = 0 ] && [ "$(leak "v1.1.")" = 0 ]'
t "the gateway's command line and environment hold no secret" '! tr "\0" "\n" </proc/$GWPID/cmdline | grep -q SECRET-MARKER && ! (tr "\0" "\n" </proc/$GWPID/environ 2>/dev/null | grep -q SECRET-MARKER)'
t "the provider's log holds paths only: no code and no secret" '! grep -qF -- "$code1" "$W/provider.log" && ! grep -q SECRET-MARKER "$W/provider.log"'
t "every refusal the gateway logged gave a reason from the fixed list" '! gwlog | grep "sign-in refused:" | grep -Ev ": (state|used|route|exchange|alg|signature|iss|aud|time|nonce|sub|claim|size|browser|provider|busy)( \(.*\))?$"'

echo "== not shown here: everything that needs a real browser (the __Host- and SameSite rules, a service worker, the redirect chain as a browser runs it), a provider this project did not write, a state or ticket past its own expiry, and the node's rules"
echo "$PASSN passed, $FAILN failed, $SKIPN not shown, in $SECONDS s"
[ "$FAILN" = 0 ]
