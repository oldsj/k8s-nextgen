#!/usr/bin/env bash
# shellcheck disable=SC2016 # commands quoted to run on a machine
# second-disagree.sh: release 12's slice X (plans/release-12.md, "X. When the machines disagree";
# plans/second-node.md, slice X): the two real nodes of slice N, wired to the control plane, made
# to disagree in five ways, each measured once, its seconds printed in a note above its PASS line.
#
#   scripts/second-disagree.sh
#
# It needs NODEPATH_A_SSH and NODEPATH_B_SSH, two fresh machines as ssh hosts, and
# NODEPATH_SSH_CONFIG, if set, the ssh configuration file for them, each from the environment or
# experiments/local.env, and none printed: the same names and the same machines as
# scripts/second-path.sh wired. Each is a fresh Ubuntu 24.04 (amd64) with passwordless sudo, the
# network to fetch packages and one image, nothing of nextgen installed, and the two reach each
# other directly over IPv4, on TCP 7643 and UDP 51820. Without them it prints SKIP and exits 0.
#
# The set-up is second-path.sh wired's, cut to what the steps need: the bundle on both, a cluster
# on A (sudo ./nextgen/install), install node node-2, install --join on B; then busybox workloads
# placed by declared memory: srv (1Gi, serving 8080, with a stream of timestamps at
# /cgi-bin/stream) on node-1, and page (a public route on node-1's gateway) and cli (calls srv) on
# node-2. Each connection is cut with a table of its own, inet ngx-cut, on B, for the one port and
# A's address, added and removed by the script; no service a step is about is stopped.
#   X.1  node-2's connection to the control plane cut (TCP 7643 to and from A) with the tunnel
#        up: cli's calls to srv answer throughout; node-2's session expires; nothing is placed
#        again and R0117 opens on page and cli naming node-2 (decision 4); the cut ended, the
#        seconds until node-2's agent is welcomed to its next session
#   X.2  the tunnel cut (UDP 51820 to and from A) with the control connection up: node-2 stays
#        in the same session past the expiry and page stays ready; cli's calls to srv fail; what
#        says so (R0118 on cli or srv, a line in either agent's log, nextgen node's path) and
#        when, and the age of each device's last handshake; the cut ended, the seconds until a
#        call answers again
#   X.3  cli's call to srv removed while a connection from cli streams from srv: the seconds
#        until node-2 (the caller's) and node-1 (the callee's) each hold neither the call nor the
#        address for it, each read on the machine every 0.1 s; a new connection then refused; the
#        stream's last line, stamped by srv, against the apply
#   X.4  node-2 removed (token remove, then node remove): page and cli are placed again on node-1
#        with their addresses. The only move the build has that keeps an instance's address: a
#        revision, a lost execution and a lifted hold place on the same node, and a new workload
#        has a new identity and so a new address. Sampled on each machine every 0.1 s: how long
#        each node's peer accepts page's and cli's addresses; that no sample has an address on a
#        local interface and in a peer at once; that no packet reaches node-2's copy of page
#        after node remove returned (a capture on its interface)
#   X.5  the same removal: the seconds until node-2's peer leaves node-1's device; then a
#        WireGuard device on B with node-2's old key, claiming node-2's address, gets no
#        handshake from node-1 and no connection to srv
# The bounds are set from the first run (plans/release-12.md, Not settled 4; "Build log: X"). The
# two machines' clocks are compared once through the laptop; each figure across the machines is
# corrected by it, and the offset is printed.
#
# Its work folder on each machine is /var/tmp/nextgen-disagree, removed at the end with what the
# steps made (the cut table, captures, samplers, the stream, the WireGuard device in a namespace
# of its own). The cluster on A is left installed, and node-2 is removed by X.4; the last line
# says how to remove the rest. It installs tcpdump when missing, and leaves it. It never creates,
# starts, stops or deletes a machine. A step that fails prints FAIL and the script goes on; it
# exits 1 if any failed.
set -u

ROOT=$(cd "$(dirname "$0")/.." && pwd)
say() { printf '%s\n' "$*"; }
STEP=setup FAILED=0 DONE=0
TMPROOT=${TMPDIR:-/tmp}
TMPROOT=${TMPROOT%/}
WORK=$(mktemp -d "$TMPROOT/second-disagree.XXXXXX")
MASK="s/^\$//"
mask() { sed -e "$MASK"; }
step() { STEP=$1; say ""; say "== $1"; }
die() {
	say "FAIL in \"$STEP\": $*" | mask >&2
	say "work folder kept: $WORK" >&2
	exit 1
}
pass() { say "PASS $*" | mask; }
bad() { say "FAIL $*" | mask; FAILED=1; }
note() { say "  $*" | mask; }
CLEAN=""
cleanup() {
	[ -n "$CLEAN" ] && [ -z "${PATH_KEEP:-}" ] && eval "$CLEAN"
	[ "$FAILED" = 0 ] && [ "$DONE" = 1 ] && rm -rf "$WORK"
}
trap cleanup EXIT
trap 'exit 1' INT TERM

if [ -f "$ROOT/../local.env" ]; then
	for v in NODEPATH_A_SSH NODEPATH_B_SSH NODEPATH_SSH_CONFIG; do
		eval "[ -n \"\${$v:-}\" ]" || eval "$v=\$(sed -n 's/^\\(export \\)\\{0,1\\}$v=//p' \"\$ROOT/../local.env\" | tail -1 | tr -d '\"')"
	done
fi
if [ -z "${NODEPATH_A_SSH:-}" ] || [ -z "${NODEPATH_B_SSH:-}" ]; then
	say "SKIP X.1 to X.5: NODEPATH_A_SSH and NODEPATH_B_SSH are not set: no machines"
	DONE=1
	exit 0
fi

# The bounds, set from the first run ("Build log: X"): each is the first run's figure with room.
B_X1_NEXT=45   # X.1: the cut's end to the next session (5.6 and 6.4 s measured; the reconnect's cap is 30 s, a dial 5 s)
B_X2_SAYS=60   # X.2: how long the step waits for something to say the tunnel is cut
B_X3=5         # X.3: the apply to each node holding neither the call nor its address (0.2 s measured)
B_X45=5        # X.4, X.5: the removal to the peer's change on node-1 (0.5 to 0.6 s measured)

