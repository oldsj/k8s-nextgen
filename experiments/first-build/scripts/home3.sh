#!/usr/bin/env bash
# C8, the app (plans/home-trial.md, "C8" and "Build log: C8 (the app)"). From a fresh install on
# the trial machine: the test bed (authority and DNS), a domain declared once, the test identity
# provider declared once, Postgres from examples/postgres on its Pinned volumes, and the app of
# examples/home3: one service that runs as its own user, reads the database password from a
# file, calls Postgres through a declared call, declares no outside entry, and serves a page
# behind a signed-in route at a new name under the domain. Each check prints one PASS or FAIL
# line. The run includes one hard power-off by the hypervisor while the app is in use.
#
#   . ../local.env; scripts/home3.sh          on the laptop: RUNS=2 by default, each from a
#                                             fresh install, removed again at the end
#
# From local.env: TRIAL_SSH (the machine, root or passwordless sudo), TRIAL_VM (its name on the
# hypervisor) and SPIKE_HYPERV (the hypervisor's ssh alias). HOME3_VG is the machine's volume
# group (default nextgen). Names and addresses are never printed. The power-off uses only the
# two commands scripts/home2-powercut.sh uses, on TRIAL_VM only.
#
# On the machine it reuses scripts/home-trial/testbed.sh and install.sh as scripts/home1.sh
# and scripts/home-sign-in.sh (MODE=node) do; the sign-in is that script's four hops, with no
# person and no browser. The machine's half is this file run as root: home3.sh node CMD, with
# CMD setup, checks, after or clean.
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
RD=/var/tmp/nextgen-home3
say() { printf '%s\n' "$*"; }

if [ "${1:-}" != node ]; then
	# ---- the laptop ---------------------------------------------------------------------
	H=${TRIAL_SSH:-}
	VMNAME=${TRIAL_VM:-}
	HV=${SPIKE_HYPERV:-}
	VG=${HOME3_VG:-nextgen}
	RUNS=${RUNS:-2}
	die() { say "FAIL: $*" >&2; exit 1; }
	[ -n "$H" ] && [ -n "$VMNAME" ] && [ -n "$HV" ] || die "TRIAL_SSH, TRIAL_VM and SPIKE_HYPERV must be set (source experiments/local.env)"
	case $H in *orb* | *"${STAGE4_VM:-no-stage4-vm}"*) die "refusing: this script power-cycles its machine" ;; esac
	[ -n "${STAGE4_VM:-}" ] && [ "$VMNAME" = "$STAGE4_VM" ] && die "refusing: TRIAL_VM is STAGE4_VM"
	SSHO="-o BatchMode=yes -o ConnectTimeout=5 -o ServerAliveInterval=2 -o ServerAliveCountMax=3"
	r() { ssh $SSHO "$H" "S=''; [ \"\$(id -u)\" = 0 ] || S='sudo -n'; \$S env VG=$VG bash $RD/scripts/home3.sh node $*"; }
	now_ms() { python3 -I -c 'import time; print(int(time.time() * 1000))'; }
	case $(ssh $SSHO "$H" uname -m) in
	x86_64 | amd64) ARCH=amd64 ;;
	aarch64 | arm64) ARCH=arm64 ;;
	*) die "the machine does not answer ssh, or is neither amd64 nor arm64" ;;
	esac
	COMMIT="$(cd "$ROOT" && git rev-parse --short HEAD) with $(cd "$ROOT" && git status --short . | wc -l | tr -d ' ') files changed in the tree"
	BINL=$ROOT/bin/nextgen-linux-$ARCH
	(cd "$ROOT" && GOOS=linux GOARCH=$ARCH CGO_ENABLED=0 nice -n 19 go build -p 2 -o "$BINL" ./cmd/nextgen) || die "go build"
	(cd "$ROOT" && python3 -I examples/home3/make.py) || die "examples/home3/make.py"
	{ tar --no-xattrs -C "$ROOT" -cf - scripts/home3.sh scripts/home-trial examples/home1 examples/postgres examples/home3 2>/dev/null |
		ssh $SSHO "$H" "S=''; [ \"\$(id -u)\" = 0 ] || S='sudo -n'; \$S rm -rf $RD/scripts $RD/examples $RD/bin; mkdir -p $RD/bin && tar -C $RD -xf - 2>/dev/null" &&
		ssh $SSHO "$H" "cat > $RD/bin/nextgen && chmod 755 $RD/bin/nextgen" <"$BINL"; } || die "copying to the machine"
	W=$(mktemp -d "${TMPDIR:-/tmp}/home3.XXXXXX")
	LOOP=""
	trap '[ -n "$LOOP" ] && kill $LOOP 2>/dev/null' EXIT
	FAILS=0
	for run in $(seq 1 "$RUNS"); do
		say ""
		say "######## run $run of $RUNS: built from $COMMIT"
		r setup 2>&1 | tee "$W/setup.$run"
		[ "${PIPESTATUS[0]}" = 0 ] || { r clean; die "setup, run $run"; }
		r checks | tee "$W/checks.$run"
		ADDR=$(ssh $SSHO "$H" "sudo -n cat $RD/state/addr")
		ZONE=$(ssh $SSHO "$H" "sudo -n cat $RD/state/zone")
		ssh $SSHO "$H" "sudo -n cat $RD/state/issuing-root.pem" >"$W/root.pem"
		COOKIE=$(ssh $SSHO "$H" "sudo -n cat $RD/state/cookie")
		APP=app.$ZONE
		pass() { say "PASS $*"; }
		fail() { FAILS=$((FAILS + 1)); say "FAIL $*"; }
		page() { curl -s -m 3 --cacert "$W/root.pem" --resolve "$APP:443:$ADDR" -H "Cookie: __Host-nextgen-sign-in=$COOKIE" "https://$APP/"; }
		visit() { page | sed -n 's/.*Visit number \([0-9]*\)\..*/\1/p'; }
		cert() { openssl s_client -connect "$ADDR:443" -servername "$APP" </dev/null 2>/dev/null | openssl x509 -noout -fingerprint -sha256 2>/dev/null | cut -d= -f2; }
		say ""
		say "== the power-off, from the laptop, while the app is in use"
		FP=$(cert)
		v=$(visit)
		[ -n "$FP" ] && [ -n "$v" ] && pass "from the laptop, over HTTPS with the test authority's root, the signed-in page answers: visit $v" ||
			fail "the page does not answer from the laptop before the power-off"
		: >"$W/acks.$run"
		(while :; do n=$(visit) && [ -n "$n" ] && say "$n" >>"$W/acks.$run"; sleep 0.2; done) &
		LOOP=$!
		sleep 5
		boot0=$(ssh $SSHO "$H" cat /proc/sys/kernel/random/boot_id)
		t0=$(now_ms)
		ssh -o BatchMode=yes "$HV" 'powershell -NoProfile -Command -' >"$W/hv.$run" 2>&1 <<EOF
