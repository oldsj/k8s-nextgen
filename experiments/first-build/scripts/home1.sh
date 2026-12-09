#!/usr/bin/env bash
# Level 1 of the home trial, end to end on one Linux machine (plans/home-trial.md, slice 9):
# the server, the agent and the gateway installed as units, a domain declared once, its
# wildcard issued by DNS challenge, and a seven-field page served over HTTPS with that
# certificate. It is also the draft of the trial's set-up instructions: each step is what the
# owner does, with the test bed standing in for the owner's DNS and Let's Encrypt.
#
#   . ../local.env; scripts/home1.sh     # on the laptop: build, then run inside STAGE4_VM
#   STAGE4_SSH=HOST scripts/home1.sh     # any Linux VM over ssh (scripts/stage4-vm.sh install)
#
# Inside, as root, it needs runsc (scripts/stage4-vm.sh install) and apt for the test bed.
# It uses scripts/home-trial/testbed.sh with TESTBED_NO_VG=1: Pebble as the authority and BIND
# as the DNS server, on loopback. It brings the test bed up and takes it down again, unless it
# was already up. It installs with scripts/home-trial/install.sh, and removes the
# installation at the end, pass or fail, with `install.sh remove --purge`. It refuses a machine
# marked live, and a machine that already has an installation.
#
# HOME1_ADDR is the gateway's address; by default the machine's first global IPv4 address.
# The image is pulled from docker.io, as in stage 4.
set -u

ROOT=$(cd "$(dirname "$0")/.." && pwd)
EX=$ROOT/examples/home1

say() { printf '%s\n' "$*"; }
skip() {
	say "SKIP home1: $*"
	[ "${STAGE4_REQUIRE:-0}" = 1 ] && exit 1
	exit 0
}
build() {
	BINL=$ROOT/bin/nextgen-linux-$1
	say "building $BINL"
	(cd "$ROOT" && GOOS=linux GOARCH=$1 nice -n 19 go build -p 2 -o "$BINL" ./cmd/nextgen) || {
		say "FAIL: go build" >&2
		exit 1
	}
}

if [ "${STAGE4_INSIDE:-0}" != 1 ] && ! { [ "$(uname -s)" = Linux ] && [ "$(id -u)" = 0 ]; }; then
	if [ -n "${STAGE4_SSH:-}" ]; then
		H=$STAGE4_SSH
		RD=/var/tmp/nextgen-home1
		case $(ssh -o BatchMode=yes -o ConnectTimeout=10 "$H" uname -m 2>/dev/null) in
		aarch64 | arm64) ARCH=arm64 ;;
		x86_64 | amd64) ARCH=amd64 ;;
		"") skip "the host named by STAGE4_SSH does not answer ssh" ;;
		*) skip "the host named by STAGE4_SSH is neither arm64 nor amd64" ;;
		esac
		build "$ARCH"
		{ tar -C "$ROOT" -cf - scripts/home1.sh scripts/home-trial examples/home1 |
			ssh -o BatchMode=yes "$H" "rm -rf $RD && mkdir -p $RD/bin && tar -C $RD -xf -" &&
			ssh -o BatchMode=yes "$H" "cat > $RD/bin/nextgen && chmod 755 $RD/bin/nextgen" <"$BINL"; } || {
			say "FAIL: copying to the host named by STAGE4_SSH" >&2
			exit 1
		}
		exec ssh -o BatchMode=yes "$H" "S=''; [ \"\$(id -u)\" = 0 ] || S='sudo -n'; \$S env STAGE4_INSIDE=1 \
NEXTGEN=$RD/bin/nextgen TMPDIR=/var/tmp HOME1_ADDR='${HOME1_ADDR:-}' bash $RD/scripts/home1.sh"
	fi
	command -v orb >/dev/null 2>&1 || skip "no orb, and this is not a Linux machine run as root"
	VM=${STAGE4_VM:-}
	[ -n "$VM" ] || skip "STAGE4_VM is not set (export it from experiments/local.env)"
	case $VM in nextgen-*) ;; *)
		say "FAIL: STAGE4_VM must start with nextgen-" >&2
		exit 1
		;;
	esac
	st=$(orb list 2>/dev/null | awk -v m="$VM" '$1 == m { print $2 }')
	[ -n "$st" ] || skip "no machine named $VM"
	[ "$st" = running ] || skip "the machine $VM is $st; this script does not start it"
	case $(orb -m "$VM" uname -m) in
	aarch64 | arm64) ARCH=arm64 ;;
	x86_64 | amd64) ARCH=amd64 ;;
	*) skip "the machine $VM is neither arm64 nor amd64" ;;
	esac
	build "$ARCH"
	say "running inside $VM"
	exec orb -m "$VM" -u root env STAGE4_INSIDE=1 NEXTGEN="$BINL" TMPDIR=/var/tmp \
		HOME1_ADDR="${HOME1_ADDR:-}" bash "$ROOT/scripts/home1.sh"