# ---- dlib.sh: run as root on each machine ------------------------------------------------------
cat >"$WORK/dlib.sh" <<'SH'
W=/var/tmp/nextgen-disagree/w
AD=/var/lib/nextgen/agent
mkdir -p $W
cmd=$1
shift
case $cmd in
fresh)
	[ -e /etc/nextgen/live ] && { echo "marked live (/etc/nextgen/live)"; exit 0; }
	for p in /etc/nextgen /var/lib/nextgen /usr/local/bin/nextgen; do [ -e $p ] && { echo "holds a nextgen install ($p)"; exit 0; }; done
	[ "$(uname -m)" = x86_64 ] || { echo "not amd64"; exit 0; }
	echo "fresh $(ip -o -4 route get 192.0.2.1 | sed -n 's/.* src \([0-9.]*\).*/\1/p') $(hostname)"
	;;
tools) # tcpdump, for the captures: installed when missing, and left
	if ! command -v tcpdump >/dev/null; then
		{ DEBIAN_FRONTEND=noninteractive apt-get -qq install -y tcpdump || { apt-get -qq update && DEBIAN_FRONTEND=noninteractive apt-get -qq install -y tcpdump; }; } >/dev/null 2>&1 || { echo "tcpdump could not be installed"; exit 1; }
		echo "installed tcpdump"
	fi
	;;
ms) date +%s%3N ;;
pub) [ -f $AD/path.key ] && nextgen debug path key --dir $AD 2>/dev/null ;;
allowed) wg show nextgen-wg allowed-ips 2>/dev/null ;;
hs) wg show nextgen-wg latest-handshakes 2>/dev/null ;;
counter) nft list counter inet nextgen-path "$1" 2>/dev/null | awk '/packets/ {print $2}' ;;
set) nft list set inet nextgen-path "$1" 2>/dev/null ;;
rx) # rx EID ARGS...: a command in an instance's sandbox
	e=$1
	shift
	runsc --root /run/nextgen/runsc exec "$e" "$@"
	;;
vethof) ip -6 route show "$1/128" | sed -n 's/.* dev \([^ ]*\).*/\1/p' | head -1 ;;
log) journalctl -u nextgen-agent.service --since "@$1" -o cat 2>/dev/null ;; # log SECS: the agent's lines since epoch SECS
welcomed) # welcomed MS SECS: the time of the agent's first "welcomed" line after MS, waiting up to SECS
	end=$(($(date +%s) + $2))
	while :; do
		l=$(journalctl -u nextgen-agent.service --since "@$(($1 / 1000))" -o short-unix 2>/dev/null | grep ' welcomed ' |
			awk -v t="$1" '{split($1, a, "."); ms = a[1] * 1000 + substr(a[2] "000", 1, 3); if (ms >= t) {print ms, $0; exit}}')
		[ -n "$l" ] && { echo "$l"; exit 0; }
		[ "$(date +%s)" -lt $end ] || { echo timeout; exit 0; }
		sleep 0.2
	done
	;;
cut) # cut tcp|udp PORT PEER: drop PORT to and from PEER, both ways, in a table of the script's own
	nft -f - <<EOF || exit 1
table inet ngx-cut {
  chain input { type filter hook input priority -50; policy accept;
    ip saddr $3 $1 sport $2 drop
    ip saddr $3 $1 dport $2 drop
  }
  chain output { type filter hook output priority -50; policy accept;
    ip daddr $3 $1 dport $2 drop
    ip daddr $3 $1 sport $2 drop
  }
}
EOF
	date +%s%3N
	;;
uncut) nft delete table inet ngx-cut 2>/dev/null; date +%s%3N ;;
until) # until SECS CONDITION: the time CONDITION first holds, read every 0.1 s, or timeout
	end=$(($(date +%s) + $1))
	while :; do
		bash -c "$2" >/dev/null 2>&1 && { date +%s%3N; exit 0; }
		[ "$(date +%s)" -lt $end ] || { echo timeout; exit 0; }
		sleep 0.1
	done
	;;
applyt) # applyt FILE TENANT: the time, then the apply
	date +%s%3N
	nextgen apply -f "$1" --tenant "$2" >$W/applyt.out 2>&1 || { echo "apply failed: $(tail -3 $W/applyt.out)"; exit 1; }
	;;
stream) # stream EID URL: wget in the sandbox, its body to /tmp/stream.out there, in the background
	setsid -f runsc --root /run/nextgen/runsc exec "$1" wget -q -O /tmp/stream.out "$2" </dev/null >$W/stream.err 2>&1
	;;
streamstop) pkill -f 'wget -q -O /tmp/stream.out' ; true ;;
sampler) # sampler NAME SECS KEY ADDR...: every 0.1 s a line: the time, whether KEY is a peer, the device, then for each ADDR whether a peer allows it and whether a route puts it on an instance's interface
	n=$1 secs=$2 key=$3
	shift 3
	rm -f $W/$n.stop
	: >$W/$n.s
	end=$(($(date +%s) + secs))
	while [ "$(date +%s)" -lt $end ] && [ ! -e $W/$n.stop ]; do
		t=$(date +%s%3N)
		al=$(wg show nextgen-wg allowed-ips 2>/dev/null)
		line="$t $(printf '%s\n' "$al" | grep -cF "$key") $([ -e /sys/class/net/nextgen-wg ] && echo 1 || echo 0)"
		for a in "$@"; do
			line="$line $(printf '%s\n' "$al" | grep -cF "$a/128") $(ip -6 route show "$a/128" 2>/dev/null | grep -c ' dev ngh')"
		done
		echo "$line" >>$W/$n.s
		sleep 0.1
	done
	;;
samplerbg) setsid -f bash "$0" sampler "$@" </dev/null >/dev/null 2>&1 ;;
samplerstop) touch $W/"$1".stop; sleep 0.3; cat $W/"$1".s ;;
pageloop) # pageloop NAME SECS GW: the page through the gateway every 0.3 s: the time, and ok or fail
	setsid -f bash -c 'end=$(($(date +%s) + $2)); while [ "$(date +%s)" -lt $end ] && [ ! -e '"$W"'/$1.stop ]; do
		t=$(date +%s%3N); b=$(curl -s -m 2 --cacert /var/tmp/nextgen-disagree/root.pem --resolve page.home.internal:443:$3 https://page.home.internal/)
		[ -n "$b" ] && [ "$b" = "$(cat /var/tmp/nextgen-disagree/mark)" ] && echo "$t ok" || echo "$t fail"; sleep 0.3; done >'"$W"'/$1.p' _ "$@" </dev/null >/dev/null 2>&1
	;;
pagestop) touch $W/"$1".stop; sleep 2.5; cat $W/"$1".p ;;
cap) # cap NAME IFACE FILTER: a capture in the background, written to W/NAME.pcap
	setsid -f tcpdump -i "$2" -nn -U -w "$W/$1.pcap" "$3" </dev/null >"$W/$1.cap.out" 2>&1
	for _ in $(seq 50); do grep -q listening "$W/$1.cap.out" && exit 0; sleep 0.1; done
	echo "tcpdump did not start: $(cat "$W/$1.cap.out")"; exit 1
	;;