Stop-VM -Name '$VMNAME' -TurnOff -Force
Start-VM -Name '$VMNAME'
EOF
		hv=$?
		sleep 2
		kill $LOOP 2>/dev/null
		wait $LOOP 2>/dev/null
		LOOP=""
		[ "$hv" = 0 ] || fail "Stop-VM or Start-VM: $(tail -3 "$W/hv.$run")"
		A=$(sort -n "$W/acks.$run" | tail -1)
		say "   $(wc -l <"$W/acks.$run" | tr -d ' ') visits acknowledged in the 5 s before the power-off; the last, $A"
		until boot=$(ssh $SSHO "$H" cat /proc/sys/kernel/random/boot_id 2>/dev/null) && [ -n "$boot" ] && [ "$boot" != "$boot0" ]; do
			[ $(($(now_ms) - t0)) -gt 600000 ] && break
			sleep 2
		done
		t1=$(now_ms)
		until n=$(visit) && [ -n "$n" ]; do
			[ $(($(now_ms) - t0)) -gt 900000 ] && break
			sleep 0.5
		done
		t2=$(now_ms)
		[ -n "$n" ] && pass "with no hand, the signed-in page is served again over HTTPS $(((t2 - t0) / 1000)) s after the power-off (ssh with a new boot after $(((t1 - t0) / 1000)) s)" ||
			fail "the page is not served within 15 min of the power-off"
		[ "$(cert)" = "$FP" ] && pass "... with the same certificate (the same SHA-256 fingerprint)" || fail "the certificate changed"
		[ -n "$n" ] && pass "... and the same cookie still signs the test person in: $(page | sed 's/<[^>]*>/ /g' | tr -s ' ')" || fail "the cookie does not sign the person in"
		if [ -n "$n" ] && [ -n "$A" ] && { [ "$n" = $((A + 1)) ] || [ "$n" = $((A + 2)) ]; }; then
			pass "the count is the last acknowledged one or one more: the last acknowledged was $A, the first visit after is $n"
		else
			fail "the count: the last acknowledged was ${A:-none}, the first visit after is ${n:-none}"
		fi
		r after | tee "$W/after.$run"
		r clean | tee "$W/clean.$run"
		f=$(cat "$W/checks.$run" "$W/after.$run" | grep -c '^FAIL')
		FAILS=$((FAILS + f))
		say "run $run: $(cat "$W/checks.$run" "$W/after.$run" | grep -c '^PASS') machine checks passed, $f failed"
	done
	say ""
	if [ "$FAILS" = 0 ]; then
		say "PASS: $RUNS runs, built from $COMMIT"
		rm -rf "$W"
	else
		say "FAIL: $FAILS checks failed; records in $W"
		exit 1
	fi
	exit 0
