#!/usr/bin/env bash
# What nobody had shown after level 2 (plans/home-trial.md, "Build log: shown after level 2"),
# on the trial machine. Each item is one short run.
#
#   . ../local.env; scripts/home-shown.sh signin     a new sign-in after a hard power-off
#   . ../local.env; scripts/home-shown.sh churn [N]  N applies of a changed workload (200), then
#                                                    memory, disk, leftovers, the log and the journal
#   . ../local.env; scripts/home-shown.sh memory [N] N applies (1000): memory every 100, and heap
#                                                    profiles at the start, half way and the end
#   . ../local.env; scripts/home-shown.sh restarts   a gateway and an agent restart during a
#                                                    WebSocket and during a long download
#
# From local.env: TRIAL_SSH, TRIAL_VM and SPIKE_HYPERV, as scripts/home3.sh. The power-off uses
# only the two commands scripts/home2-powercut.sh uses, on TRIAL_VM only. Each item starts from
# a fresh install by `home3.sh node setup` (the test bed, the domain, the test identity
# provider, Postgres and the app) and ends with `home3.sh node clean`. Names and addresses are
# never printed.
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
RD=/var/tmp/nextgen-home3 # home3.sh's directory on the machine: its setup and clean are reused
say() { printf '%s\n' "$*"; }

if [ "${1:-}" != node ]; then
	ITEM=${1:-}
	H=${TRIAL_SSH:-} VMNAME=${TRIAL_VM:-} HV=${SPIKE_HYPERV:-}
	die() { say "FAIL: $*" >&2; exit 1; }
	[ -n "$H" ] && [ -n "$VMNAME" ] && [ -n "$HV" ] || die "TRIAL_SSH, TRIAL_VM and SPIKE_HYPERV must be set (source experiments/local.env)"
	[ -n "${STAGE4_VM:-}" ] && [ "$VMNAME" = "$STAGE4_VM" ] && die "refusing: TRIAL_VM is STAGE4_VM"
	SSHO="-o BatchMode=yes -o ConnectTimeout=5 -o ServerAliveInterval=2 -o ServerAliveCountMax=3"
	r() { ssh $SSHO "$H" "sudo -n env VG=nextgen bash $RD/scripts/home-shown.sh node $*"; }
	COMMIT="$(cd "$ROOT" && git rev-parse --short HEAD) with $(cd "$ROOT" && git status --short . | wc -l | tr -d ' ') files changed in the tree"
	BINL=$ROOT/bin/nextgen-linux-amd64
	(cd "$ROOT" && GOOS=linux GOARCH=amd64 CGO_ENABLED=0 nice -n 19 go build -p 2 -o "$BINL" ./cmd/nextgen) || die "go build"
	(cd "$ROOT" && python3 -I examples/home3/make.py) || die "examples/home3/make.py"
	{ COPYFILE_DISABLE=1 tar --no-xattrs -C "$ROOT" -cf - scripts examples 2>/dev/null |
		ssh $SSHO "$H" "sudo -n rm -rf $RD/scripts $RD/examples $RD/bin; sudo -n mkdir -p $RD/bin && sudo -n tar -C $RD -xf - 2>/dev/null" &&
		ssh $SSHO "$H" "sudo -n tee $RD/bin/nextgen >/dev/null && sudo -n chmod 755 $RD/bin/nextgen" <"$BINL"; } || die "copying to the machine"
	say "== $ITEM, built from $COMMIT"
	[ "$ITEM" = fixes ] && say "   before the first start: $(r fwd)"
	r setup || { r clean; die "setup"; }
	case $ITEM in
	signin)
		r units || { r clean; die "units"; }
		r before
		boot0=$(ssh $SSHO "$H" cat /proc/sys/kernel/random/boot_id)
		t0=$(date +%s)
		ssh -o BatchMode=yes "$HV" 'powershell -NoProfile -Command -' >/dev/null 2>&1 <<EOF