capstop) pkill -INT -f "tcpdump -i .* -w $W/$1.pcap"; sleep 0.5 ;;
capts) tcpdump -tt -nn -r "$W/$1.pcap" 2>/dev/null | awk '{split($1, a, "."); print a[1] * 1000 + substr(a[2] "000", 1, 3)}' ;;
savekey) (umask 077; wg show nextgen-wg private-key >$W/oldkey) && [ -s $W/oldkey ] && echo saved ;;
ghost) # ghost PEERKEY ENDPOINT CLAIM TARGET: a WireGuard device in a namespace of its own, with the saved key, claiming CLAIM, its peer allowed TARGET
	ns=ngx-ghost
	ip netns del $ns 2>/dev/null
	set -e
	ip netns add $ns
	ip link add ngx-gwg type wireguard
	wg set ngx-gwg private-key $W/oldkey listen-port 51999 peer "$1" endpoint "$2" allowed-ips "$4/128"
	ip link set ngx-gwg netns $ns
	ip -n $ns link set lo up
	ip -n $ns addr add "$3/128" dev ngx-gwg nodad
	ip -n $ns link set ngx-gwg up
	ip -n $ns -6 route add "$4/128" dev ngx-gwg
	echo made
	;;
ghostdo) ip netns exec ngx-ghost timeout 5 bash -c "exec 3<>/dev/tcp/$1/$2" 2>/dev/null && echo open || echo closed ;;
ghosths) ip netns exec ngx-ghost wg show ngx-gwg latest-handshakes | cut -f2 ;;
clean) # what the steps left: the cut, captures, samplers, the stream, the ghost; the bundle stays, for install remove
	nft delete table inet ngx-cut 2>/dev/null
	ip netns del ngx-ghost 2>/dev/null
	pkill -f 'wget -q -O /tmp/stream.out' 2>/dev/null
	pkill -INT -f "tcpdump -i .* -w $W/" 2>/dev/null
	touch $W/stop-all; for f in $W/*.s $W/*.p; do [ -e "$f" ] && touch "${f%.*}.stop"; done
	sleep 0.5
	pkill -f 'nextgen-disagree/dlib.sh sampler' 2>/dev/null
	rm -rf --one-file-system $W
	rm -f /var/tmp/nextgen-disagree/node-2.cred /var/tmp/nextgen-disagree/*.json /var/tmp/nextgen-disagree/b.tar.gz
	echo "the cut, captures and files removed"
	;;
*) echo "dlib.sh: no command $cmd"; exit 1 ;;
esac
SH

# ---- the laptop's side --------------------------------------------------------------------------
NWD=/var/tmp/nextgen-disagree
SSHO=(-o BatchMode=yes -o ConnectTimeout=10 -o ServerAliveInterval=15 -o ServerAliveCountMax=8 -o LogLevel=ERROR)
[ -n "${NODEPATH_SSH_CONFIG:-}" ] && SSHO=(-F "$NODEPATH_SSH_CONFIG" "${SSHO[@]}")
# shellcheck disable=SC2029 # the commands are this script's, expanded here on purpose
sshA() { ssh "${SSHO[@]}" "$NODEPATH_A_SSH" "$@"; }
# shellcheck disable=SC2029
sshB() { ssh "${SSHO[@]}" "$NODEPATH_B_SSH" "$@"; }
dA() { sshA "sudo -n bash $NWD/dlib.sh $(printf '%q ' "$@")"; }
dB() { sshB "sudo -n bash $NWD/dlib.sh $(printf '%q ' "$@")"; }
nx() { sshA "sudo -n nextgen $(printf '%q ' "$@")"; } # the command-line tool on A, as root (the owner)
vf() { nx view workload "$2" --tenant "$1" --field "$3" 2>/dev/null; }
eid() { printf '%s-%010d' "$(vf "$1" "$2" instance.id)" "$(vf "$1" "$2" instance.generation)"; }
# fetch TENANT NAME URL: wget in an instance's sandbox on B; prints the body, fails as wget does
fetch() { dB rx "$(eid "$1" "$2")" wget -q -T 3 -O - "$3" 2>/dev/null; }
# secs MS: milliseconds as seconds, one decimal
secs() { awk -v m="$1" 'BEGIN {printf "%.1f", m / 1000}'; }
lms() { python3 -I -c 'import time; print(int(time.time() * 1000))'; }
# put TENANT NAME FIELDS NODE [MORE]: one workload of busybox, applied with --wait; it must be placed on NODE
put() {
	local got out
	printf '{"changes":[{"op":"put","kind":"workload","name":"%s","fields":{"image":"docker.io/library/busybox:1.37","user":"1000",%s}}%s]}\n' "$2" "$3" "${5:-}" | sshA "cat >$NWD/$2.json"
	out=$(nx apply -f "$NWD/$2.json" --tenant "$1" --wait 2>&1) || die "apply of $1/$2: $(say "$out" | tail -4)"
	got=$(vf "$1" "$2" instance.node)
	[ "$got" = "$4" ] || die "$1/$2 was placed on ${got:-no node}, not $4: the steps need it there (the placement rule: least declared memory placed, ties by name)"
	note "$1/$2 placed on $got"
}
pageget() { sshA "curl -s -m 5 --cacert $NWD/root.pem --resolve page.home.internal:443:$GWR https://page.home.internal/"; }
# waitf SECS TENANT NAME FIELD WANT: until the workload's field reads WANT
waitf() {
	local end=$((SECONDS + $1))
	until [ "$(vf "$2" "$3" "$4")" = "$5" ]; do [ $SECONDS -lt $end ] || return 1; sleep 1; done
}

step "setup: two fresh machines, the bundle, a cluster on A, node-2 joined"
for m in A B; do
	r=$("ssh$m" "mkdir -p $NWD && cat >$NWD/dlib.sh && sudo -n bash $NWD/dlib.sh fresh" <"$WORK/dlib.sh" 2>&1)
	case $r in "fresh "*) ;; *) die "machine $m refused: ${r:-does not answer over ssh}" ;; esac
	# shellcheck disable=SC2034 # read by the eval below
	read -r _ a h <<<"$r"
	eval "ADDR_$m=\$a HOST_$m=\$h"
done
[ -n "$ADDR_A" ] && [ -n "$ADDR_B" ] || die "a machine has no IPv4 default route"
MASK="s/$ADDR_A/A-ADDRESS/g; s/$ADDR_B/B-ADDRESS/g; s/$HOST_A/A-HOST/g; s/$HOST_B/B-HOST/g; s/$NODEPATH_A_SSH/A-HOST/g; s/$NODEPATH_B_SSH/B-HOST/g"
CLEAN="dA clean >/dev/null 2>&1; dB clean >/dev/null 2>&1"
BUNDLE=$(cd "$ROOT" && bash scripts/first/bundle.sh --out "$WORK" 2>"$WORK/bundle.err" | tail -1)
[ -f "$BUNDLE" ] || die "scripts/first/bundle.sh: $(tail -3 "$WORK/bundle.err")"
for m in A B; do
	"ssh$m" "cd $NWD && cat >b.tar.gz && tar xzf b.tar.gz" <"$BUNDLE" || die "copying the bundle to $m"
	r=$("d$m" tools) || die "tools on $m: $r"
done
OUT=$(sshA "cd $NWD && sudo -n ./nextgen/install" 2>&1) || die "install on A: $(say "$OUT" | tail -5)"
note "A: $(say "$OUT" | grep '^install: done' | mask)"
OUT=$(sshA "cd $NWD && sudo -n ./nextgen/install node node-2" 2>&1) || die "install node node-2: $(say "$OUT" | tail -5)"
KEY_A=$(dA pub)
[ -n "$KEY_A" ] || die "no public key in A's path.key"
sshA "cat $NWD/node-2.cred" | sshB "umask 077 && cat >$NWD/node-2.cred" || die "copying node-2.cred to B"
OUT=$(sshB "cd $NWD && sudo -n ./nextgen/install --join node-2.cred" 2>&1) || die "install --join on B: $(say "$OUT" | tail -6 | mask)"
note "B: $(say "$OUT" | grep '^install: done' | mask)"
KEY_B=$(dB pub)
[ -n "$KEY_B" ] || die "no public key in B's path.key"
MASK="$MASK; s|$KEY_A|KEY-A|g; s|$KEY_B|KEY-B|g"
end=$((SECONDS + 60))
until [ "$(nx get node_session node-1 --tenant root --field mesh_key 2>/dev/null)" = "$KEY_A" ] && [ "$(nx get node_session node-2 --tenant root --field mesh_key 2>/dev/null)" = "$KEY_B" ]; do
	[ $SECONDS -lt $end ] || die "the node_sessions do not hold both keys 60 s after the join"
	sleep 1
done
N1=$(nx node node-1 --field address) N2=$(nx node node-2 --field address)

step "setup: srv on node-1; page (a route on node-1's gateway) and cli (calls srv) on node-2"
MARK="nextgen-disagree-marker-$(od -An -N8 -tx1 /dev/urandom | tr -d ' \n')"
say "$MARK" | sshA "cat >$NWD/mark"
# srv: a page at /, and a stream of its own clock's time every 0.1 s at /cgi-bin/stream.
SRVSH=$(printf '%s\n' 'echo srv >/tmp/index.html' 'mkdir -p /tmp/cgi-bin' \
	'printf "#!/bin/sh\necho Content-Type: text/plain\necho\nwhile :; do date +%%s.%%N; sleep 0.1; done\n" >/tmp/cgi-bin/stream' \
	'chmod 755 /tmp/cgi-bin/stream' 'exec httpd -f -p 8080 -h /tmp' | base64 | tr -d '\n')
put home srv '"command":["sh","-c","echo '"$SRVSH"' | base64 -d >/tmp/s.sh && exec sh /tmp/s.sh"],"ports":[{"port":8080}],"memory":"1Gi"' node-1
put home page '"command":["sh","-c","echo '"$MARK"' >/tmp/index.html && exec httpd -f -p 8080 -h /tmp"],"ports":[{"port":8080}],"memory":"256Mi"' node-2 \
	',{"op":"put","kind":"route","name":"page","fields":{"host":"page.home.internal","to":"page","port":8080,"who":"public","certificate":"cluster"}}'
CLI='"command":["sh","-c","echo cli >/tmp/index.html && exec httpd -f -p 8080 -h /tmp"],"ports":[{"port":8080}],"memory":"256Mi"'
put home cli "$CLI"',"calls":["srv"]' node-2
SRV6=$(vf home srv instance.address) PAGE6=$(vf home page instance.address) CLI6=$(vf home cli instance.address)
MASK="$MASK; s/$N1/N1/g; s/$N2/N2/g; s/$SRV6/SRV6/g; s/$PAGE6/PAGE6/g; s/$CLI6/CLI6/g"
note "node-1 N1: srv SRV6; node-2 N2: page PAGE6, cli CLI6 (calls srv)"
nx authority root 2>/dev/null | sshA "cat >$NWD/root.pem"
GW=$(nx get gateway home --tenant root --field address)
GWR=$GW
case $GW in *:*) GWR="[$GW]" ;; esac
end=$((SECONDS + 90))
until [ "$(pageget)" = "$MARK" ] && [ "$(fetch home cli http://srv:8080/)" = srv ]; do
	[ $SECONDS -lt $end ] || die "90 s after the placements, the page through the gateway or cli's call to srv does not answer: devices A '$(dA allowed | mask | tr '\t' ' ')', B '$(dB allowed | mask | tr '\t' ' ')'"
	sleep 1
done
note "the page answers through node-1's gateway, and cli reaches srv by name"
# The clocks: B's less A's, each read through the laptop at the middle of its round trip, best of three.
OFF=$(for _ in 1 2 3; do
	t0=$(lms) a=$(dA ms) t1=$(lms) t2=$(lms) b=$(dB ms) t3=$(lms)
	echo "$(((t1 - t0) + (t3 - t2))) $(((b - (t2 + t3) / 2) - (a - (t0 + t1) / 2)))"
done | sort -n | head -1)
read -r OFF_RTT OFF <<<"$OFF"
note "B's clock less A's: ${OFF} ms (two round trips of ${OFF_RTT} ms in all); figures across the machines are corrected by it"

# ---- X.1 ----------------------------------------------------------------------------------------
step "X.1 node-2's connection to the control plane cut, the tunnel up"
SESS0=$(nx node node-2 --field session)
G_PAGE=$(vf home page instance.generation) G_CLI=$(vf home cli instance.generation)
TC=$(dB cut tcp 7643 "$ADDR_A") || die "the cut on B"
TCA=$((TC - OFF))
ok=0 tries=0 gw=0 gwt=0 TEXP="" r0117="" GWF=""
end=$((SECONDS + 100))
while [ $SECONDS -lt $end ]; do
	[ "$(fetch home cli http://srv:8080/)" = srv ] && ok=$((ok + 1))
	tries=$((tries + 1))
	if [ "$(pageget)" = "$MARK" ]; then gw=$((gw + 1)); elif [ -z "$GWF" ]; then GWF=$(dA ms); fi
	gwt=$((gwt + 1))
	if [ -z "$TEXP" ] && [ "$(nx node node-2 --field expires_in_ms)" = 0 ]; then TEXP=$(dA ms); fi
	if [ -n "$TEXP" ] && [ "$(vf home page diagnosis.code)" = R0117 ] && [ "$(vf home cli diagnosis.code)" = R0117 ]; then
		r0117=$(dA ms)
		break
	fi
	sleep 1
done
# Two more calls with R0117 open, then the cut ends.
for _ in 1 2; do
	[ "$(fetch home cli http://srv:8080/)" = srv ] && ok=$((ok + 1))
	tries=$((tries + 1))
done
L0117=$(vf home page diagnosis.line)
T0117=$(nx view workload page --tenant home 2>/dev/null | grep -o 'it stays on node [^:;]*' | head -1)
RDY1=$(nx view workload page --tenant home 2>/dev/null | sed -n 's/^  ready *//p')
NODE_PAGE=$(vf home page instance.node) NODE_CLI=$(vf home cli instance.node)
G_PAGE1=$(vf home page instance.generation) G_CLI1=$(vf home cli instance.generation)
TU=$(dB uncut) || die "ending the cut on B"
W1=$(dB welcomed "$TU" 90)
SESS1=$(nx node node-2 --field session)
note "the cut, on B for TCP 7643 to and from A: cli's calls to srv answered $ok of $tries; the page through node-1's gateway answered $gw of $gwt"
[ -n "$GWF" ] && note "the page through node-1's gateway first failed $(secs $((GWF - TCA))) s after the cut began, while page ran on node-2 and the tunnel was up"
[ -n "$TEXP" ] && note "node-2's session expired $(secs $((TEXP - TCA))) s after the cut began (read every two seconds or so on A); R0117 open on page and cli $(secs $((r0117 - TCA))) s after it"
note "page: $L0117; its then: \"${T0117:-none}\"; its readiness, as the gateway's node is sent it: $RDY1"
note "after: page on $NODE_PAGE generation $G_PAGE1 (was $G_PAGE), cli on $NODE_CLI generation $G_CLI1 (was $G_CLI)"
X1NEXT=""
case $W1 in timeout | "") note "node-2's agent was not welcomed within 90 s of the cut's end" ;;
*)
	X1NEXT=$((${W1%% *} - TU))
	note "the cut's end to node-2's next session: $(secs "$X1NEXT") s, read from node-2's agent log ($(say "$W1" | sed 's/^[0-9]* [0-9.]* [^ ]* [^ ]* //' | mask)); session $SESS0 before, $SESS1 after"
	;;