fi

# ---- the machine, as root ---------------------------------------------------------------
set -o pipefail
BIN=$RD/bin/nextgen
ST=$RD/state
TB=$RD/scripts/home-trial/testbed.sh
INSTALL=$RD/scripts/home-trial/install.sh
VG=${VG:-nextgen}
NODE=node-1
T=home
PP=19443
ISSUER=https://localhost:$PP
CLIENT=nextgen-trial
die() { say "FAIL setup: $*" >&2; exit 1; }
[ "$(id -u)" = 0 ] || die "run as root"
[ -e /etc/nextgen/live ] && die "refusing: /etc/nextgen/live marks this machine live"
OUT=""
nx() {
	local rc
	OUT=$(NEXTGEN_TOKEN=$(cat /etc/nextgen/owner.token) "$BIN" "$@" --server http://127.0.0.1:7600 2>&1)
	rc=$?
	printf '$ nextgen %s\n%s\n' "$*" "$OUT" >>"$ST/outputs"
	return $rc
}
waitfor() {
	local secs=$1 pat=$2 i=0
	shift 2
	until nx "$@" && printf '%s\n' "$OUT" | grep -Eq -- "$pat"; do
		i=$((i + 1))
		[ $i -gt $((secs * 2)) ] && return 1
		sleep 0.5
	done
}
PASSN=0 FAILN=0
pass() { PASSN=$((PASSN + 1)); say "PASS $*"; }
fail() { FAILN=$((FAILN + 1)); say "FAIL $*"; }
t() {
	local d=$1
	shift
	if eval "$*" >/dev/null 2>&1; then pass "$d"; else fail "$d"; fi
}
vf() { nx view workload "$1" --tenant $T --field "$2" >/dev/null; printf '%s' "$OUT"; }
eid() { printf '%s-%010d' "$(vf "$1" instance.id)" "$(vf "$1" instance.generation)"; }
rs() { runsc --root /run/nextgen/runsc "$@"; }
# as WORKLOAD CMD...: a command inside the workload's instance, as the workload's user.
as() {
	local w=$1 u=70:70
	shift
	[ "$w" = app ] && u=1000:1000
	rs exec --user "$u" "$(eid "$w")" "$@"
}
load_state() {
	set -a
	. "$ST/tb.env"
	set +a
	ZONE=$(cat "$ST/zone") ADDR=$(cat "$ST/addr")
	APP=app.$ZONE S=sign-in.$ZONE
	CT=(--connect-to "$APP:443:$ADDR:443" --connect-to "$S:443:$ADDR:443")
}
# dq NAME: the test bed's authoritative answer for NAME's A record.
dq() { dig +short +norecurse -p "$TESTBED_DNS_PORT" @"$TESTBED_DNS" "$1" A; }
# own NAME: the ownership record beside NAME's address record (_nextgen.NAME TXT).
own() { dig +short +norecurse -p "$TESTBED_DNS_PORT" @"$TESTBED_DNS" "_nextgen.$1" TXT; }
# untilA SECS NAME VALUE: wait until dq NAME is VALUE ("" for none).
untilA() { local i=0; until [ "$(dq "$2")" = "$3" ]; do i=$((i + 1)); [ $i -gt $(($1 * 2)) ] && return 1; sleep 0.5; done; }
# byname CMD...: CMD with the system's resolver pointed at the test bed's DNS (127.0.0.1:53),
# in a mount namespace of its own: nothing else on the machine sees the change.
byname() { printf 'nameserver 127.0.0.1\n' >"$ST/resolv.conf"; unshare -m sh -c 'mount --bind "$0" /etc/resolv.conf && exec "$@"' "$ST/resolv.conf" "$@"; }
nsup() { printf 'server %s %s\nzone %s\n%s\nsend\n' "$TESTBED_DNS" "$TESTBED_DNS_PORT" "$ZONE" "$1" | nsupdate -k "$TESTBED_TSIG_FILE"; }
# The sign-in's four hops, as scripts/home-sign-in.sh has them: headers in $H, body in $B.
N=0 H=/dev/null B=/dev/null CODE=""
cu() { curl -sS --max-time 10 --cacert "$ST/roots.pem" "${CT[@]}" "$@"; }
req() {
	N=$((N + 1))
	H=$ST/hdr/$N.h B=$ST/hdr/$N.b
	CODE=$(cu -o "$B" -D "$H" -w '%{http_code}' "$@" 2>>"$ST/curl.err") || true
}
loc() { tr -d '\r' <"$H" | awk 'tolower($1)=="location:"{print $2}' | tail -1; }
start() { req -b "$1" -c "$1" -H 'Accept: text/html' "$2"; AUTH=$(loc); [ "$CODE" = 302 ]; }
authz() { req "$1"; CB=$(loc); [ "$CODE" = 302 ]; }
callback() { req "$1"; DONE=$(loc); [ "$CODE" = 303 ]; }
finish() { req -b "$1" -c "$1" "$2"; FINAL=$(loc); [ "$CODE" = 303 ]; }
signin() { start "$1" "$2" && authz "$AUTH" && callback "$CB" && finish "$1" "$DONE"; }
cookie() { awk -F'\t' -v h="$APP" '($1==h || $1=="#HttpOnly_" h) && $6=="__Host-nextgen-sign-in" {print $7}' "$1" | tail -1; }
# visit: the page with the person's cookie; the visit number, or nothing.
# It runs in $( ), so the page is kept in $ST/last.b for the caller.
visit() { req -b "$ST/jar" "https://$APP/"; cp "$B" "$ST/last.b"; [ "$CODE" = 200 ] && sed -n 's/.*Visit number \([0-9]*\)\..*/\1/p' "$B"; }
password() { as pg cat /run/secrets/pg-password; }

case ${2:-} in
setup)
	for f in /etc/systemd/system/nextgen-server.service /usr/local/bin/nextgen /etc/nextgen /var/lib/nextgen; do
		[ -e "$f" ] && die "$f exists: the machine has an installation"
	done
	rm -rf "$ST" && mkdir -p "$ST/hdr" && chmod 700 "$ST"
	date '+%Y-%m-%d %H:%M:%S' >"$ST/t0"
	vgs "$VG" >/dev/null 2>&1 || die "no volume group $VG"
	say "== setup on $(uname -m), $(runsc --version 2>&1 | head -1); volume group $VG"
	TESTBED_NO_VG=1 TESTBED_DNS_LOCAL=127.0.0.1 bash "$TB" up >"$ST/tb.env" 2>"$ST/tb.err" || die "testbed.sh up: $(tail -3 "$ST/tb.err")"
	set -a
	. "$ST/tb.env"
	set +a
	ZONE=$TESTBED_ZONE
	ADDR=$(ip -4 -o addr show scope global | awk '{ split($4, a, "/"); print a[1]; exit }')
	printf '%s' "$ZONE" >"$ST/zone"
	printf '%s' "$ADDR" >"$ST/addr"
	cp "$TESTBED_ISSUING_ROOT" "$ST/issuing-root.pem"
	bash "$INSTALL" install --bin "$BIN" --node "$NODE" --volume-group "$VG" --secret-key "$ST/secrets.key" \
		--server-flags "--dns-authority $TESTBED_DNS:$TESTBED_DNS_PORT" >"$ST/install.out" 2>&1 || die "install.sh: $(tail -5 "$ST/install.out")"
	# The test provider listens on the node's loopback, which the control plane refuses to read
	# from unless a test hook allows it (as scripts/home-sign-in.sh sets its own hooks).
	printf 'NEXTGEN_TEST_HOOKS=1\nNEXTGEN_SIGNIN_ALLOW_LOOPBACK=1\n' >>/etc/nextgen/server.env
	# The agent likewise lets the gateway's user reach a token endpoint on loopback only under
	# its test hook (0b3ed30), as scripts/home-sign-in.sh sets it.
	printf 'NEXTGEN_TEST_HOOKS=1\n' >>/etc/nextgen/agent.env
	systemctl restart nextgen-server nextgen-agent
	for i in $(seq 40); do nx status >/dev/null && break; sleep 0.5; done
	say "   installed: $(systemctl is-active nextgen-server nextgen-agent nextgen-gateway | tr '\n' ' ')"
	fill() {
		python3 -I - "$1" "$ZONE" "$TESTBED_DNS:$TESTBED_DNS_PORT" "$TESTBED_TSIG_NAME" "$TESTBED_ACME_DIRECTORY" "$TESTBED_API_ROOT" "$NODE" "$ADDR" <<'PY'
import json, sys
path, zone, dns, key, directory, root, node, addr = sys.argv[1:]
doc = json.load(open(path))
values = {"ZONE": zone, "DNS_SERVER": dns, "KEY_NAME": key, "DIRECTORY": directory, "ROOT_PEM": open(root).read(), "NODE": node, "ADDRESS": addr}
for c in doc["changes"]:
    for k, v in c["fields"].items():
        if isinstance(v, str):
            c["fields"][k] = values.get(v, v.replace(".ZONE", "." + zone))
print(json.dumps(doc))
PY
	}
	fill "$RD/examples/home1/edge.json" >"$ST/edge.json"
	nx apply -f "$ST/edge.json" --tenant root || die "$OUT"
	nx secret set tsig --tenant root <"$TESTBED_TSIG_SECRET_FILE" || die "$OUT"
	# The domain of home1, with its records half declared: the one addition (records: dns).
	fill "$RD/examples/home1/domain.json" | python3 -I -c 'import json,sys; d=json.load(sys.stdin); d["changes"][0]["fields"]["records"]="dns"; print(json.dumps(d))' >"$ST/domain.json"
	nx apply -f "$ST/domain.json" --tenant root || die "$OUT"
	waitfor 120 'certificate \*\.' decisions --from 1.0 --kind certificate || die "no certificate within 120 s: $OUT"
	say "   the domain is declared once; its wildcard is issued"
	printf '{"changes":[{"op":"put","kind":"gateway","name":"home","fields":{"node":"%s","address":"%s","sign_in_host":"sign-in.%s"}}]}' "$NODE" "$ADDR" "$ZONE" >"$ST/gw.json"
	nx apply -f "$ST/gw.json" --tenant root || die "$OUT"
	(umask 077 && head -c 24 /dev/urandom | base64 | tr -d '/+=\n' >"$ST/client-secret")
	setsid "$BIN" debug oidc-provider --listen 127.0.0.1:$PP --issuer "$ISSUER" --client-id "$CLIENT" --client-secret-file "$ST/client-secret" \
		--redirect-uri "https://sign-in.$ZONE/.nextgen/sign-in/callback" --ca-out "$ST/provider-root.pem" >"$ST/provider.log" 2>&1 </dev/null &
	echo $! >"$ST/provider.pid"
	for i in $(seq 50); do [ -s "$ST/provider-root.pem" ] && break; sleep 0.1; done
	cat "$TESTBED_ISSUING_ROOT" "$ST/provider-root.pem" >"$ST/roots.pem"
	nx secret set oidc --tenant root <"$ST/client-secret" || die "$OUT"
	python3 -I - "$ISSUER" "$CLIENT" "$ST/provider-root.pem" >"$ST/idp.json" <<'PY'