Stop-VM -Name '$VMNAME' -TurnOff -Force
Start-VM -Name '$VMNAME'
EOF
		say "   hard power-off and start by the hypervisor (exit $?)"
		until boot=$(ssh $SSHO "$H" cat /proc/sys/kernel/random/boot_id 2>/dev/null) && [ -n "$boot" ] && [ "$boot" != "$boot0" ]; do
			[ $(($(date +%s) - t0)) -gt 600 ] && die "no new boot in 600 s"
			sleep 2
		done
		say "   a new boot answers ssh $(($(date +%s) - t0)) s after the power-off"
		r fresh
		rc=$?
		;;
	churn) r churn "${2:-200}"; rc=$? ;;
	memory)
		# Where the memory goes: N applies (1000), the memory every 100, and heap profiles at
		# the start, half way and the end, copied back to HEAPOUT (the scratchpad, not the tree).
		N=${2:-1000}
		r churn "$N" 100 "0,$((N / 2)),$N"
		rc=$?
		out=${HEAPOUT:-/tmp}/heap
		mkdir -p "$out" && ssh $SSHO "$H" "sudo -n tar -C /var/tmp -cf - nextgen-heap" | tar -C "$out" -xf - && say "   heap profiles in $out/nextgen-heap: $(ls "$out/nextgen-heap" | wc -l | tr -d ' ') files"
		;;
	fixes)
		# The two node fixes of this log: ended executions pruned (churn), and IPv6 forwarding
		# guarded like IPv4. The forwarding state before the first start was taken before setup.
		r units >/dev/null || die "units"
		r probe
		r before
		r churn "${2:-200}"
		say "   running: $(r fwd)"
		boot0=$(ssh $SSHO "$H" cat /proc/sys/kernel/random/boot_id)
		t0=$(date +%s)
		ssh -o BatchMode=yes "$HV" 'powershell -NoProfile -Command -' >/dev/null 2>&1 <<EOF
Stop-VM -Name '$VMNAME' -TurnOff -Force
Start-VM -Name '$VMNAME'
EOF
		until boot=$(ssh $SSHO "$H" cat /proc/sys/kernel/random/boot_id 2>/dev/null) && [ -n "$boot" ] && [ "$boot" != "$boot0" ]; do
			[ $(($(date +%s) - t0)) -gt 600 ] && die "no new boot in 600 s"
			sleep 2
		done
		sleep 20
		say "   after a hard power-off, before the agent started: $(ssh $SSHO "$H" "sudo -n tail -1 $RD/state/boot-probe")"
		say "   after a hard power-off, the agent running: $(r fwd)"
		r before
		rc=0
		;;
	restarts) r restarts; rc=$? ;;
	*) rc=2; say "unknown item $ITEM" ;;
	esac
	r clean
	exit $rc
fi