esac
end=$((SECONDS + 30))
until [ -z "$(vf home page diagnosis.code)" ] && [ -z "$(vf home cli diagnosis.code)" ]; do [ $SECONDS -lt $end ] || break; sleep 1; done
note "R0117 on page and cli after the next session: '$(vf home page diagnosis.code)' and '$(vf home cli diagnosis.code)'"
if [ "$ok" = "$tries" ] && [ "$tries" -ge 5 ] && [ -n "$TEXP" ] && [ -n "$r0117" ] && [ "$NODE_PAGE $NODE_CLI" = "node-2 node-2" ] &&
	[ "$G_PAGE1 $G_CLI1" = "$G_PAGE $G_CLI" ] && case $L0117 in *node-2*) true ;; *) false ;; esac && [ "$T0117" = "it stays on node node-2" ] &&
	[ -n "$X1NEXT" ] && [ "$X1NEXT" -le $((B_X1_NEXT * 1000)) ] && [ -n "$SESS1" ] && [ "$SESS1" != "$SESS0" ]; then
	pass "X.1 the node's connection to the control plane cut with the tunnel up: calls across the path go on; the node's session expires and the control plane decides what decision 4 says; the seconds from the cut's end to the node's next session are printed"
else
	bad "X.1 (above; the bound for the next session is $B_X1_NEXT s)"