import json, sys
issuer, client, ca = sys.argv[1:]
print(json.dumps({"changes": [{"op": "put", "kind": "identity_provider", "name": "home", "fields": {
    "issuer": issuer, "client_id": client, "client_secret": "oidc", "ca": open(ca).read()}}]}))
PY
	nx apply -f "$ST/idp.json" --tenant root || die "$OUT"
	nx get identity_provider home --tenant root --field id || die "$OUT"
	waitfor 30 provider_metadata decisions --from 1.0 --target "$OUT" --kind provider_metadata || die "the provider was not read: $OUT"
	say "   the test identity provider is declared once, with the gateway's sign_in_host; the control plane read it"
	nx secret generate pg password --tenant $T || die "$OUT"
	nx apply -f "$RD/examples/postgres/postgres.json" --tenant $T || die "postgres: $OUT"
	fill "$RD/examples/home3/app.json" >"$ST/app.json"
	nx plan -f "$ST/app.json" --tenant $T || die "plan app: $OUT"
	printf '%s\n' "$OUT" >"$ST/plan.out"
	printf '%s\n' "$OUT" | grep -E 'certificate:|record:|who: signed-in|calls|secret pg|user|outside' | grep -v '(field' | sed 's/^ */   plan: /'
	nx apply -f "$ST/app.json" --tenant $T || die "app: $OUT"
	for w in pg pg-backup app; do
		waitfor 300 '^ready$' view workload $w --tenant $T --field ready || die "workload $w is not ready: $OUT"
	done
	say "   pg, pg-backup and app are ready"
	;;