# ---- the machine, as root ----
shift
set -o pipefail
BIN=$RD/bin/nextgen
ST=$RD/state
TBS=$RD/scripts/home-trial/testbed.sh
H3=$RD/scripts/home3.sh
PP=19443
ISSUER=https://localhost:$PP
CLIENT=nextgen-trial
T=home
OUT=""
nx() { OUT=$(NEXTGEN_TOKEN=$(cat /etc/nextgen/owner.token) "$BIN" "$@" --server http://127.0.0.1:7600 2>&1); }
pass() { say "PASS $*"; }
fail() { say "FAIL $*"; FAILN=$((FAILN + 1)); }
FAILN=0
load() {
	set -a
	. "$ST/tb.env"
	set +a
	ZONE=$(cat "$ST/zone") ADDR=$(cat "$ST/addr")
	APP=app.$ZONE
	STREAM=stream.$ZONE
	CT=(--connect-to "$APP:443:$ADDR:443" --connect-to "sign-in.$ZONE:443:$ADDR:443" --connect-to "$STREAM:443:$ADDR:443")
}
# signin JAR: the whole sign-in as a browser does it, following every redirect with cookies
# kept: the app, the provider, the callback on the sign-in host, the hand-over, the app again.
# Prints the HTTP code of the last answer and its page in $ST/page.
signin() {
	curl -sS -m 30 -L --max-redirs 8 -b "$1" -c "$1" -H 'Accept: text/html' --cacert "$ST/roots.pem" "${CT[@]}" \
		-o "$ST/page" -w '%{http_code} after %{num_redirects} redirects' "https://${2:-$APP}/" 2>&1
}
cookieof() { awk -F'\t' -v h="$2" '($1==h || $1=="#HttpOnly_" h) && $6=="__Host-nextgen-sign-in" {print $7}' "$1" | tail -1; }
rss() { local p; p=$(systemctl show -p MainPID --value "$1"); [ "${p:-0}" != 0 ] && awk '/^VmRSS/ {print $2}' "/proc/$p/status" || echo 0; }
# measure: one line of the numbers that could grow without bound.
measure() {
	local A=/var/lib/nextgen/agent
	printf 'server_rss_kib %s agent_rss_kib %s gateway_rss_kib %s store_kib %s images_kib %s exec_dirs %s exec_kib %s bundles %s agent_log_kib %s netns %s sandboxes %s lvs %s nft_lines %s cgroups %s journal %s\n' \
		"$(rss nextgen-server)" "$(rss nextgen-agent)" "$(rss nextgen-gateway)" \
		"$(du -sk /var/lib/nextgen/server | cut -f1)" "$(du -sk /var/lib/nextgen/images | cut -f1)" \
		"$(ls $A/exec | wc -l)" "$(du -sk $A/exec | cut -f1)" "$(find $A/exec -maxdepth 2 -name bundle -type d | wc -l)" \
		"$(du -k $A/log | cut -f1)" "$(ip netns list | wc -l)" "$(runsc --root /run/nextgen/runsc list -quiet 2>/dev/null | wc -l)" \
		"$(lvs --noheadings nextgen 2>/dev/null | wc -l)" "$(nft list table inet nextgen 2>/dev/null | wc -l)" \
		"$(find /sys/fs/cgroup -maxdepth 3 -type d -name '*nextgen*' 2>/dev/null | wc -l)" \
		"$(journalctl --disk-usage 2>/dev/null | grep -o '[0-9.]*[KMG]' | head -1)"
}
provider_args() {
	printf '%s debug oidc-provider --listen 127.0.0.1:%s --issuer %s --client-id %s --client-secret-file %s --redirect-uri %s --ca-out %s' \
		"$BIN" $PP "$ISSUER" $CLIENT "$ST/client-secret" "https://sign-in.$ZONE/.nextgen/sign-in/callback" "$ST/provider-root.pem"
}

case ${1:-} in
setup)
	bash "$H3" node setup || exit 1
	;;
units)
	load
	TESTBED_NO_VG=1 bash "$TBS" units | sed 's/^/   /' || exit 1
	# The test provider makes a new TLS root and new signing keys at each start, and has no
	# flag to keep them (cmd/nextgen/debug_oidc.go). The work-around is in its unit only: after
	# each start, the identity provider is declared again with the new root, so the control
	# plane reads the provider again, keys included.
	cat >"$ST/provider-post.sh" <<EOF
#!/bin/bash
# After each start of the test provider: wait until it answers under its new root, then
# declare the identity provider again with that root.
for i in \$(seq 100); do
	curl -fsS -m 2 --cacert $ST/provider-root.pem -o /dev/null $ISSUER/.well-known/openid-configuration 2>/dev/null && break
	sleep 0.3
done
cat $ST/issuing-root.pem $ST/provider-root.pem >$ST/roots.pem
python3 -I -c 'import json, sys; print(json.dumps({"changes": [{"op": "put", "kind": "identity_provider", "name": "home", "fields": {"issuer": sys.argv[1], "client_id": sys.argv[2], "client_secret": "oidc", "ca": open(sys.argv[3]).read()}}]}))' $ISSUER $CLIENT $ST/provider-root.pem >$ST/idp.json
for i in \$(seq 120); do
	NEXTGEN_TOKEN=\$(cat /etc/nextgen/owner.token) $BIN apply -f $ST/idp.json --tenant root --server http://127.0.0.1:7600 >$ST/provider-post.out 2>&1 && exit 0
	sleep 1