fi
end=$((SECONDS + 60))
until [ "$(pageget)" = "$MARK" ] && [ "$(fetch home cli http://srv:8080/)" = srv ]; do [ $SECONDS -lt $end ] || die "after X.1 the page or cli's call does not answer within 60 s"; sleep 1; done

# ---- X.2 ----------------------------------------------------------------------------------------
step "X.2 the tunnel cut, the control connection up"
# Each agent logs one line when a peer in use has had no handshake past the bound, and one when
# it has a handshake again (plans/release-12.md, "Build log: the cut tunnel's log line"). The cut
# is held at least B_X2_SAYS and until both agents have said so, up to B_X2_LINE.
B_X2_LINE=200 # the cut's start to each agent's line: a session's keys are refused 180 s after its handshake, and the agent looks every 5 s
B_X2_BACK=45  # the cut's end to each agent's line that the handshake is back: a keepalive every 25 s, a look every 5 s
CUTRE=' path: peer [^ ]+ has had no handshake'
BACKRE=' path: peer [^ ]+ has a handshake again'
# x2lines A|B SECS MS: the agent's lines from MS on (its own clock), read from epoch SECS, each as "MS LINE"
x2lines() {
	"ssh$1" "sudo -n journalctl -u nextgen-agent.service --since @$2 -o short-unix 2>/dev/null" |
		sed -n 's/^\([0-9]*\)\.\([0-9][0-9][0-9]\)[0-9]* [^ ]* [^ ]*: /\1\2 /p' | while read -r ms l; do
		[ "$ms" -ge "$3" ] && printf '%s %s\n' "$ms" "$l"
	done
}
SESS0=$(nx node node-2 --field session)
TC=$(dB cut udp 51820 "$ADDR_A") || die "the cut on B"
TCA=$((TC - OFF))
stay=0 polls=0 rdy=0 fail=0 tries=0 gwok=0 SAYS="" SAYST="" CLA="" CLB=""
end=$((SECONDS + B_X2_SAYS)) last=$((SECONDS + B_X2_LINE))
while [ $SECONDS -lt $end ] || { [ $SECONDS -lt $last ] && { [ -z "$CLA" ] || [ -z "$CLB" ]; }; }; do
	s=$(nx node node-2 --field session) e=$(nx node node-2 --field expires_in_ms)
	polls=$((polls + 1))
	[ "$s" = "$SESS0" ] && [ "${e:-0}" -gt 0 ] && stay=$((stay + 1))
	[ "$(vf home page ready)" = ready ] && rdy=$((rdy + 1))
	[ "$(fetch home cli http://srv:8080/)" = srv ] || fail=$((fail + 1))
	tries=$((tries + 1))
	[ "$(pageget)" = "$MARK" ] && gwok=$((gwok + 1))
	if [ -z "$SAYS" ]; then
		for w in cli srv; do
			c=$(vf home $w diagnosis.code)
			[ -n "$c" ] && { SAYS="$w: $c $(vf home $w diagnosis.line)"; SAYST=$(dA ms); }
		done
		la=$(dA log $((TCA / 1000)) | grep -E '^path: ' | grep -v 'no change' | head -2)
		lb=$(dB log $((TC / 1000)) | grep -E '^path: ' | grep -v 'no change' | head -2)
		[ -n "$la$lb" ] && [ -z "$SAYS" ] && { SAYS="agent log: A '$la' B '$lb'"; SAYST=$(dA ms); }
	fi
	[ -n "$CLA" ] || CLA=$(x2lines A $((TCA / 1000)) "$TCA" | grep -E "$CUTRE" | head -1)
	[ -n "$CLB" ] || CLB=$(x2lines B $((TC / 1000)) "$TC" | grep -E "$CUTRE" | head -1)
	sleep 1