fi

# From here on: Linux, as root.
[ -e /etc/nextgen/live ] && {
	say "FAIL: /etc/nextgen/live marks this machine live; home1 does not run here" >&2
	exit 1
}
[ "$(uname -s)" = Linux ] && [ "$(id -u)" = 0 ] || {
	say "FAIL: home1 runs as root on Linux" >&2
	exit 1
}
for f in /etc/systemd/system/nextgen-server.service /etc/systemd/system/nextgen-agent.service /usr/local/bin/nextgen /etc/nextgen /var/lib/nextgen; do
	[ -e "$f" ] && {
		say "FAIL: $f exists: this machine has an installation, and home1 does not run over one" >&2
		exit 1
	}
done
command -v runsc >/dev/null 2>&1 || {
	say "FAIL: no runsc (scripts/stage4-vm.sh install installs it)" >&2
	exit 1
}
BIN=${NEXTGEN:-}
[ -n "$BIN" ] && [ -x "$BIN" ] || {
	say "FAIL: NEXTGEN must name the Linux binary" >&2
	exit 1
}

TMPROOT=${TMPDIR:-/tmp}
TMPROOT=${TMPROOT%/}
WORK=$(mktemp -d "$TMPROOT/ng-home1.XXXXXX")
TB=$ROOT/scripts/home-trial/testbed.sh
INSTALL=$ROOT/scripts/home-trial/install.sh
STEP=""
PASSED=0
TBOURS=0
LOOP=""
T0=$(date '+%Y-%m-%d %H:%M:%S')

step() { STEP=$1; say ""; say "== $1"; }
fail() {
	say "FAIL in step \"$STEP\": $*" >&2
	say "work directory kept: $WORK" >&2
	kill -TERM $$ 2>/dev/null
	exit 1
}
trap 'exit 1' TERM
cleanup() {
	[ -n "$LOOP" ] && kill "$LOOP" 2>/dev/null
	say ""
	say "cleaning up: $(bash "$INSTALL" remove --purge 2>&1 | tail -1)"
	if [ "$TBOURS" = 1 ]; then
		TESTBED_NO_VG=1 bash "$TB" down >/dev/null 2>&1 && say "the test bed is down" || say "testbed.sh down failed"
	fi
	[ "$PASSED" = 1 ] && rm -rf "$WORK"
}
trap cleanup EXIT
now_ms() { date +%s%3N; }