checks)
	load_state
	say ""
	say "== checks on the machine"
	t "the app's plan names the shared certificate of the domain and who: signed-in, and the app declares no outside entry" 'grep -q "certificate: shared, \*\.$ZONE of domain trial" "$ST/plan.out" && grep -q "who: signed-in" "$ST/plan.out" && ! grep -q "outside (field [0-9]*) = \[[^]]" "$ST/plan.out"'
	# Nothing is set for the new name but the route: no record and no certificate are asked for.
	# The domain's records half writes the name's record (checked below, by name). The sign-in
	# hops still name the gateway's address with --connect-to, and the laptop, which cannot
	# reach the test bed's DNS, uses --resolve.
	nx decisions --from 1.0 --kind certificate --count
	t "the new name $APP needs no certificate of its own: still one certificate decision, the domain's wildcard" '[ "$OUT" = 1 ]'
	until_200() { local i=0; until req "$@" && [ "$CODE" != 404 ] && [ "$CODE" != 000 ]; do i=$((i + 1)); [ $i -gt 120 ] && return 1; sleep 0.5; done; }
	until_200 "https://$APP/"
	t "without a cookie the page is not served: a plain request gets 401, and the app's page is not in it" '[ "$CODE" = 401 ] && ! grep -q "Visit number" "$B"'
	req -H 'Accept: text/html' "https://$APP/"
	t "... and a page load is sent to the provider to sign in (302), not to the app" '[ "$CODE" = 302 ] && case "$(loc)" in "$ISSUER/authorize"*) true ;; *) false ;; esac'
	: >"$ST/jar"
	signin "$ST/jar" "https://$APP/"
	t "the test person signs in with no human: provider, callback on the sign-in host, hand-over, cookie" '[ "$CODE" = 303 ] && [ "$FINAL" = "https://$APP/" ] && [ -n "$(cookie "$ST/jar")" ]'
	cookie "$ST/jar" >"$ST/cookie"
	t "the gateway serves $APP with that wildcard: $(openssl s_client -connect "$ADDR:443" -servername "$APP" </dev/null 2>/dev/null | openssl x509 -noout -ext subjectAltName 2>/dev/null | grep DNS | tr -d " ")" 'openssl s_client -connect "$ADDR:443" -servername "$APP" </dev/null 2>/dev/null | openssl x509 -noout -ext subjectAltName | grep -q "DNS:\*\.$ZONE"'
	echo "$(openssl s_client -connect "$ADDR:443" -servername "$APP" </dev/null 2>/dev/null | openssl x509 -noout -subject -ext subjectAltName 2>/dev/null | tr '\n' ' ')" >"$ST/served"
	n1=$(visit)
	t "the page shows the person's name and a count: \"$(sed 's/<[^>]*>/ /g' "$ST/last.b" | tr -s ' ' | sed 's/^ //')\"" 'grep -q "Hello, test-person-1\." "$ST/last.b" && [ -n "$n1" ]'
	n2=$(visit)
	t "a second request increments it: $n1 then $n2" '[ "$n2" = $((n1 + 1)) ]'
	req -H "X-Nextgen-User: mallory" "https://$APP/"
	t "a forged identity header with no cookie is not served either (401)" '[ "$CODE" = 401 ]'
	say "-- the route's DNS record, which nobody asked for"
	untilA 60 "$APP" "$ADDR"
	t "$APP A $ADDR is answered by the zone's server: written by controller:records for the route, with nothing set but the route and the domain's records: dns" '[ "$(dq "$APP")" = "$ADDR" ]'
	nx decisions --from 1.0 --kind dns_record
	printf '%s\n' "$OUT" | grep -E "A ($APP|$S) ->" | cut -c1-200 | sed 's/^/   /'
	t "beside it, the ownership record: _nextgen.$APP TXT \"nextgen cluster=... v=...\"" 'own "$APP" | grep -q "^\"nextgen cluster=[^ ]* v=[^ ]*\"$"'
	untilA 60 "$S" "$ADDR"
	t "the gateway's sign-in host has its record too: $S A $ADDR" '[ "$(dq "$S")" = "$ADDR" ]'
	t "by name, with no --resolve or --connect-to: the system's resolver, pointed at the zone's server, finds $APP and the signed-in page is served" 'byname curl -sS -m 10 --cacert "$ST/roots.pem" -b "$ST/jar" "https://$APP/" | grep -q "Visit number"'
	nsup "update add taken.$ZONE 300 A 198.51.100.7"
	printf '{"changes":[{"op":"put","kind":"route","name":"taken","fields":{"host":"taken.%s","to":"app","port":8080,"who":"signed-in"}}]}' "$ZONE" >"$ST/taken.json"
	nx apply -f "$ST/taken.json" --tenant $T
	nx get route taken --tenant $T --field id
	rid=$OUT
	waitfor 30 R0213 decisions --from 1.0 --target "$rid" --kind diagnosis
	say "   $(printf '%s\n' "$OUT" | grep R0213 | tail -1 | cut -c1-230)"
	sleep 3
	t "a name that already held a record the cluster did not write (taken.$ZONE A 198.51.100.7) is left alone, and R0213 opens on its route" 'printf "%s" "$OUT" | grep -q R0213 && [ "$(dq "taken.$ZONE")" = 198.51.100.7 ]'
	nx delete route taken --tenant $T
	waitfor 30 'R0213 ends' decisions --from 1.0 --kind diagnosis
	t "that route deleted: R0213 ends, and the record the cluster did not write stays" 'printf "%s" "$OUT" | grep -q "R0213 ends" && [ "$(dq "taken.$ZONE")" = 198.51.100.7 ]'
	nsup "update delete taken.$ZONE A"

	say "-- what the app reaches, from inside its instance as its user"
	ND=$(ip -6 -o addr show dev nextgen0 scope global 2>/dev/null | awk '{ split($4, a, "/"); print a[1]; exit }')
	GW4=$(ip -4 route show default | awk '{ print $3; exit }')
	reach() { as app nc -z -w 3 "$1" "$2"; }
	t "it reaches Postgres, its declared call (pg:5432)" 'reach pg 5432'
	t "not the internet (a public address, 1.1.1.1:443, and a public name, example.com:443)" '! reach 1.1.1.1 443 && ! reach example.com 443'
	t "not the node: its address on the instances' network (ports 7600, 22 and $PP) nor its LAN address (22, 443)" '! reach "$ND" 7600 && ! reach "$ND" 22 && ! reach "$ND" $PP && ! reach "$ADDR" 22 && ! reach "$ADDR" 443'
	t "not the provider (localhost:$PP is the sandbox's own loopback; the node's addresses are refused above)" '! reach localhost $PP && ! reach 127.0.0.1 $PP'
	t "not the home network's router" '[ -n "$GW4" ] && ! reach "$GW4" 53 && ! reach "$GW4" 80'

	say "-- the database password"
	PW=$(password)
	t "the app's password file is owned by its user, mode 0400" '[ "$(as app stat -c "%u:%g %a" /run/secrets/pg-password)" = "1000:1000 400" ]'
	nowhere() {
		local where="" p
		journalctl --since "$(cat "$ST/t0")" --no-pager -o cat | grep -qF -- "$PW" && where="$where journal"
		grep -rqF -- "$PW" /var/lib/nextgen /etc/nextgen 2>/dev/null && where="$where store-or-config"
		for p in /proc/[0-9]*; do { tr '\0' '\n' <"$p/environ"; } 2>/dev/null | grep -qF -- "$PW" && where="$where host-env:$p"; done
		for w in pg pg-backup app; do
			as "$w" sh -c 'for p in /proc/[0-9]*; do tr "\0" "\n" < $p/environ; tr "\0" " " < $p/cmdline; done' 2>/dev/null | grep -qF -- "$PW" && where="$where $w-env"
		done
		echo "$where"
	}
	where=$(nowhere)
	t "the password is in no journal since the install, no file under /var/lib/nextgen or /etc/nextgen, and no process environment or command line, on the host or in pg, pg-backup and app${where:+: found in$where}" '[ -n "$PW" ] && [ -z "$where" ]'

	say "-- restarts"
	for u in agent gateway server; do
		before=$(visit)
		systemctl restart nextgen-$u
		i=0
		until n=$(visit) && [ -n "$n" ]; do i=$((i + 1)); [ $i -gt 120 ] && break; sleep 0.5; done
		t "nextgen-$u restarted: the person is still signed in and the count goes on ($before, then $n)" '[ -n "$n" ] && [ "$n" = $((before + 1)) ]'
	done

	say "-- memory at rest (30 s after the last restart)"
	sleep 30
	{
		# memory.current counts the page cache a unit's files brought in (the agent's image
		# layers, the server's store); anon is the processes' own memory.
		printf '%-22s %8s %8s %8s %8s\n' "unit or instance" "current" "anon" "file" "limit"
		row() { printf '%-22s %8s %8s %8s %8s\n' "$1" "$(($(cat "$2/memory.current") >> 20))" "$(($(awk '$1=="anon"{print $2}' "$2/memory.stat") >> 20))" "$(($(awk '$1=="file"{print $2}' "$2/memory.stat") >> 20))" "$3"; }
		for u in nextgen-server nextgen-agent nextgen-gateway; do row "$u" "/sys/fs/cgroup/system.slice/$u.service" "-"; done
		for w in pg pg-backup app; do
			cg=/sys/fs/cgroup/nextgen/$(eid $w)
			row "instance $w" "$cg" "$(($(cat $cg/memory.max) >> 20))"
		done
		echo "(MiB)"
		printf '%-22s %10s\n' "machine, used" "$(free -m | awk '/^Mem:/ { print $3 }')"
	} | sed 's/^/   /'
	say "checks: $PASSN passed, $FAILN failed"
	;;