done
TE=$(dA ms)
HA=$(dA hs | cut -f2) HB=$(dB hs | cut -f2) NA=$(dA ms) NB=$(dB ms)
PATHF=$(nx node node-2 --field path)
NCA=$(x2lines A $((TCA / 1000)) "$TCA" | grep -cE "$CUTRE") NCB=$(x2lines B $((TC / 1000)) "$TC" | grep -cE "$CUTRE")
TU=$(dB uncut) || die "ending the cut on B"
SU=$SECONDS
back=""
end=$((SECONDS + 60))
while [ $SECONDS -lt $end ]; do
	[ "$(fetch home cli http://srv:8080/)" = srv ] && { back=$(dB ms); break; }
	sleep 0.5
done
BLA="" BLB=""
while [ $SECONDS -lt $((SU + B_X2_BACK)) ] && { [ -z "$BLA" ] || [ -z "$BLB" ]; }; do
	[ -n "$BLA" ] || BLA=$(x2lines A $(((TU - OFF) / 1000)) $((TU - OFF)) | grep -E "$BACKRE" | head -1)
	[ -n "$BLB" ] || BLB=$(x2lines B $((TU / 1000)) "$TU" | grep -E "$BACKRE" | head -1)
	[ -n "$BLA" ] && [ -n "$BLB" ] || sleep 1
done
note "the cut, on B for UDP 51820 to and from A, held $(secs $((TE - TCA))) s (the session's expiry is 30 s): node-2 in session $SESS0 with time left at $stay of $polls reads; page ready at $rdy of $polls; cli's calls to srv failed $fail of $tries; the page through node-1's gateway answered $gwok of $polls"
if [ -n "$SAYS" ]; then
	note "what said so: $SAYS, $(secs $((SAYST - TCA))) s after the cut began"
else
	note "what said so: nothing in $(secs $((TE - TCA))) s: no diagnosis on cli or srv, no line in either agent's log but \"no change\", and nextgen node node-2 reads path '$PATHF'"
fi
note "each device's last handshake when the cut ended: node-1's $(((NA / 1000) - ${HA:-0})) s ago, node-2's $(((NB / 1000) - ${HB:-0})) s ago (nextgen debug path show prints it)"
[ -n "$back" ] && note "the cut's end to cli's call answering again: $(secs $((back - TU))) s" || note "cli's call did not answer within 60 s of the cut's end"
[ -n "$CLA" ] && note "node-1's agent said the tunnel is cut $(secs $((${CLA%% *} - TCA))) s after the cut began: ${CLA#* }" ||
	note "node-1's agent logged no line that the tunnel is cut in $(secs $((TE - TCA))) s (the bound is $B_X2_LINE s)"
[ -n "$CLB" ] && note "node-2's agent said the tunnel is cut $(secs $((${CLB%% *} - TC))) s after the cut began: ${CLB#* }" ||
	note "node-2's agent logged no line that the tunnel is cut in $(secs $((TE - TCA))) s (the bound is $B_X2_LINE s)"
note "lines that the tunnel is cut while it lasted: node-1's agent $NCA, node-2's $NCB (one a change, not one a look); nextgen node node-2 reads path '$PATHF', since the node's report carries none of it"
[ -n "$BLA" ] && note "node-1's agent said the handshake is back $(secs $((${BLA%% *} + OFF - TU))) s after the cut's end: ${BLA#* }" ||
	note "node-1's agent logged no line that the handshake is back within $B_X2_BACK s of the cut's end"
[ -n "$BLB" ] && note "node-2's agent said the handshake is back $(secs $((${BLB%% *} - TU))) s after the cut's end: ${BLB#* }" ||
	note "node-2's agent logged no line that the handshake is back within $B_X2_BACK s of the cut's end"
if [ "$stay" = "$polls" ] && [ "$polls" -ge 5 ] && [ "$rdy" = "$polls" ] && [ "$fail" = "$tries" ] && [ "$tries" -ge 5 ] && [ -n "$back" ] &&
	[ -n "$CLA" ] && [ -n "$CLB" ] && [ "$NCA" = 1 ] && [ "$NCB" = 1 ] && [ -n "$BLA" ] && [ -n "$BLB" ]; then
	pass "X.2 the tunnel cut with the control connection up: the node stays in session and reports; calls across fail; what says so, and after how long, is printed"
else
	bad "X.2 (above)"
fi
end=$((SECONDS + 60))
until [ "$(pageget)" = "$MARK" ]; do [ $SECONDS -lt $end ] || die "after X.2 the page does not answer within 60 s"; sleep 1; done

# ---- X.3 ----------------------------------------------------------------------------------------
step "X.3 cli's call to srv removed, a connection from cli open"
[ "$(dB set calls | grep -cF "$SRV6")" -ge 1 ] && [ "$(dA set callers | grep -cF "$CLI6")" -ge 1 ] ||
	die "before X.3, node-2's calls set does not name srv or node-1's callers set does not name cli"