OUT=""
CODE=0
# nx WANT ARGS...: a client command against the installed server, as the owner.
nx() {
	local want=$1
	shift
	OUT=$(NEXTGEN_TOKEN=$(cat /etc/nextgen/owner.token) "$BIN" "$@" --server "http://127.0.0.1:7600" 2>&1)
	CODE=$?
	printf '%s\n' "$OUT" >>"$WORK/outputs"
	[ "$want" = any ] || [ "$CODE" = "$want" ] || fail "nextgen $* exited $CODE, want $want: $OUT"
}
need() { case $OUT in *"$1"*) ;; *) fail "${2:-output} lacks \"$1\": $OUT" ;; esac; }
# waitfor SECS PATTERN ARGS...: run the client command until its output matches PATTERN.
waitfor() {
	local secs=$1 pat=$2 i=0
	shift 2
	while :; do
		nx any "$@"
		[ "$CODE" = 0 ] && printf '%s\n' "$OUT" | grep -Eq "$pat" && return 0
		i=$((i + 1))
		[ $i -gt $((secs * 2)) ] && fail "after $secs s, nextgen $* shows no /$pat/: $OUT"
		sleep 0.5
	done
}
# fill FILE: an example with the test bed's values put in.
fill() {
	python3 -I - "$1" "$ZONE" "$TESTBED_DNS:$TESTBED_DNS_PORT" "$TESTBED_TSIG_NAME" "$TESTBED_ACME_DIRECTORY" \
		"$TESTBED_API_ROOT" "$NODE" "$ADDR" <<'EOF'
import json, sys
path, zone, dns, key, directory, root, node, addr = sys.argv[1:]
doc = json.load(open(path))
values = {"ZONE": zone, "WRONG_ZONE": "wrong." + zone, "DNS_SERVER": dns, "KEY_NAME": key,
          "DIRECTORY": directory, "ROOT_PEM": open(root).read(), "NODE": node, "ADDRESS": addr}
for c in doc["changes"]:
    for k, v in c["fields"].items():
        if isinstance(v, str) and v in values:
            c["fields"][k] = values[v]
print(json.dumps(doc))
EOF
}
# get HOST [PATH] [CURL ARGS]: one HTTPS request through the gateway, the certificate verified
# against the test authority's issuing root; prints the status code.
get() {
	local host=$1 path=${2:-/}
	shift 2 2>/dev/null || shift $#
	curl -sS -m 3 -o /dev/null -w '%{http_code}' --cacert "$TESTBED_ISSUING_ROOT" \
		--resolve "$host:443:$ADDR" --resolve "$host:80:$ADDR" "$@" "https://$host$path" 2>/dev/null
}
# served_cert: the SHA-256 fingerprint of the certificate the gateway serves for the page.
served_cert() {
	openssl s_client -connect "$ADDR:443" -servername "$PAGE" </dev/null 2>/dev/null |
		openssl x509 -noout -fingerprint -sha256 2>/dev/null | cut -d= -f2
}
# hammer FILE: a request every 50 ms until killed; each line "ms code".
hammer() {
	while :; do
		printf '%s %s\n' "$(now_ms)" "$(get "$PAGE" /)" >>"$1"
		sleep 0.05
	done
}
# tally FILE: requests, failures, and the longest gap between two answered requests with only
# failures between them, in ms.
tally() {
	awk '{ n++ } $2 != "200" { bad++; down = 1 } $2 == "200" { if (down && ok) { g = $1 - ok; if (g > m) m = g }; ok = $1; down = 0 }
		END { printf "%d requests, %d failed, longest gap %d ms\n", n, bad, m }' "$1"
}

ADDR=${HOME1_ADDR:-$(ip -4 -o addr show scope global | awk '{ split($4, a, "/"); print a[1]; exit }')}
[ -n "$ADDR" ] || fail "no global IPv4 address for the gateway; set HOME1_ADDR"
NODE=node-1
say "running on $(uname -s) $(uname -m), $(runsc --version 2>&1 | head -1)"

# The test bed: the authority and the DNS server, standing in for Let's Encrypt and the owner's
# DNS provider.
if TESTBED_NO_VG=1 bash "$TB" status >/dev/null 2>&1; then
	say "the test bed is already up; it is left up"
else
	TBOURS=1
	say "bringing the test bed up (Pebble and BIND, TESTBED_NO_VG=1)"
fi
TESTBED_NO_VG=1 bash "$TB" up >"$WORK/tb.env" 2>"$WORK/tb.err" || fail "testbed.sh up: $(tail -3 "$WORK/tb.err")"
set -a
. "$WORK/tb.env"
set +a
ZONE=$TESTBED_ZONE
PAGE=page.$ZONE

step "1. Install the server, the agent and the gateway"
# --dns-authority: the test bed's zone is not delegated, so the server asks its DNS server
# directly. On the trial, with a real zone, the flag is left out.
bash "$INSTALL" install --bin "$BIN" --node "$NODE" --secret-key "$WORK/secrets.key" \
	--server-flags "--dns-authority $TESTBED_DNS:$TESTBED_DNS_PORT" >"$WORK/install.out" 2>&1 ||
	fail "install.sh: $(tail -5 "$WORK/install.out")"
sed 's/^/    /' "$WORK/install.out"
for u in nextgen-server nextgen-agent nextgen-gateway; do
	[ "$(systemctl is-active $u)" = active ] || fail "$u is not active: $(journalctl -u $u -n 5 --no-pager -o cat)"
done
say "    the three units are active"
say "    the gateway runs as $(systemctl show -p User --value nextgen-gateway), with $(systemctl show -p AmbientCapabilities --value nextgen-gateway | tr 'A-Z' 'a-z') and nothing else"
[ -f "$WORK/secrets.key" ] && [ "$(stat -c %a "$WORK/secrets.key")" = 600 ] || fail "no secrets key, mode 0600, in the work directory"
say "    the secrets root key is the file given with --secret-key, mode 0600"
fill "$EX/edge.json" >"$WORK/edge.json"
nx 0 apply -f "$WORK/edge.json" --tenant root
need "insert gateway home" "the gateway's apply"
say "    the gateway home is declared at the node's address, and tenant home uses it by default"