after)
	load_state
	say ""
	say "== after the power-off, on the machine"
	t "the three units are active, with no hand" '[ "$(systemctl is-active nextgen-server nextgen-agent nextgen-gateway | sort -u)" = active ]'
	say "   $(journalctl -b -u nextgen-agent --no-pager -o cat | grep -E '^(new boot|took back)' | tail -1)"
	nx decisions --from 1.0 --kind certificate --count
	t "one certificate decision: no new order after the power-off" '[ "$OUT" = 1 ]'
	for w in pg pg-backup app; do waitfor 120 '^ready$' view workload $w --tenant $T --field ready; done
	log=$(cat /var/lib/nextgen/agent/exec/"$(eid pg)"/log 2>/dev/null)
	t "Postgres recovered on its own: $(printf '%s\n' "$log" | grep -oE 'not properly shut down|redo done|ready to accept connections' | sort -u | tr '\n' ';')" 'printf "%s" "$log" | grep -q "ready to accept connections"'
	n=$(as pg psql -X -At -U postgres -d app -c 'select n from visits where id = 1' 2>&1)
	say "   visits in the database now: $n"
	DUMPS=/var/lib/nextgen/agent/volumes/$(sed -n 's/.*volume \([^ ]*\/\)\{0,1\}pg-dumps (\([^)]*\)): mounted.*/\2/p' <(journalctl -b -u nextgen-agent --no-pager -o cat) | tail -1)/data
	: >"$DUMPS/now"
	i=0
	until grep -q 'restore test ok\|FAILED' "$DUMPS/report" 2>/dev/null; do i=$((i + 1)); [ $i -gt 240 ] && break; sleep 0.5; done
	tail -3 "$DUMPS/report" | sed 's/^/   report: /'
	t "a dump is taken and the restore test passes with the app's table in it" 'grep -q "dump ok" "$DUMPS/report" && grep "restore test ok" "$DUMPS/report" | grep -q "visits [0-9]"'
	PW=$(password)
	where=""
	journalctl -b --no-pager -o cat | grep -qF -- "$PW" && where="$where journal"
	grep -rqF -- "$PW" /var/lib/nextgen /etc/nextgen 2>/dev/null && where="$where store-or-config"
	t "after the power-off too, the password is in no journal of this boot and no file under /var/lib/nextgen or /etc/nextgen" '[ -n "$PW" ] && [ -z "$where" ]'
	# The test bed stands for the owner's DNS host and authority: plain processes, not services,
	# so they are started again here. The zone's journal kept the records.
	TESTBED_NO_VG=1 TESTBED_DNS_LOCAL=127.0.0.1 bash "$TB" up >/dev/null 2>"$ST/tb.err"
	t "after the power-off, with the zone's server started again, $APP A $ADDR is still answered" 'untilA 30 "$APP" "$ADDR"'
	t "the ownership record survived the power-off" 'own "$APP" | grep -q "^\"nextgen cluster="'
	printf '{"changes":[{"op":"delete","kind":"route","name":"app"}]}' >"$ST/delapp.json"
	nx plan -f "$ST/delapp.json" --tenant $T
	say "   plan: $(printf '%s\n' "$OUT" | grep 'record removed' | cut -c1-200)"
	t "the route's delete plan says its record goes" 'printf "%s" "$OUT" | grep -q "record removed: A $APP -> $ADDR"'
	nx delete route app --tenant $T
	t "the route deleted: its record is gone from the zone's server within a minute, and the sign-in host's stays" 'untilA 60 "$APP" "" && [ "$(dq "$S")" = "$ADDR" ]'
	t "its ownership record went with it, and the sign-in host's stays" '[ -z "$(own "$APP")" ] && [ -n "$(own "$S")" ]'
	say "after: $PASSN passed, $FAILN failed"
	;;
clean)
	[ -f "$ST/provider.pid" ] && kill "$(cat "$ST/provider.pid")" 2>/dev/null
	pkill -f "$BIN debug oidc-provider" 2>/dev/null
	say "clean: $(bash "$INSTALL" remove --purge 2>&1 | tail -1)"
	for lv in $(lvs --noheadings -o lv_name "$VG" 2>/dev/null | grep -E '^ *ngv-'); do
		lvremove -q -y "$VG/$lv" >/dev/null && say "clean: removed logical volume $lv"
	done
	TESTBED_NO_VG=1 bash "$TB" down >/dev/null 2>&1 && say "clean: the test bed is down" || say "clean: testbed.sh down failed"
	rm -rf "$ST"
	;;
*)
	say "usage: home3.sh node setup | checks | after | clean" >&2
	exit 2
	;;
esac