dB stream "$(eid home cli)" "http://srv:8080/cgi-bin/stream"
sleep 3
S0=$(dB rx "$(eid home cli)" sh -c 'wc -l </tmp/stream.out' 2>/dev/null | tr -d ' ')
[ "${S0:-0}" -gt 5 ] || die "the stream from srv to cli holds ${S0:-no} lines after 3 s"
printf '{"changes":[{"op":"put","kind":"workload","name":"cli","fields":{"image":"docker.io/library/busybox:1.37","user":"1000",%s}}]}\n' "$CLI" | sshA "cat >$NWD/cli-nocall.json"
CB="! nft list set inet nextgen-path calls | grep -qF '$SRV6' && ! wg show nextgen-wg allowed-ips | grep -qF '$SRV6/128'"
CA="! nft list set inet nextgen-path callers | grep -qF '$CLI6' && ! wg show nextgen-wg allowed-ips | grep -qF '$CLI6/128'"
dB until 60 "$CB" >"$WORK/x3b" &
PB=$!
dA until 60 "$CA" >"$WORK/x3a" &
PA=$!
sleep 1
T3=$(dA applyt "$NWD/cli-nocall.json" home) || die "apply of cli with no call: $T3"
wait $PB $PA
X3B=$(cat "$WORK/x3b") X3A=$(cat "$WORK/x3a")
d0=$(dB counter drop_out) l0=$(dB counter drop_leak)
nc=$(fetch home cli http://srv:8080/)
d1=$(dB counter drop_out) l1=$(dB counter drop_leak)
sleep 3
LAST=$(dB rx "$(eid home cli)" sh -c 'tail -1 /tmp/stream.out' 2>/dev/null)
S1=$(dB rx "$(eid home cli)" sh -c 'wc -l </tmp/stream.out' 2>/dev/null | tr -d ' ')
sleep 2
S2=$(dB rx "$(eid home cli)" sh -c 'wc -l </tmp/stream.out' 2>/dev/null | tr -d ' ')
dB streamstop >/dev/null
LASTMS=$(awk -v l="$LAST" 'BEGIN {split(l, a, "."); printf "%d", a[1] * 1000 + substr(a[2] "000", 1, 3)}')
ok3=1
case $X3B in timeout | "") note "node-2 still holds the call or srv's address 60 s after the apply"; ok3=0 ;;
*) X3BS=$((X3B - OFF - T3)); note "node-2, the caller's node: neither the call to srv nor srv's address $(secs $X3BS) s after the apply" ;; esac
case $X3A in timeout | "") note "node-1 still holds cli as a caller or its address 60 s after the apply"; ok3=0 ;;
*) X3AS=$((X3A - T3)); note "node-1, the callee's node: neither cli as a caller nor cli's address $(secs $X3AS) s after the apply" ;; esac
note "a new connection from cli to srv then: $([ -z "$nc" ] && echo refused || echo "answered '$nc'"); node-2's drop_out +$((d1 - d0)), drop_leak +$((l1 - l0))"
if [ "${S2:-0}" = "${S1:-0}" ] && [ -n "$LAST" ]; then
	note "the connection open before: $S0 lines when the apply was made; its last line, stamped by srv, $(secs $((LASTMS - T3))) s from the apply's start (less than 0 is before it); nothing after it ($S1 lines, then $S2): it stopped"
else
	note "the connection open before: $S0 lines, then $S1, then $S2: it stays open (last line $(secs $((LASTMS - T3))) s after the apply)"
fi
[ "$ok3" = 1 ] && [ "$X3BS" -le $((B_X3 * 1000)) ] && [ "$X3AS" -le $((B_X3 * 1000)) ] || ok3=0
if [ "$ok3" = 1 ] && [ -z "$nc" ] && [ -n "$LAST" ]; then
	pass "X.3 a declared call removed: the seconds until the caller's node and the callee's node each refuse a new connection, and whether a connection open before stays open and for how long, are printed"
else
	bad "X.3 (above; the bound is $B_X3 s)"
fi

T3B=$(dA applyt "$NWD/cli.json" home) || die "cli's call put back: $T3B"
end=$((SECONDS + 60))
until [ "$(fetch home cli http://srv:8080/)" = srv ] && dA allowed | grep -qF "$CLI6/128"; do [ $SECONDS -lt $end ] || die "cli's call put back does not answer within 60 s"; sleep 1; done
note "cli's call to srv put back, and answering"

# ---- X.4 and X.5: node-2 removed -----------------------------------------------------------------
step "X.4 and X.5 node-2 removed: page and cli placed again on node-1, with their addresses"
G_PAGE=$(vf home page instance.generation) G_CLI=$(vf home cli instance.generation)
VPAGE=$(dB vethof "$PAGE6")
[ -n "$VPAGE" ] || die "no route on node-2 names page's interface"
r=$(dB savekey) || die "saving node-2's key: $r"
dB cap x4 "$VPAGE" "ip6 and dst host $PAGE6 and (src host $N1 or src host $SRV6)" >/dev/null || die "the capture on page's interface on node-2"
dA samplerbg sa 120 "$KEY_B" "$PAGE6" "$CLI6"
dB samplerbg sb 120 "$KEY_A" "$PAGE6" "$CLI6"
dA pageloop pl 120 "$GWR"
sleep 2
T4=$(dA ms)
OUT=$(nx token remove --file /etc/nextgen/tokens --node node-2 2>&1) || die "token remove: $OUT"
OUT=$(nx node remove node-2 2>&1) || die "node remove: $OUT"
T4R=$(dA ms)
note "token remove and node remove: $(say "$OUT" | tail -1 | mask), $(secs $((T4R - T4))) s from the first command to the second's return"
end=$((SECONDS + 90))
until [ "$(vf home page instance.node)" = node-1 ] && [ "$(vf home cli instance.node)" = node-1 ] &&
	[ "$(pageget)" = "$MARK" ] && ! dA allowed | grep -qF "$KEY_B"; do
	[ $SECONDS -lt $end ] || break
	sleep 1