step "2. The DNS credential as a secret, and the domain declared once"
nx 0 secret set tsig --tenant root <"$TESTBED_TSIG_SECRET_FILE"
need "secret tsig: version 1"
say "    $(printf '%s\n' "$OUT" | head -1), read from standard input"
fill "$EX/domain.json" >"$WORK/domain.json"
t0=$(now_ms)
nx 0 apply -f "$WORK/domain.json" --tenant root
need "insert domain trial"
waitfor 120 'certificate \*\.' decisions --from 1.0 --kind certificate
t1=$(now_ms)
journalctl -u nextgen-server --since "$T0" --no-pager -o cat | grep -q 'domain trial: the DNS self-check through rfc2136 passed' ||
	fail "no self-check line in the server's log"
say "    the DNS self-check through rfc2136 passed, then the wildcard was issued, $(((t1 - t0) / 1000)) s after the apply:"
for f in names issuer not_after renew_by; do
	nx 0 get certificate trial --tenant root --field "$f"
	say "      $f: $OUT"
done

step "3. The smallest page: a workload and a route"
FIELDS=$(python3 -I -c 'import json,sys; print(sum(len(c["fields"]) for c in json.load(open(sys.argv[1]))["changes"]))' "$EX/page.json")
say "    examples/home1/page.json: $(grep -c '' "$EX/page.json") lines, $FIELDS fields (image, command, ports; host, to, port, who)"
nx 0 plan -f "$EX/page.json" --tenant home
need "certificate: shared, *.$ZONE of domain trial" "the plan's certificate line"
printf '%s\n' "$OUT" | grep -q 'certificate (field [0-9]*) = "shared" *(default)' || fail "the plan does not mark certificate shared as the default: $OUT"
printf '%s\n' "$OUT" | grep -E '^ *(certificate|gateway:|its limits|where|who)' | sed 's/^ */    /'
nx 0 apply -f "$EX/page.json" --tenant home
need "insert route page"

step "4. The page over HTTPS, the certificate verified"
t0=$(now_ms)
i=0
until [ "$(get "$PAGE" /)" = 200 ]; do
	i=$((i + 1))
	[ $i -gt 600 ] && fail "the page did not answer within 60 s: $(curl -sS -m 3 --cacert "$TESTBED_ISSUING_ROOT" --resolve "$PAGE:443:$ADDR" "https://$PAGE/" 2>&1 | head -3)"
	sleep 0.1
done
say "    first 200 $(((($(now_ms) - t0)) / 1000)) s after the apply"
body=$(curl -sS -m 3 --cacert "$TESTBED_ISSUING_ROOT" --resolve "$PAGE:443:$ADDR" "https://$PAGE/")
[ "$body" = "hello from the home trial" ] || fail "the page said: $body"
say "    curl --cacert <the authority's root> --resolve $PAGE:443:<gateway> https://$PAGE/ -> $body"
openssl s_client -connect "$ADDR:443" -servername "$PAGE" </dev/null 2>/dev/null |
	openssl x509 -noout -enddate -ext subjectAltName 2>/dev/null | grep -E 'notAfter|DNS:' | sed 's/^ */    served: /'
FP=$(served_cert)
r=$(curl -sS -m 3 -o /dev/null -w '%{http_code} %{redirect_url}' --resolve "$PAGE:80:$ADDR" "http://$PAGE/a?b=1")
[ "$r" = "308 https://$PAGE/a?b=1" ] || fail "port 80 answered: $r"
say "    port 80: $r"

step "5. A route under no declared domain is refused at plan time"
nx 2 plan -f "$EX/outside.json" --tenant home
need "error[R0201] outside.host: no declared domain covers page.example.org"
printf '%s\n' "$OUT" | grep -E 'R0201|help:|declared domains' | sed 's/^/    /'

step "6. The agent killed, then the gateway restarted: the page keeps answering"
: >"$WORK/kill.txt"
hammer "$WORK/kill.txt" &
LOOP=$!
sleep 2
old=$(systemctl show -p MainPID --value nextgen-agent)
kill -9 "$old"
i=0
until journalctl -u nextgen-agent --since "$T0" --no-pager -o cat | grep -q '^took back 1 running'; do
	i=$((i + 1))
	[ $i -gt 300 ] && fail "the agent did not take its instance back within 30 s"
	sleep 0.1