done
exit 1
EOF
	kill "$(cat "$ST/provider.pid")" 2>/dev/null
	pkill -f "$BIN debug oidc-provider" 2>/dev/null
	sleep 0.5
	# shellcheck disable=SC2046
	bash "$TBS" provider-unit "$ST/provider-post.sh" -- $(provider_args) | sed 's/^/   /' || exit 1
	sync
	;;
before)
	load
	# Just after the provider's unit started it again under a new root, the first tries may fail
	# while the control plane reads the provider again: the time and the first answer are shown.
	t0=$(date +%s)
	: >"$ST/jar0"
	first=$(signin "$ST/jar0")
	res=$first i=0
	until grep -q 'Hello, test-person-1\.' "$ST/page"; do
		i=$((i + 1))
		[ $i -ge 60 ] && break
		sleep 2
		: >"$ST/jar0"
		res=$(signin "$ST/jar0")
	done
	grep -q 'Hello, test-person-1\.' "$ST/page" && pass "before the power-off, with the units: a new person signs in: $res, $(($(date +%s) - t0)) s after the provider's restart (the first try: $first)" ||
		fail "the sign-in before the power-off: $res"
	;;
fresh)
	load
	t0=$(date +%s)
	say "   units at first look: $(systemctl is-active ng-testbed-named ng-testbed-pebble ng-testbed-oidc nextgen-server nextgen-agent nextgen-gateway | tr '\n' ' ')"
	: >"$ST/jar1"
	i=0
	until res=$(signin "$ST/jar1") && grep -q 'Hello, test-person-1\.' "$ST/page"; do
		i=$((i + 1))
		[ $i -ge 180 ] && break
		: >"$ST/jar1"
		sleep 2
	done
	if grep -q 'Hello, test-person-1\.' "$ST/page"; then
		pass "with no hand, a person who was never signed in (an empty cookie jar) signs in after the power-off: $res, $(($(date +%s) - t0)) s after ssh came back; the page: \"$(sed 's/<[^>]*>/ /g' "$ST/page" | tr -s ' ' | sed 's/^ //' | head -c 120)\""
	else
		fail "no new sign-in within 360 s: $res; $(head -c 300 "$ST/page")"
		journalctl -b -u ng-testbed-oidc --no-pager -o cat | tail -5 | sed 's/^/   oidc: /'
		journalctl -b -u nextgen-gateway --no-pager -o cat | tail -5 | sed 's/^/   gateway: /'
	fi
	say "   the provider unit started $(journalctl -b -u ng-testbed-oidc --no-pager -o cat | grep -c 'Started') time(s) this boot; its post step: $(tail -1 "$ST/provider-post.out" 2>/dev/null)"
	exit $FAILN
	;;