done
sleep 3
dA samplerstop sa >"$WORK/sa"
dB samplerstop sb >"$WORK/sb"
dA pagestop pl >"$WORK/pl"
dB capstop x4
dB capts x4 >"$WORK/x4ts"
NODE_PAGE=$(vf home page instance.node) NODE_CLI=$(vf home cli instance.node)
A_PAGE=$(vf home page instance.address) A_CLI=$(vf home cli instance.address)
G_PAGE1=$(vf home page instance.generation) G_CLI1=$(vf home cli instance.generation)
# Each sampler line: time, KEY a peer, the device, then for page and for cli: in a peer, on an interface.
# The figures: for each address on each node, the last sample in a peer and the first on an interface,
# from the first command, in ms; and the samples with both at once.
fig() { # fig FILE OFFSET: "peer-gone dev-gone pagepeer pagelocal clipeer clilocal both samples"
	awk -v t0="$T4" -v off="$2" '
	{ t = $1 - off - t0; n++
	  if ($2 > 0) kp = t; else if (kg == "" && t >= 0) kg = t
	  if ($3 == 0 && dg == "" && t >= 0) dg = t
	  if ($4 > 0) pp = t; if ($5 > 0 && pl == "" && t >= 0) pl = t; if ($5 > 0) pll = t
	  if ($6 > 0) cp = t; if ($7 > 0 && cl == "" && t >= 0) cl = t; if ($7 > 0) cll = t
	  if (($4 > 0 && $5 > 0) || ($6 > 0 && $7 > 0)) both++ }
	END { printf "%s %s %s %s %s %s %s %s %s %d %d\n", (kg == "" ? "none" : kg), (dg == "" ? "none" : dg),
	  (pp == "" ? "none" : pp), (pl == "" ? "none" : pl), (cp == "" ? "none" : cp), (cl == "" ? "none" : cl),
	  (pll == "" ? "none" : pll), (cll == "" ? "none" : cll), (kp == "" ? "none" : kp), both, n }' "$1"
}
read -r A_KG _ A_PP A_PL A_CP A_CL _ _ A_KP A_BOTH A_N <<<"$(fig "$WORK/sa" 0)"
read -r _ B_DG B_PP _ B_CP _ B_PLL B_CLL _ B_BOTH B_N <<<"$(fig "$WORK/sb" "$OFF")"
s_or() { case $1 in none) echo never ;; *) echo "$(secs "$1") s" ;; esac; }
LATE=$(awk -v t="$((T4R + OFF))" '$1 > t' "$WORK/x4ts" | grep -c .)
ALLP=$(grep -c . "$WORK/x4ts")
PFAIL=$(awk -v t="$T4" '$1 >= t && $2 == "fail"' "$WORK/pl" | sort -n | sed -n '1p;$p' | cut -d' ' -f1 | tr '\n' ' ')
PBACK=$(awk -v t="$T4" '$1 >= t && $2 == "fail" {f = $1} END {print f}' "$WORK/pl")
note "page: generation $G_PAGE on node-2, then $G_PAGE1 on $NODE_PAGE, address $([ "$A_PAGE" = "$PAGE6" ] && echo kept || echo "CHANGED to $A_PAGE"); cli: generation $G_CLI, then $G_CLI1 on $NODE_CLI, address $([ "$A_CLI" = "$CLI6" ] && echo kept || echo CHANGED)"
note "node-1, every 0.1 s ($A_N samples, from the first command): its peer allowed page's address last at $(s_or "$A_PP") and cli's at $(s_or "$A_CP"); page's address on an interface from $(s_or "$A_PL"), cli's from $(s_or "$A_CL"); samples with an address on an interface and in a peer at once: $A_BOTH"
note "node-2, every 0.1 s ($B_N samples, its clock corrected): its peer never allows its own instances' addresses (in a peer last: page $(s_or "$B_PP"), cli $(s_or "$B_CP")); page's address on its interface last at $(s_or "$B_PLL"), cli's at $(s_or "$B_CLL"); its device gone at $(s_or "$B_DG"); samples with both at once: $B_BOTH"
note "a capture on page's interface on node-2 of what node-1 sends it: $ALLP packets from 2 s before the first command, $LATE after node remove returned"
if [ -n "$PBACK" ]; then
	note "the page through node-1's gateway: failing from $(secs $((${PFAIL%% *} - T4))) s, answering again after $(secs $((PBACK - T4))) s, from node-1's copy"
else
	note "the page through node-1's gateway answered at every try, every 0.3 s"
fi
if [ "$NODE_PAGE $NODE_CLI" = "node-1 node-1" ] && [ "$A_PAGE" = "$PAGE6" ] && [ "$A_CLI" = "$CLI6" ] && [ "$A_BOTH" = 0 ] && [ "$B_BOTH" = 0 ] &&
	[ "$B_PP $B_CP" = "none none" ] && [ "$A_PL" != none ] && [ "$A_CL" != none ] && [ "$LATE" = 0 ] && [ "$A_N" -gt 50 ] && [ "$B_N" -gt 10 ] &&
	[ "$(pageget)" = "$MARK" ] && [ "$A_PP" != none ] && [ "$A_PP" -le $((B_X45 * 1000)) ] && [ "$A_CP" != none ] && [ "$A_CP" -le $((B_X45 * 1000)) ]; then
	pass "X.4 an instance placed again on the other node: the seconds during which each node's peer accepts its address are printed; on neither node is the address on a local interface and in a peer at once; no packet reaches the wrong copy"
else
	bad "X.4 (above)"
fi

step "X.5 node-2 removed: its peer leaves node-1's device, and its addresses are refused"
GO=$(dB ghost "$KEY_A" "$ADDR_A:51820" "$N2" "$SRV6" 2>&1) || note "the WireGuard device on B: $GO"
GC=$(dB ghostdo "$SRV6" 8080)
sleep 1
GH=$(dB ghosths)
if [ "$A_KG" = none ]; then
	note "node-2's peer still in node-1's device at the last sample, $(s_or "$A_KP") after the first command; node-1's peers now: $(dA allowed | grep -c .)"
else
	note "node-2's peer left node-1's device $(s_or "$A_KG") after the first command (in it last at $(s_or "$A_KP")); node-1's peers now: $(dA allowed | grep -c .)"
fi
case ${GH:-?} in 0) GHN="none" ;; *[!0-9]* | "") GHN="unread ($GH)" ;; *) GHN="one, $(($(dB ms) / 1000 - GH)) s ago" ;; esac
note "a WireGuard device on B with node-2's old key, claiming N2, its peer node-1: to srv:8080 $GC; a handshake with node-1: $GHN"
if [ "$A_KG" != none ] && [ "$A_KG" -le $((B_X45 * 1000)) ] && ! dA allowed | grep -qF "$KEY_B" && [ "$GC" = closed ] && [ "$GH" = 0 ]; then
	pass "X.5 a node removed: the seconds until its peer leaves the other node's device and its addresses are refused are printed"
else
	bad "X.5 (above; the bound is $B_X45 s)"
fi

step "cleanup"
eval "$CLEAN"
CLEAN=""
note "left on purpose: the cluster on A, with the bundle in $NWD on each machine; node-2 is removed. To remove: on B, cd $NWD && sudo ./nextgen/install remove; then on A, cd $NWD && sudo ./nextgen/install remove --purge"
DONE=1
[ "$FAILED" = 0 ] || { say ""; say "FAILED: at least one step failed (above)"; exit 1; }
say ""
say "second-disagree: X.1 to X.5 passed"