done
sleep 3
kill "$LOOP"
wait "$LOOP" 2>/dev/null
LOOP=""
say "    agent killed with kill -9; systemd started a new one, which took back 1 running instance"
say "    across it: $(tally "$WORK/kill.txt")"
awk '$2 != "200" { bad++ } END { exit bad > 0 }' "$WORK/kill.txt" || fail "requests failed while the agent was down"
: >"$WORK/gw.txt"
hammer "$WORK/gw.txt" &
LOOP=$!
sleep 1
systemctl restart nextgen-gateway
sleep 2
kill "$LOOP"
wait "$LOOP" 2>/dev/null
LOOP=""
say "    gateway restarted: $(tally "$WORK/gw.txt")"
[ "$(get "$PAGE" /)" = 200 ] || fail "the page does not answer after the gateway's restart"
[ "$(served_cert)" = "$FP" ] || fail "the gateway serves another certificate after its restart"
say "    the page answers again with the same certificate (same SHA-256 fingerprint)"

step "7. The server restarted: no new order, and the page still answers"
nx 0 decisions --from 1.0 --kind certificate --count
before=$OUT
checks=$(journalctl -u nextgen-server --since "$T0" --no-pager -o cat | grep -c 'domain trial: the DNS self-check')
: >"$WORK/srv.txt"
hammer "$WORK/srv.txt" &
LOOP=$!
systemctl restart nextgen-server
sleep 10
kill "$LOOP"
wait "$LOOP" 2>/dev/null
LOOP=""
nx 0 decisions --from 1.0 --kind certificate --count
[ "$OUT" = "$before" ] || fail "certificate decisions went from $before to $OUT"
n=$(journalctl -u nextgen-server --since "$T0" --no-pager -o cat | grep -c 'domain trial: the DNS self-check')
[ "$n" = "$checks" ] || fail "the self-check ran again after the restart"
say "    10 s after the restart: still $OUT certificate decision, no self-check and no order"
say "    across it: $(tally "$WORK/srv.txt")"
[ "$(get "$PAGE" /)" = 200 ] && [ "$(served_cert)" = "$FP" ] || fail "the page does not answer with the same certificate"
say "    the page answers with the same certificate"

step "8. A wrong DNS credential on a second domain fails at set-up, in seconds"
printf '%s' "bm90LXRoZS10ZXN0LWJlZC1rZXk=" | { nx 0 secret set tsig-wrong --tenant root; }
fill "$EX/wrong.json" >"$WORK/wrong.json"
t0=$(now_ms)
nx 0 apply -f "$WORK/wrong.json" --tenant root
need "insert domain wrong"
nx 0 get domain wrong --tenant root --field id
id=$OUT
waitfor 30 'R0401' decisions --from 1.0 --target "$id" --kind diagnosis
say "    R0401 open $(((($(now_ms) - t0)) / 1000)) s after the apply:"
printf '%s\n' "$OUT" | grep R0401 | sed 's/^/      /'
printf '%s\n' "$OUT" | grep -q 'bad authentication\|BADSIG\|BADKEY\|NOTAUTH' || fail "R0401 does not name the refused signature: $OUT"

step "9. The route removed, then the domain"
NOTSHOWN=""
nx any delete route page --tenant home
if [ "$CODE" = 0 ]; then
	i=0
	until [ "$(get "$PAGE" /)" != 200 ]; do
		i=$((i + 1))
		[ $i -gt 100 ] && fail "the page is still served 10 s after its route was removed"
		sleep 0.1
	done
	say "    $PAGE is no longer served once its route is removed"
else
	# Delete is B's area: until a route can be deleted, this half of the step is not shown.
	say "    NOT SHOWN: 'nextgen delete route page --tenant home' exited $CODE: $OUT"
	NOTSHOWN="9 (removing the route)"
fi
nx any delete domain trial --tenant root
say "    delete domain trial: exit $CODE: $(printf '%s\n' "$OUT" | head -2 | tr '\n' ' ')"

step "10. No key and no DNS secret in any output, log or store"
tsig=$(tr -d '\n' <"$TESTBED_TSIG_SECRET_FILE")
journalctl -u nextgen-server -u nextgen-agent -u nextgen-gateway --since "$T0" --no-pager -o cat >"$WORK/journal.txt"
hits=$(grep -rlF -e "PRIVATE KEY" -e "$tsig" "$WORK" /var/lib/nextgen 2>/dev/null | grep -v "^$WORK/tb.env$" | grep -vx /var/lib/nextgen/agent/key)
[ -z "$hits" ] || fail "a key or the TSIG secret is in: $hits"
say "    no \"PRIVATE KEY\" and no TSIG secret in the commands' outputs, the three units' journals, or the store, except the agent's own identity key"

PASSED=1
say ""
if [ -n "$NOTSHOWN" ]; then
	say "PASS, with step $NOTSHOWN not shown"
else
	say "PASS"
fi