churn)
	load
	N=${2:-200} EVERY=${3:-50} PROFAT=",${4:-},"
	# heap: with NEXTGEN_TEST_HOOKS=1 (home3.sh sets it), SIGUSR2 makes the server and the agent
	# write a heap profile and a line of Go memory statistics under /var/tmp/nextgen-heap.
	heap() {
		local u p
		for u in nextgen-server nextgen-agent; do
			p=$(systemctl show -p MainPID --value $u)
			[ "${p:-0}" != 0 ] && kill -USR2 "$p"
		done
		sleep 3
		for f in $(ls -t /var/tmp/nextgen-heap/*.txt | head -2); do say "   heap at $1: $(basename "$f" .txt | cut -d- -f1) $(cut -d' ' -f2- "$f")"; done
	}
	# mem: resident memory split into anonymous (heap, stacks) and file-backed (the store's
	# mapped file and the binary), and the store's files.
	mem() {
		local u p
		for u in nextgen-server nextgen-agent; do
			p=$(systemctl show -p MainPID --value $u)
			printf '%s anon_kib %s file_kib %s; ' "${u#nextgen-}" "$(awk '/^RssAnon/ {print $2}' /proc/$p/status)" "$(awk '/^RssFile/ {print $2}' /proc/$p/status)"
		done
		printf 'store files: %s\n' "$(find /var/lib/nextgen/server -type f -size +64k -printf '%f %k KiB, ' | sed 's/, $//')"
	}
	# The churned workload prints 40 KiB at each start, so its logs are not empty.
	churn() { printf '{"changes":[{"op":"put","kind":"workload","name":"churn","fields":{"image":"docker.io/library/busybox:1.37","user":"1000","command":["sh","-c","i=0; while [ $i -lt 640 ]; do echo churn %s line $i 0123456789012345678901234567890123456789012345678901; i=$((i+1)); done; exec sleep 2147483647"]}}]}' "$1" >"$ST/churn.json"; }
	churn 0
	nx apply -f "$ST/churn.json" --tenant $T || { say "FAIL churn: $OUT"; exit 1; }
	for i in $(seq 120); do nx view workload churn --tenant $T --field ready; [ "$OUT" = ready ] && break; sleep 0.5; done
	sleep 10
	say "before: $(measure)"
	[ "$EVERY" != 50 ] && say "   $(mem)"
	case $PROFAT in *,0,*) heap 0 ;; esac
	t0=$(date +%s) slow=0
	for i in $(seq 1 "$N"); do
		churn "$i"
		nx apply -f "$ST/churn.json" --tenant $T || say "apply $i: $OUT"
		# Wait for the new generation to be ready, at most 30 s, as a person changing it would.
		for j in $(seq 60); do
			nx view workload churn --tenant $T --field instance.generation
			g=$OUT
			nx view workload churn --tenant $T --field ready
			[ "$g" = $((i + 1)) ] && [ "$OUT" = ready ] && break
			sleep 0.5
		done
		[ "$j" = 60 ] && slow=$((slow + 1))
		if [ $((i % EVERY)) = 0 ]; then
			say "after $i applies ($(($(date +%s) - t0)) s): $(measure)"
			[ "$EVERY" != 50 ] && say "   $(mem)"
		fi
		case $PROFAT in *,$i,*) heap "$i" ;; esac
	done
	sleep 15
	say "after $N applies and 15 s: $(measure)"
	say "   generations not ready within 30 s: $slow; the churned workload's generation now $(nx view workload churn --tenant $T --field instance.generation; say "$OUT")"
	# The log cap and the journal, and no secret value anywhere but the ramfs.
	A=/var/lib/nextgen/agent
	say "logs: the largest execution log $(find $A/exec -name 'log*' -type f -printf '%s\n' | sort -n | tail -1) bytes; all execution logs $(find $A/exec -name 'log*' -type f -printf '%s\n' | awk '{s+=$1} END {print s}') bytes in $(find $A/exec -name 'log*' -type f | wc -l) files; the agent's own log $(stat -c %s $A/log) bytes; the journal $(journalctl --disk-usage | grep -o '[0-9.]*[KMG]' | head -1) (nextgen units: $(journalctl -u 'nextgen-*' --no-pager -o cat | wc -c) bytes)"
	found=0 n=0
	for f in $(find /run/nextgen/secrets -type f 2>/dev/null); do
		v=$(cat "$f")
		[ ${#v} -ge 12 ] || continue
		n=$((n + 1))
		if grep -rqF -- "$v" /var/lib/nextgen /etc/nextgen/*.env /var/tmp/nextgen-images 2>/dev/null; then found=$((found + 1)); say "FAIL a secret value (from $(basename "$(dirname "$f")")/$(basename "$f")) is in a file on disk"; fi
		if journalctl --no-pager -o cat | grep -qF -- "$v"; then found=$((found + 1)); say "FAIL a secret value (from $(basename "$f")) is in the journal"; fi
	done
	v=$(cat "$ST/client-secret")
	if journalctl --no-pager -o cat | grep -qF -- "$v" || grep -rqF -- "$v" /var/lib/nextgen 2>/dev/null; then found=$((found + 1)); say "FAIL the provider's client secret is in the journal or under /var/lib/nextgen"; fi
	[ "$found" = 0 ] && say "PASS no secret value ($n delivered values of at least 12 characters, and the provider's client secret) is in the journal, under /var/lib/nextgen or in the env files" || exit 1
	;;
restarts)
	load
	python3 -I - "$ZONE" >"$ST/stream.json" <<'PY'
import json, sys
zone = sys.argv[1]
# A WebSocket echo (101, then cat) and a long download: 60 MiB at about 2 MiB/s, 30 s.
script = r"""cat > /tmp/h.sh <<'EOF'
#!/bin/sh
b=
while IFS= read -r l; do l=${l%?}; [ -z "$l" ] && break; b="$b$l
"; done
[ -n "$b" ] || exit 0
case $b in
*[Uu]pgrade:\ websocket*)
	printf 'HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=\r\n\r\n'
	exec cat ;;
"GET /big "*)
	printf 'HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\nContent-Length: 62914560\r\nConnection: close\r\n\r\n'
	i=0; while [ $i -lt 60 ]; do head -c 1048576 /dev/zero; sleep 0.5; i=$((i+1)); done ;;
*) printf 'HTTP/1.1 200 OK\r\nContent-Length: 3\r\nConnection: close\r\n\r\nok\n' ;;
esac
EOF
chmod 755 /tmp/h.sh; exec nc -n -lk -p 8080 -e /tmp/h.sh"""
print(json.dumps({"changes": [
    {"op": "put", "kind": "workload", "name": "stream", "fields": {"image": "docker.io/library/busybox:1.37", "user": "1000", "command": ["sh", "-c", script], "ports": [{"port": 8080}]}},
    {"op": "put", "kind": "route", "name": "stream", "fields": {"host": "stream." + zone, "to": "stream", "port": 8080, "who": "signed-in"}}]}))
PY
	nx apply -f "$ST/stream.json" --tenant $T || { say "FAIL stream: $OUT"; exit 1; }
	for i in $(seq 120); do nx view workload stream --tenant $T --field ready; [ "$OUT" = ready ] && break; sleep 0.5; done
	: >"$ST/jar2"
	for i in $(seq 30); do res=$(signin "$ST/jar2" "$STREAM"); grep -q '^ok' "$ST/page" && break; : >"$ST/jar2"; sleep 2; done
	C=$(cookieof "$ST/jar2" "$STREAM")
	[ -n "$C" ] && say "   signed in at $STREAM: $res" || { say "FAIL no sign-in at $STREAM: $res"; exit 1; }
	cat >"$ST/ws.py" <<'PY'
import socket, ssl, sys, time
host, addr, cookie, ca, secs = sys.argv[1:6]
t0 = time.time()
ctx = ssl.create_default_context(cafile=ca)
s = ctx.wrap_socket(socket.create_connection((addr, 443), timeout=5), server_hostname=host)
s.sendall(("GET /ws HTTP/1.1\r\nHost: %s\r\nCookie: __Host-nextgen-sign-in=%s\r\nConnection: Upgrade\r\nUpgrade: websocket\r\n"
           "Sec-WebSocket-Version: 13\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n" % (host, cookie)).encode())
head = b""
while b"\r\n\r\n" not in head:
    c = s.recv(4096)
    if not c:
        break
    head += c
print("handshake: " + head.split(b"\r\n")[0].decode(errors="replace"))
ok = 0
s.settimeout(3)
while time.time() - t0 < float(secs):
    msg = b"ping %d\n" % ok
    try:
        s.sendall(msg)
        got = b""
        while len(got) < len(msg):
            c = s.recv(len(msg) - len(got))
            if not c:
                raise EOFError("closed by the other end")
            got += c
        ok += 1
    except Exception as e:
        print("after %.1f s and %d echoes: %s: %s" % (time.time() - t0, ok, type(e).__name__, e))
        sys.exit(0)
    time.sleep(0.5)
print("open for %.0f s: %d echoes, none lost" % (time.time() - t0, ok))
PY
	for unit in nextgen-gateway nextgen-agent; do
		python3 -I "$ST/ws.py" "$STREAM" "$ADDR" "$C" "$ST/roots.pem" 25 >"$ST/ws.out" 2>&1 &
		wp=$!
		curl -sS -m 60 --cacert "$ST/roots.pem" "${CT[@]}" -H "Cookie: __Host-nextgen-sign-in=$C" -o /dev/null \
			-w '%{http_code} %{size_download}' "https://$STREAM/big" >"$ST/dl.out" 2>"$ST/dl.err" &
		dp=$!
		sleep 8
		t=$(date +%s%3N)
		systemctl restart "$unit"
		say "== $unit restarted 8 s into a WebSocket and a 60 MiB download (systemctl restart took $(($(date +%s%3N) - t)) ms)"
		wait $wp
		say "   WebSocket: $(tr '\n' ';' <"$ST/ws.out")"
		wait $dp
		say "   download: curl exit $?, $(cat "$ST/dl.out") bytes of 62914560; $(tr '\n' ' ' <"$ST/dl.err" | cut -c1-160)"
		sleep 3
		python3 -I "$ST/ws.py" "$STREAM" "$ADDR" "$C" "$ST/roots.pem" 3 >"$ST/ws2.out" 2>&1
		say "   a new WebSocket right after, with the same cookie: $(tr '\n' ';' <"$ST/ws2.out")"
	done
	;;
fwd)
	# Both families' forwarding: the setting, the agent's marker, and the guard in its table.
	t=$(nft list table inet nextgen 2>/dev/null)
	g4=no g6=no
	printf '%s\n' "$t" | grep -q 'meta nfproto ipv4 iifname != "ngh\*" oifname != "ngh\*" drop' && g4=yes
	printf '%s\n' "$t" | grep -q 'meta nfproto ipv6 iifname != "ngh\*" oifname != "ngh\*" drop' && g6=yes
	echo "ipv6 forwarding $(cat /proc/sys/net/ipv6/conf/all/forwarding) marker $(test -e /run/nextgen/ipv6-forwarding && echo yes || echo no) guard $g6; ipv4 forwarding $(cat /proc/sys/net/ipv4/ip_forward) marker $(test -e /run/nextgen/ipv4-forwarding && echo yes || echo no) guard $g4; table $([ -n "$t" ] && echo yes || echo no)"
	;;
probe)
	# At every boot, before the agent starts: the same line as fwd, into state/boot-probe.
	cp "$RD/scripts/home-shown.sh" "$ST/home-shown.sh"
	cat >/etc/systemd/system/ng-boot-probe.service <<UNIT
[Unit]
Description=home trial: forwarding state before the agent starts
Before=nextgen-agent.service
[Service]
Type=oneshot
ExecStart=/bin/sh -c 'RDX=$RD bash $ST/home-shown.sh node fwd >>$ST/boot-probe'
[Install]
WantedBy=multi-user.target
UNIT
	systemctl daemon-reload && systemctl enable ng-boot-probe.service >/dev/null 2>&1
	sync
	;;
clean)
	bash "$H3" node clean
	rm -rf /var/tmp/nextgen-heap
	systemctl disable ng-boot-probe.service >/dev/null 2>&1
	rm -f /etc/systemd/system/ng-boot-probe.service
	systemctl daemon-reload
	echo "after clean: $(bash "$RD/scripts/home-shown.sh" node fwd)"
	;;
*) say "node PHASE: setup | units | before | fresh | clean"; exit 2 ;;
esac
