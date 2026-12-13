#!/usr/bin/env bash
# shellcheck disable=SC2016 # commands quoted to run on a machine
# second-path.sh: slice N0 of plans/second-node.md, the node's half of the path between nodes,
# driven by hand (its "Build log: N0"). Each node is given a description in a file and
# `nextgen debug path apply` makes its half: one kernel WireGuard device, a peer for the other
# node with only its node address and the instances there as allowed addresses, a route for each
# with the node's address as source, and the table inet nextgen-path. No agent and no control
# plane run: network namespaces made as internal/agent/netns makes an instance's stand for
# instances, and the script stands for the agent (the node's address on nextgen0, IPv6
# forwarding on).
#
#   scripts/second-path.sh            P.0 on the laptop, then P.1 to P.10 and N.0 to N.10, each on two machines
#   scripts/second-path.sh laptop     P.0 only
#   scripts/second-path.sh machines   P.1 to P.10 only
#   scripts/second-path.sh wired      N.0 to N.10 only
#
# N.0 to N.10 are release 12's slice N (plans/release-12.md): the real agents at node protocol 16,
# wired to the control plane, which sends each node its peers and each instance its callers. They
# need NODEPATH_A_SSH and NODEPATH_B_SSH, two fresh machines as ssh hosts, and NODEPATH_SSH_CONFIG,
# if set, the ssh configuration file for them; each from the environment or experiments/local.env,
# and none printed. Each machine is a fresh Ubuntu 24.04 (amd64) with passwordless sudo, the
# network to fetch packages and one image, nothing of nextgen installed, and the two reach each
# other directly over IPv4, on TCP 7643 and UDP 51820. Without them N.0 to N.10 print SKIP. The
# script builds the bundle, installs a cluster on A (sudo ./nextgen/install), and then:
#   N.0   node-1 alone at 16: no device, no nextgen-path table, no socket on the path's port, before
#         and after install node gives it wireguard-tools and its key; path.key is mode 600; with no
#         wg on the PATH (wg moved aside if the machine had it), the hello says no key and the log
#         says why; install node says the path is below the crypto baseline
#   then  node-2 joins with install --join; tenant b; busybox workloads, placed by declared memory:
#         srv (1Gi) on node-1, and page (with a public route), cli (calls srv), other, and b's
#         bother on node-2, each checked where it was placed
#   N.1   the page on node-2 answers at its name through the gateway on node-1
#   N.2   a capture on A between the machines during twenty fetches: only TCP 7643 and UDP between
#         the two 51820s, and the page's marker in none of it
#   N.3   each device lists one peer: node-1 allows N2, page and cli; node-2 allows N1 and srv
#   N.4   cli on node-2 reaches srv on node-1 by name
#   N.5   page and other (no call) and b/bother on node-2 reach srv neither by IPv6 nor by IPv4
#   N.6   both agents stopped; each check alone, the other two opened by hand: node-1's drop_in
#         (page -> srv, node-2's drop_out deleted), node-2's drop_out (node-1's drop_in deleted),
#         node-1's WireGuard (both deleted, from other, outside node-1's allowed addresses: its
#         rx_frame_errors, and no packet at srv's interface); the rules put back as each agent
#         last applied them
#   N.6a  cli to srv on a port no call names, node-2's rule deleted: node-1's drop_in counts it
#   N.7   node-2 itself to srv: drop_node_out
#   N.8   1 MiB from srv to cli, and from the page through the gateway, whole by SHA-256
#   N.9   each agent stopped in turn: the page answers and the path stays; started, "path: no change"
#   N.10  node-2 rebooted: the page answers again with no command, and node-2's peer is as before
# Its work folder on each machine is /var/tmp/nextgen-wired, removed at the end; the cluster on A
# and node-2 on B are left installed, and the last line says how to remove them. P.1 to P.10 run
# first and leave their machines as they found them, so the same two may serve both. It installs
# tcpdump on A when missing, and leaves it. It reboots B once (N.10); it never creates, starts,
# stops or deletes a machine.
#
# The addresses are one cluster /48 and addresses in it as internal/netaddr gives them, for new
# identities (`nextgen debug path addresses 2 4`): node-1 and node-2 in subnet 0, four instances
# in subnet 1. node-1 (A) holds i1 and i4, each serving TCP 8080; node-2 (B) holds i2, which
# calls i1:8080, and i3, which calls i4:8080 and nothing else. node-1 allows from node-2 its node
# address, i2 and i3; node-2 allows from node-1 its node address, i1 and i4.
#
#   P.0   on the laptop: a description is checked before anything changes; a caller allowed from
#         no peer and an address outside the prefix are refused, naming the field
#   P.1   each node's device lists one peer with the allowed addresses its description names,
#         after the process that applied them has exited
#   P.2   twenty declared calls i2 -> i1:8080, each carrying a marker; i1 sees i2's address
#   P.3   i3 -> i1:8080 (i3 holds a call to i4 only) gets nothing, though i3 -> i4 answers
#   P.4   each of the three checks alone, by counters: node-2's rule removed by hand, node-1's
#         drop_in counts it and WireGuard's rx_frame_errors does not; node-1's rule removed and
#         node-2's back, node-2's drop_out counts it; both removed and i3 out of node-1's allowed
#         addresses, rx_frame_errors counts it
#   P.5   node-2 itself (no instance) opening a connection to i1 is dropped: drop_node_out
#   P.6   a capture on A of everything between A and B during P.2 to P.5: only UDP between the
#         two listen ports, and the marker in none of it
#   P.7   1 MiB each way between i2 and i1, whole by SHA-256; the SYN and SYN-ACK on A's device
#         carry the clamped segment size (MTU 1420 less 60)
#   P.8   i2 taken out of node-1's description while a connection from i2 streams: the time from
#         the apply's start to the last line i1 receives; i2 then reaches nothing, and is in no
#         allowed address, route or set on node-1. Then a description with no peer: the device
#         stays, with no peer, route or caller
#   P.9   apply twice changes nothing (a snapshot before and after; no gap in a stream through
#         it); remove leaves no device, route, table or file but the key, and an apply after it
#         keeps the public key
#   P.10  a WireGuard device on B in a namespace of its own, with its own key and i2's address,
#         set to reach node-1: its handshakes reach A's port and get no answer; it reaches nothing
#   P.7s  only with PATH_RUNSC=1, and last: i1's server moved into a runsc sandbox in i1's
#         namespace, P.7's transfers again; then with the clamp rules removed by hand, whether
#         gVisor follows the "packet too big" node-1 sends it, printed and not judged. It fetches
#         runsc of the release scripts/stage4-vm.sh pins into the work folder, its sha512 checked
#
# The machines come from the environment: PATH_A_SSH and PATH_B_SSH, two ssh hosts, and
# PATH_SSH_CONFIG, if set, the ssh configuration file for them. None is printed, nor any address
# or host name: each is masked in what is printed, and the cluster's addresses are printed as
# their labels. Without them P.1 to P.10 print SKIP and the script exits 0. Each machine is an
# Ubuntu 24.04 with passwordless sudo, the two reach each other directly over IPv4 on UDP 51820,
# and neither holds a nextgen install (refused: /etc/nextgen, /var/lib/nextgen). It installs
# wireguard-tools, nftables and tcpdump when missing, and leaves them. Its work folder on each
# machine is /var/tmp/nextgen-path, removed at the end with everything it made (namespaces,
# nextgen0, the device, the table, servers, IPv6 forwarding as it was). It never creates, starts
# or deletes a machine.
#
# A step that fails prints FAIL and the script goes on to the next, so that a break shows every
# step it breaks; it exits 1 if any failed.
set -u

ROOT=$(cd "$(dirname "$0")/.." && pwd)
MODE=${1:-all}
case $MODE in all | laptop | machines | wired) ;; *) echo "usage: scripts/second-path.sh [laptop|machines|wired]" >&2; exit 1 ;; esac
say() { printf '%s\n' "$*"; }
STEP=setup FAILED=0 DONE=0
TMPROOT=${TMPDIR:-/tmp}
TMPROOT=${TMPROOT%/}
WORK=$(mktemp -d "$TMPROOT/second-path.XXXXXX")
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

# ---- the files sent to each machine ----------------------------------------------------------
# pt.py: a server for an instance, and the clients the steps use.
cat >"$WORK/pt.py" <<'PY'
import hashlib, socket, sys, threading, time
PAT = bytes(range(256)) * 4096  # 1 MiB
def serve(name, port, log):
    lf = open(log, "a", buffering=1)
    lock = threading.Lock()
    def L(*a):
        with lock:
            lf.write("%.6f %s\n" % (time.time(), " ".join(str(x) for x in a)))
    ls = socket.socket(socket.AF_INET6, socket.SOCK_STREAM)
    ls.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    ls.bind(("::", port))
    ls.listen(64)
    def handle(c, peer):
        try:
            f = c.makefile("rb")
            line = f.readline().decode(errors="replace").strip()
            w = line.split()
            L("conn", peer, line[:80])
            if not w:
                return
            if w[0] == "hello":
                c.sendall(("reply from %s to %s %s\n" % (name, peer, w[1] if len(w) > 1 else "")).encode())
            elif w[0] == "up":
                n = int(w[1]); data = f.read(n)
                c.sendall((hashlib.sha256(data).hexdigest() + "\n").encode())
            elif w[0] == "down":
                c.sendall(PAT[: int(w[1])])
            elif w[0] == "stream":
                for l in f:
                    L("line", peer, l.decode(errors="replace").strip())
        except Exception as e:
            L("error", peer, repr(e)[:80])
        finally:
            c.close()
    while True:
        c, a = ls.accept()
        threading.Thread(target=handle, args=(c, a[0]), daemon=True).start()
def conn(addr, port, t):
    return socket.create_connection((addr, int(port)), timeout=float(t))
def main():
    m = sys.argv[1]
    if m == "serve":
        serve(sys.argv[2], int(sys.argv[3]), sys.argv[4]); return 0
    a, p = sys.argv[2], sys.argv[3]
    try:
        if m == "hello":
            s = conn(a, p, sys.argv[5]); s.sendall(("hello %s\n" % sys.argv[4]).encode())
            r = s.makefile("rb").readline().decode().strip()
            print(r); return 0 if sys.argv[4] in r else 2
        if m == "connect":
            s = conn(a, p, sys.argv[4]); print("connected"); return 0
        if m == "up":
            n = int(sys.argv[4]); s = conn(a, p, 20); s.sendall(("up %d\n" % n).encode() + PAT[:n])
            r = s.makefile("rb").readline().decode().strip()
            ok = r == hashlib.sha256(PAT[:n]).hexdigest()
            print("up %d bytes: sha256 %s" % (n, "matches" if ok else "differs: " + r)); return 0 if ok else 2
        if m == "down":
            n = int(sys.argv[4]); s = conn(a, p, 20); s.sendall(("down %d\n" % n).encode())
            got = b""
            while len(got) < n:
                b = s.recv(65536)
                if not b: break
                got += b
            ok = hashlib.sha256(got).digest() == hashlib.sha256(PAT[:n]).digest()
            print("down %d of %d bytes: sha256 %s" % (len(got), n, "matches" if ok else "differs")); return 0 if ok else 2
        if m == "stream":
            iv, dur = float(sys.argv[4]) / 1000, float(sys.argv[5])
            tag = sys.argv[6].encode()
            s = conn(a, p, 5); s.sendall(b"stream\n"); s.settimeout(1)
            end, n = time.time() + dur, 0
            while time.time() < end:
                s.sendall(b"%s %d\n" % (tag, n)); n += 1; time.sleep(iv)
            print("sent %d lines" % n); return 0
    except Exception as e:
        print("no answer: %s" % e); return 1
    return 3
sys.exit(main())
PY

# lib.sh: what the script does on a machine, as root, one function a call.
cat >"$WORK/lib.sh" <<'SH'
set -u
W=/var/tmp/nextgen-path
NG="$W/nextgen"
h12() { printf 'second-path %s' "$1" | sha256sum | cut -c1-12; }
nsof() { echo "ng-$(h12 "$1")"; }
vethof() { echo "ngh$(h12 "$1")"; }
cmd=$1
shift
case $cmd in
fresh)
	[ -e /etc/nextgen/live ] && { echo "marked live (/etc/nextgen/live)"; exit 0; }
	for p in /etc/nextgen /var/lib/nextgen; do [ -e $p ] && { echo "holds a nextgen install ($p)"; exit 0; }; done
	echo "fresh $(uname -m) $(hostname)"
	;;
packages)
	if ! command -v wg >/dev/null || ! command -v nft >/dev/null || ! command -v tcpdump >/dev/null; then
		DEBIAN_FRONTEND=noninteractive apt-get -qq update >/dev/null 2>&1
		DEBIAN_FRONTEND=noninteractive apt-get -qq install -y wireguard-tools nftables tcpdump >/dev/null 2>&1 || { echo "apt-get failed"; exit 1; }
		echo "installed wireguard-tools nftables tcpdump"
	fi
	modprobe wireguard 2>/dev/null
	echo "$(uname -r); $(nft --version | cut -d' ' -f1-2); $(wg --version | cut -d' ' -f1-2)"
	;;
route) # route ADDR: this machine's source address and interface toward ADDR
	ip -o -4 route get "$1" | sed -n 's/.* dev \([^ ]*\).* src \([0-9.]*\).*/\2 \1/p'
	;;
node) # node NODEADDR: the agent's part, the node's address on nextgen0 and IPv6 forwarding on
	if [ ! -e /sys/class/net/nextgen0 ]; then
		ip link add nextgen0 type dummy && touch $W/made-nextgen0
	fi
	ip link set nextgen0 up
	ip addr replace "$1/128" dev nextgen0 nodad
	[ -f $W/forwarding.before ] || sysctl -n net.ipv6.conf.all.forwarding >$W/forwarding.before
	sysctl -qw net.ipv6.conf.all.forwarding=1
	;;
inst) # inst LABEL ADDR PREFIX NODE: an instance's namespace, as internal/agent/netns makes one
	ns=$(nsof "$1") v=$(vethof "$1")
	ip link del "$v" 2>/dev/null; ip netns del "$ns" 2>/dev/null
	set -e
	ip netns add "$ns"
	ip link add "$v" type veth peer name eth0 netns "$ns"
	ip link set "$v" up
	ip -n "$ns" link set lo up
	ip -n "$ns" link set eth0 up
	ip -n "$ns" addr add "$2/128" dev eth0 nodad
	ip -n "$ns" -6 route add fe80::1 dev eth0
	ip -n "$ns" -6 route add "$3" via fe80::1 dev eth0
	ip addr add fe80::1/64 dev "$v" nodad
	ip -6 route replace "$2/128" dev "$v" src "$4"
	echo "$v"
	;;
serve) # serve LABEL PORT: a server in the instance, left running
	setsid -f ip netns exec "$(nsof "$1")" python3 $W/pt.py serve "$1" "$2" "$W/$1.log" </dev/null >/dev/null 2>&1
	for _ in $(seq 50); do ip netns exec "$(nsof "$1")" ss -Hltn "sport = :$2" | grep -q . && exit 0; sleep 0.1; done
	echo "the server in $1 did not listen"; exit 1
	;;
in) # in LABEL ARGS...: pt.py in the instance
	l=$1; shift
	ip netns exec "$(nsof "$l")" python3 $W/pt.py "$@"
	;;
host) # host ARGS...: pt.py on the node itself, outside any instance
	python3 $W/pt.py "$@"
	;;
bg) # bg LABEL OUT ARGS...: pt.py in the instance, in the background, its output in OUT
	l=$1 o=$2; shift 2
	setsid -f ip netns exec "$(nsof "$l")" python3 $W/pt.py "$@" </dev/null >"$o" 2>&1
	;;
log) # log LABEL: the server's log
	cat "$W/$1.log" 2>/dev/null
	;;
counter) # counter NAME: the packets a named counter counted
	nft list counter inet nextgen-path "$1" 2>/dev/null | awk '/packets/ {print $2}'
	;;
rxfe)
	cat /sys/class/net/nextgen-wg/statistics/rx_frame_errors
	;;
ruledel) # ruledel CHAIN NAME: delete the rule that counts into NAME, by hand
	h=$(nft -a list chain inet nextgen-path "$1" | grep "counter name \"$2\" drop" | sed -n 's/.*# handle \([0-9]*\).*/\1/p')
	[ -n "$h" ] || { echo "no rule counting $2 in $1"; exit 1; }
	nft delete rule inet nextgen-path "$1" handle "$h" && echo "deleted rule $h of $1 ($2)"
	;;
apply) # apply FILE
	"$NG" debug path apply --dir $W/state "$W/$1"
	;;
tapply) # tapply FILE: apply, then a line "T START END", the clock before and after the process
	t0=$(date +%s.%N)
	"$NG" debug path apply --dir $W/state "$W/$1"
	r=$?
	echo "T $t0 $(date +%s.%N)"
	exit $r
	;;
show)
	"$NG" debug path show --dir $W/state
	;;
remove)
	"$NG" debug path remove --dir $W/state
	;;
key)
	"$NG" debug path key --dir $W/state 2>/dev/null
	;;
allowed)
	wg show nextgen-wg allowed-ips
	;;
snap) # what an apply could change, with no counter
	{
		wg show nextgen-wg public-key; wg show nextgen-wg listen-port; wg show nextgen-wg allowed-ips
		wg show nextgen-wg endpoints; ip -o link show nextgen-wg | sed 's/^[0-9]*: //'
		ip -6 route show dev nextgen-wg; ip -6 addr show dev nextgen-wg; nft -s list table inet nextgen-path
	} 2>&1
	;;
left) # what is left of the path after remove
	ip -o link show nextgen-wg 2>/dev/null | sed 's/^[0-9]*: //'
	nft list table inet nextgen-path >/dev/null 2>&1 && echo "table inet nextgen-path"
	ip -6 route show table all | grep -w nextgen-wg
	find $W/state -mindepth 1 -printf '%p %m\n' 2>/dev/null
	;;
cap) # cap NAME IFACE FILTER: a capture in the background, written to W/NAME.pcap
	setsid -f tcpdump -i "$2" -nn -U -w "$W/$1.pcap" "$3" </dev/null >"$W/$1.cap.out" 2>&1
	for _ in $(seq 50); do grep -q listening "$W/$1.cap.out" && exit 0; sleep 0.1; done
	echo "tcpdump did not start: $(cat "$W/$1.cap.out")"; exit 1
	;;
capstop) # capstop NAME: stop the capture
	pkill -INT -f "tcpdump -i .* -w $W/$1.pcap" ; sleep 0.5
	;;
capread) # capread NAME [FILTER]
	tcpdump -nn -r "$W/$1.pcap" ${2:+"$2"} 2>/dev/null
	;;
capv) # capv NAME FILTER: verbose, for TCP options
	tcpdump -nn -v -r "$W/$1.pcap" "$2" 2>/dev/null
	;;
capgrep) # capgrep NAME TEXT: how many times TEXT is in the capture's bytes
	grep -c -a -F "$2" "$W/$1.pcap" || true
	;;
intruder) # intruder PEERKEY ENDPOINT CLAIM PREFIX: a WireGuard device that is not a peer
	ns=ngp-intruder
	ip netns del $ns 2>/dev/null
	set -e
	ip netns add $ns
	(umask 077; wg genkey >$W/intruder.key)
	ip link add ngp-iwg type wireguard
	wg set ngp-iwg private-key $W/intruder.key listen-port 51999 peer "$1" endpoint "$2" allowed-ips "$4"
	ip link set ngp-iwg netns $ns
	ip -n $ns link set lo up
	ip -n $ns addr add "$3/128" dev ngp-iwg nodad
	ip -n $ns link set ngp-iwg up
	ip -n $ns -6 route add "$4" dev ngp-iwg
	echo "made"
	;;
intruderdo) # intruderdo ARGS...: pt.py in the intruder's namespace
	ip netns exec ngp-intruder python3 $W/pt.py "$@"
	;;
intruderwg)
	ip netns exec ngp-intruder wg show ngp-iwg latest-handshakes
	ip netns exec ngp-intruder wg show ngp-iwg transfer
	;;
intruderoff)
	ip netns del ngp-intruder 2>/dev/null; rm -f $W/intruder.key
	;;
runsc) # runsc REL: gVisor's runsc of release REL in W/gv, its sidecars beside it, sha512 checked
	if ! $W/gv/runsc --version 2>/dev/null | grep -q "release-$1\$"; then
		command -v bzip2 >/dev/null || DEBIAN_FRONTEND=noninteractive apt-get -qq install -y bzip2 >/dev/null 2>&1
		mkdir -p $W/gv && cd $W/gv || exit 1
		u=https://storage.googleapis.com/gvisor/releases/release/$1/$(uname -m)
		{ curl -fsSLO "$u/gvisor.tar.bz2" && curl -fsSLO "$u/gvisor.tar.bz2.sha512" && sha512sum -c --quiet gvisor.tar.bz2.sha512 &&
			tar -xjf gvisor.tar.bz2 runsc gvisor-bin; } >/dev/null 2>&1 || { echo "runsc $1: not fetched, or its sha512 differs"; exit 1; }
		rm -f gvisor.tar.bz2
	fi
	$W/gv/runsc --version | head -1
	;;
sandbox) # sandbox LABEL PORT: the label's server moved into a runsc sandbox in its namespace
	pkill -f "$W/pt.py serve $1 " ; sleep 0.3
	b=$W/sb-$1
	mkdir -p "$b" $W/gvroot && cd "$b" || exit 1
	rm -f config.json
	$W/gv/runsc spec -- python3 $W/pt.py serve "$1" "$2" "$W/$1.log" || exit 1
	python3 -I - "$(nsof "$1")" "$W" <<'PY2' || exit 1
import json, sys
ns, w = sys.argv[1], sys.argv[2]
s = json.load(open("config.json"))
s["root"] = {"path": "/", "readonly": True}
s["process"]["terminal"] = False
s["process"]["cwd"] = "/"
s["linux"]["namespaces"] = [n for n in s["linux"]["namespaces"] if n["type"] != "network"] + [{"type": "network", "path": "/var/run/netns/" + ns}]
s["mounts"].append({"destination": w, "type": "bind", "source": w, "options": ["rbind", "rw"]})
json.dump(s, open("config.json", "w"))
PY2
	setsid -f $W/gv/runsc --root $W/gvroot --network=sandbox run --bundle "$b" "ngp-$1" </dev/null >"$W/sb-$1.out" 2>&1
	echo "ngp-$1"
	;;
sandboxsock) # sandboxsock LABEL PORT: listening sockets on PORT in the namespace's own kernel
	ip netns exec "$(nsof "$1")" ss -Hltn "sport = :$2" | grep -c .
	;;
sandboxoff) # sandboxoff: every sandbox the script started, and runsc's mount
	[ -x $W/gv/runsc ] && for c in $($W/gv/runsc --root $W/gvroot list -quiet 2>/dev/null); do
		$W/gv/runsc --root $W/gvroot delete --force "$c" >/dev/null 2>&1
	done
	umount $W/gvroot/null-netns 2>/dev/null
	true
	;;
clampdel) # clampdel: delete the forward chain's segment-size rules by hand
	n=0
	for h in $(nft -a list chain inet nextgen-path forward | grep 'maxseg size set' | sed -n 's/.*# handle \([0-9]*\).*/\1/p'); do
		nft delete rule inet nextgen-path forward handle "$h" && n=$((n + 1))
	done
	echo "$n"
	;;
clean) # clean LABELS...: everything the script made on this machine, the work folder too
	bash "$0" sandboxoff
	pkill -f "$W/pt.py" 2>/dev/null
	pkill -f "tcpdump -i .* -w $W/" 2>/dev/null
	[ -x "$NG" ] && "$NG" debug path remove --dir $W/state >/dev/null 2>&1
	ip link del nextgen-wg 2>/dev/null
	nft delete table inet nextgen-path 2>/dev/null
	ip netns del ngp-intruder 2>/dev/null
	for l in "$@"; do ip link del "$(vethof "$l")" 2>/dev/null; ip netns del "$(nsof "$l")" 2>/dev/null; done
	[ -f $W/made-nextgen0 ] && ip link del nextgen0 2>/dev/null
	[ -f $W/forwarding.before ] && sysctl -qw net.ipv6.conf.all.forwarding="$(cat $W/forwarding.before)"
	rm -rf $W
	echo "clean"
	;;
*)
	echo "lib.sh: no function $cmd"; exit 1
	;;
esac
SH

# descs.py: the descriptions, from the addresses, the keys and the endpoints.
cat >"$WORK/descs.py" <<'PY'
import json, sys
i = json.load(open(sys.argv[1]))
out = sys.argv[2]
P, N1, N2 = i["prefix"], i["n1"], i["n2"]
I = i["inst"]  # label -> address
V = i["veth"]  # label -> veth
def peer(name, key, ep, node, insts):
    return {"name": name, "public_key": key, "endpoint": ep, "node": node, "instances": insts}
def a_desc(allowed, callers):
    return {"name": "node-1", "prefix": P, "node": N1, "listen_port": 51820,
            "peers": [peer("node-2", i["key_b"], i["ep_b"], N2, [I[l] for l in allowed])],
            "instances": [{"address": I[l], "interface": V[l],
                           "callers": [{"address": I[c], "port": 8080} for c in callers.get(l, [])]} for l in ("i1", "i4")]}
b = {"name": "node-2", "prefix": P, "node": N2, "listen_port": 51820,
     "peers": [peer("node-1", i["key_a"], i["ep_a"], N1, [I["i1"], I["i4"]])],
     "instances": [{"address": I["i2"], "interface": V["i2"], "calls": [{"address": I["i1"], "port": 8080}]},
                   {"address": I["i3"], "interface": V["i3"], "calls": [{"address": I["i4"], "port": 8080}]}]}
descs = {
    "a-full.json": a_desc(["i2", "i3"], {"i1": ["i2"], "i4": ["i3"]}),
    "a-noi3.json": a_desc(["i2"], {"i1": ["i2"]}),
    "a-noi2.json": a_desc(["i3"], {"i4": ["i3"]}),
    "a-nopeer.json": {"name": "node-1", "prefix": P, "node": N1, "listen_port": 51820, "peers": [],
                      "instances": [{"address": I[l], "interface": V[l]} for l in ("i1", "i4")]},
    "b-full.json": b,
}
for n, d in descs.items():
    json.dump(d, open(out + "/" + n, "w"), indent=1)
PY

# ---- P.0, on the laptop ----------------------------------------------------------------------
laptop() {
	step "P.0 on the laptop: a description is checked before anything changes"
	(cd "$ROOT" && nice -n 19 go build -p 2 -o "$WORK/nextgen-here" ./cmd/nextgen) || die "go build"
	"$WORK/nextgen-here" debug path addresses 2 4 >"$WORK/addr0.json" || die "debug path addresses"
	python3 -I - "$WORK/addr0.json" "$WORK" <<'PY' || die "making the laptop's descriptions"
import base64, json, os, sys
a = json.load(open(sys.argv[1])); w = sys.argv[2]
k = lambda: base64.b64encode(os.urandom(32)).decode()
P, n, i = a["prefix"], a["nodes"], a["instances"]
good = {"prefix": P, "node": n[0], "listen_port": 51820,
        "peers": [{"name": "node-2", "public_key": k(), "endpoint": "192.0.2.2:51820", "node": n[1], "instances": [i[1]]}],
        "instances": [{"address": i[0], "interface": "ngh000000000001", "callers": [{"address": i[1], "port": 8080}]}]}
json.dump(good, open(w + "/good.json", "w"))
bad = json.loads(json.dumps(good))
bad["instances"][0]["callers"].append({"address": i[2], "port": 8080})
bad["peers"][0]["instances"].append("fd00:1:2:1::5")
json.dump(bad, open(w + "/bad.json", "w"))
PY
	local out
	out=$("$WORK/nextgen-here" debug path check "$WORK/good.json" 2>&1) || die "a good description was refused: $out"
	case $out in *"set callers"*"8080"*) ;; *) die "check printed no callers set: $out" ;; esac
	out=$("$WORK/nextgen-here" debug path check "$WORK/bad.json" 2>&1) && die "a bad description was accepted"
	for w in "instances[0].callers[1].address" "allowed from no peer" "peers[0].instances[1]" "not in the cluster's prefix" "nothing was changed"; do
		case $out in *"$w"*) ;; *) die "the refusal lacks \"$w\": $out" ;; esac
	done
	say "$out" | sed 's/fd[0-9a-f:]*/ADDR/g; s/^/  /' | head -4
	pass "P.0 a description is checked before anything changes: a caller allowed from no peer and an address outside the cluster's prefix are refused, each by its field"
}

# ---- N.0 to N.10: the real agents, wired to the control plane (plans/release-12.md, slice N) ----
# wlib.sh: run as root on each machine by the N steps.
cat >"$WORK/wlib.sh" <<'SH'
W=/var/tmp/nextgen-wired/w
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
now) date '+%Y-%m-%d %H:%M:%S' ;;
boot) cat /proc/sys/kernel/random/boot_id ;;
iface) ip -o -4 route get "$1" | sed -n 's/.* dev \([^ ]*\).*/\1/p' ;;
state) # the path on this machine: its device, its table, sockets on its port, the key's mode, wg
	echo "device $([ -e /sys/class/net/nextgen-wg ] && echo yes || echo no)"
	echo "table $(nft list table inet nextgen-path >/dev/null 2>&1 && echo yes || echo no)"
	echo "udp $(ss -Huan 'sport = :51820' | grep -c .)"
	echo "key $(stat -c '%a %U' $AD/path.key 2>/dev/null || echo none)"
	echo "wg $(command -v wg || echo none)"
	;;
pub) [ -f $AD/path.key ] && nextgen debug path key --dir $AD 2>/dev/null ;; # read only: debug path key makes a key that is missing
wgoff) # wg taken off the agent's PATH, into the work folder, and the agent restarted
	p=$(command -v wg) || { echo "no wg"; exit 1; }
	mv "$p" $W/wg.off && echo "$p" >$W/wg.path && systemctl restart nextgen-agent.service
	;;
wgon) # wg put back, and the agent restarted
	[ -f $W/wg.path ] || exit 0
	mv $W/wg.off "$(cat $W/wg.path)" && rm -f $W/wg.path && systemctl restart nextgen-agent.service
	;;
log) # log SINCE: the agent's lines since SINCE
	journalctl -u nextgen-agent.service --since "$1" -o cat 2>/dev/null
	;;
agent) systemctl "$1" nextgen-agent.service ;;
allowed) wg show nextgen-wg allowed-ips 2>/dev/null ;;
counter) nft list counter inet nextgen-path "$1" 2>/dev/null | awk '/packets/ {print $2}' ;;
rxfe) cat /sys/class/net/nextgen-wg/statistics/rx_frame_errors ;;
ruledel) # ruledel CHAIN NAME: delete the rule that counts into NAME, by hand
	h=$(nft -a list chain inet nextgen-path "$1" | grep "counter name \"$2\" drop" | sed -n 's/.*# handle \([0-9]*\).*/\1/p')
	[ -n "$h" ] || { echo "no rule counting $2 in $1"; exit 1; }
	nft delete rule inet nextgen-path "$1" handle "$h" && echo "deleted rule $h of $1 ($2)"
	;;
reapply) # the description the agent last applied, applied again by hand: its table as it left it
	python3 -I -c 'import json, sys; json.dump(json.load(open(sys.argv[1]))["description"], open(sys.argv[2], "w"))' $AD/path.applied.json $W/desc.json &&
		nextgen debug path apply --dir $AD $W/desc.json
	;;
snap) # what an apply could change, with no counter
	{
		wg show nextgen-wg public-key; wg show nextgen-wg listen-port; wg show nextgen-wg allowed-ips
		wg show nextgen-wg endpoints; ip -o link show nextgen-wg | sed 's/^[0-9]*: //'
		ip -6 route show dev nextgen-wg; nft -s list table inet nextgen-path
	} 2>&1
	;;
rx) # rx EID ARGS...: a command in an instance's sandbox
	e=$1
	shift
	runsc --root /run/nextgen/runsc exec "$e" "$@"
	;;
vethof) ip -6 route show "$1/128" | sed -n 's/.* dev \([^ ]*\).*/\1/p' | head -1 ;;
tcp) # tcp ADDR PORT: a connection from the node itself, outside any instance
	timeout 5 bash -c "exec 3<>/dev/tcp/$1/$2" 2>/dev/null && echo open || echo closed
	;;
cap) # cap NAME IFACE FILTER: a capture in the background, written to W/NAME.pcap
	setsid -f tcpdump -i "$2" -nn -U -w "$W/$1.pcap" "$3" </dev/null >"$W/$1.cap.out" 2>&1
	for _ in $(seq 50); do grep -q listening "$W/$1.cap.out" && exit 0; sleep 0.1; done
	echo "tcpdump did not start: $(cat "$W/$1.cap.out")"; exit 1
	;;
capstop) pkill -INT -f "tcpdump -i .* -w $W/$1.pcap"; sleep 0.5 ;;
capcount) tcpdump -nn -r "$W/$1.pcap" ${2:+"$2"} 2>/dev/null | grep -c . ;;
capgrep) grep -c -a -F "$2" "$W/$1.pcap" || true ;;
clean) # what the steps left: captures, files, the join file's copy; wg put back first. The bundle stays, for install remove
	pkill -INT -f "tcpdump -i .* -w $W/" 2>/dev/null
	if [ -f $W/wg.path ]; then mv $W/wg.off "$(cat $W/wg.path)"; systemctl restart nextgen-agent.service; fi
	rm -rf --one-file-system $W
	rm -f /var/tmp/nextgen-wired/node-2.cred /var/tmp/nextgen-wired/*.json /var/tmp/nextgen-wired/b.tar.gz
	echo "captures and files removed"
	;;
*) echo "wlib.sh: no command $cmd"; exit 1 ;;
esac
SH

NWD=/var/tmp/nextgen-wired # the N steps' work folder on each machine
wired() {
	local r m a h BUNDLE OUT
	if [ -f "$ROOT/../local.env" ]; then
		for v in NODEPATH_A_SSH NODEPATH_B_SSH NODEPATH_SSH_CONFIG; do
			eval "[ -n \"\${$v:-}\" ]" || eval "$v=\$(sed -n 's/^\\(export \\)\\{0,1\\}$v=//p' \"\$ROOT/../local.env\" | tail -1 | tr -d '\"')"
		done
	fi
	if [ -z "${NODEPATH_A_SSH:-}" ] || [ -z "${NODEPATH_B_SSH:-}" ]; then
		say ""
		say "SKIP N.0 to N.10: NODEPATH_A_SSH and NODEPATH_B_SSH are not set: no machines"
		return 0
	fi
	WSSHO=(-o BatchMode=yes -o ConnectTimeout=10 -o ServerAliveInterval=15 -o ServerAliveCountMax=8 -o LogLevel=ERROR)
	[ -n "${NODEPATH_SSH_CONFIG:-}" ] && WSSHO=(-F "$NODEPATH_SSH_CONFIG" "${WSSHO[@]}")
	# shellcheck disable=SC2029 # the commands are this script's, expanded here on purpose
	wsshA() { ssh "${WSSHO[@]}" "$NODEPATH_A_SSH" "$@"; }
	# shellcheck disable=SC2029
	wsshB() { ssh "${WSSHO[@]}" "$NODEPATH_B_SSH" "$@"; }
	wA() { wsshA "sudo -n bash $NWD/wlib.sh $(printf '%q ' "$@")"; }
	wB() { wsshB "sudo -n bash $NWD/wlib.sh $(printf '%q ' "$@")"; }
	wnx() { wsshA "sudo -n nextgen $(printf '%q ' "$@")"; } # the command-line tool on A, as root (the owner)
	wvf() { wnx view workload "$2" --tenant "$1" --field "$3" 2>/dev/null; }
	weid() { printf '%s-%010d' "$(wvf "$1" "$2" instance.id)" "$(wvf "$1" "$2" instance.generation)"; }
	wsv() { say "$1" | sed -n "s/^$2 //p"; }
	# wput TENANT NAME FIELDS NODE: one workload of busybox, applied with --wait; it must be placed on NODE
	wput() {
		local got out
		printf '{"changes":[{"op":"put","kind":"workload","name":"%s","fields":{"image":"docker.io/library/busybox:1.37","user":"1000",%s}}%s]}\n' "$2" "$3" "${5:-}" | wsshA "cat >$NWD/$2.json"
		out=$(wnx apply -f "$NWD/$2.json" --tenant "$1" --wait 2>&1) || die "apply of $1/$2: $(say "$out" | tail -4)"
		got=$(wvf "$1" "$2" instance.node)
		[ "$got" = "$4" ] || die "$1/$2 was placed on ${got:-no node}, not $4: the steps need it there (the placement rule: least declared memory placed, ties by name)"
		note "$1/$2 placed on $got"
	}
	# pageget PATH: the body of https://page.home.internal/PATH through the gateway on A, checked against the cluster's root
	pageget() { wsshA "curl -s -m 10 --cacert $NWD/root.pem --resolve page.home.internal:443:$GWR https://page.home.internal/$1"; }
	# fetch M TENANT NAME URL: wget in an instance's sandbox on machine M; prints the body, fails as wget does
	fetch() { "w$1" rx "$(weid "$2" "$3")" wget -q -T 3 -O - "$4" 2>/dev/null; }
	# waitlog M SINCE TEXT SECS: until the agent's log on M since SINCE holds TEXT
	waitlog() {
		local end=$((SECONDS + $4))
		until "w$1" log "$2" | grep -qF -- "$3"; do [ $SECONDS -lt $end ] || return 1; sleep 1; done
	}
	# allowed_is M KEY ADDRS...: the device on M lists one peer, KEY, allowed exactly ADDRS (/128)
	allowed_is() {
		local m=$1 key=$2 got want
		shift 2
		got=$("w$m" allowed)
		want=$(printf '%s/128\n' "$@" | sort | tr '\n' ' ')
		[ "$(say "$got" | grep -c .)" = 1 ] || { say "$m's device lists $(say "$got" | grep -c .) peers"; return 1; }
		[ "$(say "$got" | cut -f1)" = "$key" ] || { say "$m's peer is not the other node's key"; return 1; }
		[ "$(say "$got" | cut -f2 | tr ' ' '\n' | grep . | sort | tr '\n' ' ')" = "$want" ] || { say "$m allows $(say "$got" | cut -f2) where C.2 and C.3 name $want"; return 1; }
	}

	WIRED_RAN=1
	step "N setup: two fresh machines, the bundle, a cluster on A"
	for m in A B; do
		r=$("wssh$m" "mkdir -p $NWD && cat >$NWD/wlib.sh && sudo -n bash $NWD/wlib.sh fresh" <"$WORK/wlib.sh" 2>&1)
		case $r in "fresh "*) ;; *) die "machine $m refused: ${r:-does not answer over ssh}" ;; esac
		# shellcheck disable=SC2034 # read by the eval below
		read -r _ a h <<<"$r"
		eval "WADDR_$m=\$a WHOST_$m=\$h"
	done
	[ -n "$WADDR_A" ] && [ -n "$WADDR_B" ] || die "a machine has no IPv4 default route"
	MASK="s/$WADDR_A/A-ADDRESS/g; s/$WADDR_B/B-ADDRESS/g; s/$WHOST_A/A-HOST/g; s/$WHOST_B/B-HOST/g; s/$NODEPATH_A_SSH/A-HOST/g; s/$NODEPATH_B_SSH/B-HOST/g"
	CLEAN="wA clean >/dev/null 2>&1; wB clean >/dev/null 2>&1"
	BUNDLE=$(cd "$ROOT" && bash scripts/first/bundle.sh --out "$WORK" 2>"$WORK/bundle.err" | tail -1)
	[ -f "$BUNDLE" ] || die "scripts/first/bundle.sh: $(tail -3 "$WORK/bundle.err")"
	for m in A B; do
		"wssh$m" "cd $NWD && cat >b.tar.gz && tar xzf b.tar.gz" <"$BUNDLE" || die "copying the bundle to $m"
	done
	r=$(wA tools) || die "tools on A: $r"
	OUT=$(wsshA "cd $NWD && sudo -n ./nextgen/install" 2>&1) || die "install on A: $(say "$OUT" | tail -5)"
	note "A: $(say "$OUT" | grep '^install: done' | mask)"

	step "N.0 node-1 alone at 16: nothing of the path is made, and with no wg the hello says no key"
	local s0 since wgoff=0 k1 l
	s0=$(wA state)
	if [ "$(wsv "$s0" wg)" != none ]; then
		since=$(wA now)
		wA wgoff >/dev/null || die "taking wg off A's PATH"
		wgoff=1
		note "wg was on A before install node; moved off the PATH and the agent restarted"
	else
		since=$(wA now | sed 's/ .*/ 00:00:00/')
	fi
	waitlog A "$since" "path: the hello publishes no key" 60 || bad "N.0: A's agent logged no line that its hello publishes no key"
	l=$(wA log "$since" | grep -F "path: the hello publishes no key" | tail -1)
	k1=$(wnx get node_session node-1 --tenant root --field mesh_key)
	s0=$(wA state)
	note "with no wg: $(say "$l" | mask)"
	note "node-1's mesh_key: '${k1}'; $(say "$s0" | tr '\n' ';' | sed 's/;/; /g')"
	[ "$wgoff" = 0 ] || { wA wgon >/dev/null || die "putting wg back on A"; }
	OUT=$(wsshA "cd $NWD && sudo -n ./nextgen/install node node-2" 2>&1) || die "install node node-2: $(say "$OUT" | tail -5)"
	note "install node: $(say "$OUT" | grep -E '^(installed|path):' | mask | tr '\n' ' ')"
	case $OUT in *"path:  the path between the machines is WireGuard with no preshared key, below the crypto baseline"*) ;; *) bad "N.0: install node did not say the path is below the crypto baseline" ;; esac
	KEY_A=$(wA pub) KEY_B=""
	[ -n "$KEY_A" ] || die "no public key in A's path.key"
	MASK="$MASK; s|$KEY_A|KEY-A|g"
	since=$(wA now | sed 's/ .*/ 00:00:00/')
	waitlog A "$since" "path: the hello publishes key $KEY_A" 60 || bad "N.0: after install node, A's agent logged no hello with its key"
	local k2 s1
	k2=$(wnx get node_session node-1 --tenant root --field mesh_key)
	s1=$(wA state)
	note "after install node: node-1's mesh_key $(say "$k2" | mask), endpoint $(wnx get node_session node-1 --tenant root --field mesh_endpoint | mask); $(say "$s1" | tr '\n' ';' | sed 's/;/; /g')"
	if [ "$(wsv "$s0" device) $(wsv "$s0" table) $(wsv "$s0" udp)" = "no no 0" ] && [ "$(wsv "$s1" device) $(wsv "$s1" table) $(wsv "$s1" udp)" = "no no 0" ] &&
		[ "$(wsv "$s0" key)" = "600 root" ] && [ -n "$l" ] && { [ -z "$k1" ] || [ "$wgoff" = 1 ]; } && [ "$k2" = "$KEY_A" ]; then
		note "no device, no table, no socket, with and without its key published; with no wg node-1's mesh_key was empty"
		pass "N.0 node-1 alone at 16: no device, no nextgen-path table, no socket on the path's port; path.key is mode 600; with wg taken off the PATH, the Hello says no key and the log says why"
	else
		bad "N.0 node-1 alone at 16 (above: the state with no wg and with wg, the key's mode, the log line, the recorded key)"
	fi

	step "N setup: node-2 joins; two tenants; the workloads placed where the steps need them"
	wsshA "cat $NWD/node-2.cred" | wsshB "umask 077 && cat >$NWD/node-2.cred" || die "copying node-2.cred to B"
	OUT=$(wsshB "cd $NWD && sudo -n ./nextgen/install --join node-2.cred" 2>&1) || die "install --join on B: $(say "$OUT" | tail -6 | mask)"
	note "B: $(say "$OUT" | grep '^install: done' | mask)"
	KEY_B=$(wB pub)
	[ -n "$KEY_B" ] || die "no public key in B's path.key"
	MASK="$MASK; s|$KEY_B|KEY-B|g"
	local end=$((SECONDS + 60))
	until [ "$(wnx get node_session node-2 --tenant root --field mesh_key 2>/dev/null)" = "$KEY_B" ]; do
		[ $SECONDS -lt $end ] || die "node-2's mesh_key is not B's key 60 s after the join: $(wnx get node_session node-2 --tenant root --field mesh_key 2>&1 | mask)"
		sleep 1
	done
	local e1 e2
	e1=$(wnx get node_session node-1 --tenant root --field mesh_endpoint 2>&1) e2=$(wnx get node_session node-2 --tenant root --field mesh_endpoint 2>&1)
	note "node-1 published KEY-A, endpoint $(say "$e1" | mask); node-2 KEY-B, endpoint $(say "$e2" | mask)"
	[ "$e1" = "$WADDR_A:51820" ] && [ "$e2" = "$WADDR_B:51820" ] || bad "N setup: the endpoints are not each machine's address and 51820"
	N1=$(wnx node node-1 --field address) N2=$(wnx node node-2 --field address)
	MARK="nextgen-wired-marker-$(od -An -N8 -tx1 /dev/urandom | tr -d ' \n')"
	printf '{"changes":[{"op":"put","kind":"tenant","name":"b","fields":{"description":"made by scripts/second-path.sh"}}]}\n' | wsshA "cat >$NWD/tenant.json"
	OUT=$(wnx apply -f "$NWD/tenant.json" --tenant root 2>&1) || die "tenant b: $(say "$OUT" | tail -3)"
	local BIG='head -c 1048576 /dev/urandom >/tmp/big && '
	wput home srv '"command":["sh","-c","'"$BIG"'echo srv >/tmp/index.html && exec httpd -f -p 8080 -h /tmp"],"ports":[{"port":8080}],"memory":"1Gi"' node-1
	wput home page '"command":["sh","-c","'"$BIG"'echo '"$MARK"' >/tmp/index.html && exec httpd -f -p 8080 -h /tmp"],"ports":[{"port":8080}],"memory":"256Mi"' node-2 \
		',{"op":"put","kind":"route","name":"page","fields":{"host":"page.home.internal","to":"page","port":8080,"who":"public","certificate":"cluster"}}'
	wput home cli '"command":["sh","-c","echo cli >/tmp/index.html && exec httpd -f -p 8080 -h /tmp"],"ports":[{"port":8080}],"memory":"256Mi","calls":["srv"]' node-2
	wput home other '"command":["sh","-c","echo other >/tmp/index.html && exec httpd -f -p 8080 -h /tmp"],"ports":[{"port":8080}],"memory":"256Mi"' node-2
	wput b bother '"command":["sh","-c","echo bother >/tmp/index.html && exec httpd -f -p 8080 -h /tmp"],"ports":[{"port":8080}],"memory":"256Mi"' node-2
	SRV6=$(wvf home srv instance.address) SRV4=$(wvf home srv ipv4)
	PAGE6=$(wvf home page instance.address) CLI6=$(wvf home cli instance.address) OTHER6=$(wvf home other instance.address) BOTHER6=$(wvf b bother instance.address)
	MASK="$MASK; s/$N1/N1/g; s/$N2/N2/g; s/$SRV6/SRV6/g; s/$PAGE6/PAGE6/g; s/$CLI6/CLI6/g; s/$OTHER6/OTHER6/g; s/$BOTHER6/BOTHER6/g"
	[ -z "$SRV4" ] || MASK="$MASK; s/$SRV4/SRV4/g"
	note "node-1 N1: srv SRV6; node-2 N2: page PAGE6, cli CLI6 (calls srv), other OTHER6, b/bother BOTHER6"
	wnx authority root 2>/dev/null | wsshA "cat >$NWD/root.pem"
	GW=$(wnx get gateway home --tenant root --field address)
	GWR=$GW
	case $GW in *:*) GWR="[$GW]" ;; esac
	end=$((SECONDS + 60))
	until [ -n "$(wA allowed)" ] && [ -n "$(wB allowed)" ]; do
		[ $SECONDS -lt $end ] || die "60 s after the placements, a device lists no peer: A '$(wA allowed | mask)', B '$(wB allowed | mask)'; the agents' path lines: A $(wA log "$(wA now | sed 's/ .*/ 00:00:00/')" | grep '^path: ' | tail -3 | mask | tr '\n' ' ') B $(wB log "$(wB now | sed 's/ .*/ 00:00:00/')" | grep '^path: ' | tail -3 | mask | tr '\n' ' ')"
		sleep 1
	done

	step "N.1 the page on node-2 answers at its name through the gateway on node-1"
	local body t0=$SECONDS
	end=$((SECONDS + 60))
	until body=$(pageget "") && [ "$body" = "$MARK" ]; do
		[ $SECONDS -lt $end ] || break
		sleep 1
	done
	if [ "$body" = "$MARK" ]; then
		note "the page answered at https://page.home.internal, its certificate checked against the cluster's root, $((SECONDS - t0)) s after both devices listed a peer"
		pass "N.1 a page on node-2 answers at its name through the gateway on node-1"
	else
		bad "N.1 the page did not answer through the gateway in 60 s: '$(say "$body" | head -3 | mask)'"
	fi

	step "N.2 between the machines: the node link's TLS and the path's UDP port, and the page's marker in none of it"
	local IF_A n ok20=0 tot tls udp oth mk
	IF_A=$(wA iface "$WADDR_B")
	wA cap n2 "$IF_A" "ip and host $WADDR_B" >/dev/null || die "the capture on A"
	for n in $(seq 20); do [ "$(pageget "")" = "$MARK" ] && ok20=$((ok20 + 1)); done
	wA capstop n2
	tot=$(wA capcount n2) tls=$(wA capcount n2 "tcp port 7643") udp=$(wA capcount n2 "udp src port 51820 and udp dst port 51820")
	oth=$((tot - tls - udp)) mk=$(wA capgrep n2 "$MARK")
	note "twenty fetches: $ok20 answered; captured on A between A and B: $tot packets: $tls TCP on 7643, $udp UDP between the two 51820s, $oth other; the marker $mk times"
	[ "$oth" = 0 ] || note "the others: $(wsshA "sudo -n tcpdump -nn -r $NWD/n2.pcap 'not (tcp port 7643) and not (udp src port 51820 and udp dst port 51820)' 2>/dev/null | head -3" | mask | tr '\n' ' ')"
	if [ "$ok20" = 20 ] && [ "$oth" = 0 ] && [ "$udp" -gt 0 ] && [ "$mk" = 0 ]; then
		pass "N.2 a capture between the machines during twenty fetches holds the node link's TLS and the path's UDP port and nothing else; the page's marker is in none of it"
	else
		bad "N.2 the capture between the machines (above)"
	fi

	step "N.3 each node's device lists one peer, allowed what C.2 and C.3 name"
	local why=""
	r=$(allowed_is A "$KEY_B" "$N2" "$PAGE6" "$CLI6") || why="$r"
	r=$(allowed_is B "$KEY_A" "$N1" "$SRV6") || why="$why ${r}"
	note "A: $(wA allowed | mask | tr '\t' ' ')"
	note "B: $(wB allowed | mask | tr '\t' ' ')"
	if [ -z "$why" ]; then
		note "node-1's device lists node-2, allowed N2, the page (the gateway's backend) and cli (which calls srv); node-2's lists node-1, allowed N1 and srv"
		pass "N.3 each node's device lists one peer, with the allowed addresses C.2 names and no other"
	else
		bad "N.3 $(say "$why" | mask)"
	fi

	step "N.4 a call declared inside a tenant crosses, by name"
	body=$(fetch B home cli "http://srv:8080/")
	if [ "$body" = srv ]; then note "cli on node-2 reached srv on node-1 at http://srv:8080/"; pass "N.4 a call declared inside a tenant, from an instance on node-2 to one on node-1, reaches it by name"
	else bad "N.4 cli on node-2 did not reach srv by name: '$(say "$body" | mask)'"; fi

	step "N.5 the same tenant's instance with no call, and another tenant's, reach nothing across"
	local d0 d1 reached=""
	d0=$(wB counter drop_out)
	for w in home/page home/other b/bother; do
		[ "$(fetch B "${w%/*}" "${w#*/}" "http://[$SRV6]:8080/")" = srv ] && reached="$reached $w(IPv6)"
		# Each node gives IPv4 from its own pool, the same range on both, so srv's IPv4 may be a local
		# instance's on node-2: only srv's own answer counts as reached.
		[ -z "$SRV4" ] || { [ "$(fetch B "${w%/*}" "${w#*/}" "http://$SRV4:8080/")" = srv ] && reached="$reached $w(IPv4)"; }
	done
	d1=$(wB counter drop_out)
	note "node-2's drop_out counted $((d1 - d0)) packets for the three by IPv6; srv's IPv4 SRV4 is from node-1's own pool, with no route across"
	if [ -z "$reached" ] && [ "$((d1 - d0))" -gt 0 ]; then
		pass "N.5 an instance on node-2 in the same tenant with no call, and another tenant's, do not reach it on the same port, by IPv6 or IPv4 address"
	else
		bad "N.5 reached:${reached:- none}; drop_out +$((d1 - d0))"
	fi

	step "N.6 with both agents stopped, each check holds alone"
	local a0 a1 b0 b1 x0 x1 vsrv seen p1=0 p2=0 p3=0
	wA agent stop || die "stopping A's agent"
	wB agent stop || die "stopping B's agent"
	# 1: node-2's rule opened: node-1's drop_in drops page -> srv:8080 (page is in node-1's allowed addresses).
	wB ruledel forward drop_out >/dev/null || die "opening node-2's rule"
	a0=$(wA counter drop_in)
	fetch B home page "http://[$SRV6]:8080/" >/dev/null || { a1=$(wA counter drop_in); [ "$a1" -gt "$a0" ] && p1=1; }
	note "1. node-2's drop_out deleted by hand: page -> srv:8080 $([ $p1 = 1 ] && echo "dropped at node-1's drop_in (+$((a1 - a0)))" || echo "NOT dropped at node-1's drop_in")"
	# 2: node-1's rule opened, node-2's back: node-2's drop_out drops it.
	wB reapply >/dev/null || die "putting node-2's rules back"
	wA ruledel forward drop_in >/dev/null || die "opening node-1's rule"
	b0=$(wB counter drop_out)
	fetch B home page "http://[$SRV6]:8080/" >/dev/null || { b1=$(wB counter drop_out); [ "$b1" -gt "$b0" ] && p2=1; }
	note "2. node-1's drop_in deleted, node-2's back: page -> srv:8080 $([ $p2 = 1 ] && echo "dropped at node-2's drop_out (+$((b1 - b0)))" || echo "NOT dropped at node-2's drop_out")"
	# 3: both opened, the source outside node-1's allowed addresses: node-1's WireGuard drops it.
	wB ruledel forward drop_out >/dev/null || die "opening node-2's rule again"
	vsrv=$(wA vethof "$SRV6")
	[ -n "$vsrv" ] || die "no route on node-1 names srv's interface"
	wA cap n6 "$vsrv" "ip6 src $OTHER6" >/dev/null || die "the capture on srv's interface"
	x0=$(wA rxfe)
	fetch B home other "http://[$SRV6]:8080/" >/dev/null || { x1=$(wA rxfe); wA capstop n6; seen=$(wA capcount n6); [ "$x1" -gt "$x0" ] && [ "$seen" = 0 ] && p3=1; }
	wA capstop n6 2>/dev/null
	note "3. both deleted, other (not in node-1's allowed addresses) -> srv:8080: $([ $p3 = 1 ] && echo "dropped by node-1's WireGuard (rx_frame_errors +$((x1 - x0))), 0 packets at srv's interface" || echo "NOT dropped by WireGuard alone (rx_frame_errors ${x0:-?} -> ${x1:-?}, ${seen:-?} packets at srv's interface)")"
	if [ $p1 = 1 ] && [ $p2 = 1 ] && [ $p3 = 1 ]; then
		pass "N.6 with both agents stopped, so neither loads its rules again, each check holds alone: with node-2's rule opened, node-1's drop_in drops N.5's packet; with node-1's opened and node-2's back, node-2's drop_out drops it; with both opened and the source outside node-1's allowed addresses, node-1's WireGuard drops it and nothing reaches the instance's interface"
	else
		bad "N.6 each check alone (above)"
	fi

	step "N.6a a source WireGuard accepts, to a port no call names: node-1's own rule drops it"
	local c0 c1 p6a=0
	wA reapply >/dev/null || die "putting node-1's rules back"
	c0=$(wA counter drop_in)
	fetch B home cli "http://[$SRV6]:9999/" >/dev/null || { c1=$(wA counter drop_in); [ "$c1" -gt "$c0" ] && p6a=1; }
	wB reapply >/dev/null || die "putting node-2's rules back"
	if [ $p6a = 1 ]; then
		note "cli (allowed by node-1's WireGuard, as it calls srv:8080) to srv:9999, with node-2's rule opened: node-1's drop_in counted +$((c1 - c0))"
		pass "N.6a a source WireGuard accepts, because it holds a declared call, sends to an instance and port that no call names: with node-2's rule opened, node-1's own rule drops it, and its counter shows the drop"
	else
		bad "N.6a cli -> srv:9999 was not counted by node-1's drop_in (${c0:-?} -> ${c1:-?})"
	fi
	local sa sb
	sa=$(wA now) sb=$(wB now)
	wA agent start || die "starting A's agent again"
	wB agent start || die "starting B's agent again"
	waitlog A "$sa" "welcomed" 60 || die "A's agent was not welcomed again within 60 s of its start"
	waitlog B "$sb" "welcomed" 60 || die "B's agent was not welcomed again within 60 s of its start"

	step "N.7 from node-2 itself, outside any instance, nothing reaches an instance on node-1"
	local n0 n1x tr
	n0=$(wB counter drop_node_out)
	tr=$(wB tcp "$SRV6" 8080)
	n1x=$(wB counter drop_node_out)
	if [ "$tr" = closed ] && [ "$((n1x - n0))" -gt 0 ]; then note "node-2 itself to srv:8080 on node-1: node-2's drop_node_out counted +$((n1x - n0))"; pass "N.7 from node-2 itself, outside any instance, a connection to an instance on node-1 is dropped (drop_node_out)"
	else bad "N.7 node-2 itself to srv:8080: $tr; drop_node_out +$((n1x - n0))"; fi

	step "N.8 a 1 MiB body crosses whole in both directions"
	local s_srv s_page g1 g2
	s_srv=$(wA rx "$(weid home srv)" sha256sum /tmp/big | cut -d' ' -f1)
	g1=$(wB rx "$(weid home cli)" sh -c "wget -q -T 10 -O - http://srv:8080/big | sha256sum" | cut -d' ' -f1)
	s_page=$(wB rx "$(weid home page)" sha256sum /tmp/big | cut -d' ' -f1)
	g2=$(wsshA "curl -s -m 20 --cacert $NWD/root.pem --resolve page.home.internal:443:$GWR https://page.home.internal/big | sha256sum" | cut -d' ' -f1)
	note "node-1 -> node-2: srv's /tmp/big ${s_srv:0:16}, as cli received it ${g1:0:16}; node-2 -> node-1: page's ${s_page:0:16}, through the gateway ${g2:0:16}"
	if [ -n "$s_srv" ] && [ "$s_srv" = "$g1" ] && [ -n "$s_page" ] && [ "$s_page" = "$g2" ]; then
		pass "N.8 a 1 MiB body crosses whole in both directions"
	else
		bad "N.8 a 1 MiB body did not cross whole (above)"
	fi

	step "N.9 an agent stopped: the page answers, and the path stays; started again, its apply changes nothing"
	local p9=1 sn0 sn1 sn2
	for m in A B; do
		sn0=$("w$m" snap)
		"w$m" agent stop || die "stopping $m's agent"
		body=$(pageget "")
		sn1=$("w$m" snap)
		since=$("w$m" now)
		"w$m" agent start || die "starting $m's agent"
		if waitlog "$m" "$since" "path: no change" 60; then
			sn2=$("w$m" snap)
			local ans9=marker
			[ "$body" = "$MARK" ] || ans9=$(say "$body" | head -1 | mask)
			note "$m: stopped, the page answered '$ans9', the path $([ "$sn1" = "$sn0" ] && echo stayed || echo CHANGED); started: $("w$m" log "$since" | grep -F 'path: no change' | head -1 | mask); the path $([ "$sn2" = "$sn0" ] && echo unchanged || echo CHANGED)"
			[ "$body" = "$MARK" ] && [ "$sn1" = "$sn0" ] && [ "$sn2" = "$sn0" ] || p9=0
		else
			note "$m: started again, no \"path: no change\" in 60 s: $("w$m" log "$since" | grep '^path: ' | head -5 | mask | tr '\n' ' ')"
			p9=0
		fi
	done
	if [ $p9 = 1 ]; then pass "N.9 the agent stopped on either node: the page still answers, and the device, its peers and the rules stay; started again, its apply changes nothing"
	else bad "N.9 (above)"; fi

	step "N.10 node-2 rebooted: the page answers again with no command"
	local b0x b1x t1 t2 ans=0 al0 al1
	b0x=$(wB boot) al0=$(wB allowed)
	t1=$SECONDS
	wsshB "sudo -n systemctl reboot" >/dev/null 2>&1
	sleep 10
	end=$((SECONDS + 300))
	until b1x=$(wB boot 2>/dev/null) && [ -n "$b1x" ] && [ "$b1x" != "$b0x" ]; do
		[ $SECONDS -lt $end ] || die "B did not come back over ssh within 300 s of its reboot"
		sleep 3
	done
	t2=$SECONDS
	end=$((SECONDS + 180))
	until [ "$(pageget "")" = "$MARK" ]; do
		[ $SECONDS -lt $end ] || break
		sleep 2
	done
	[ "$(pageget "")" = "$MARK" ] && ans=1
	note "B answered ssh $((t2 - t1)) s after the reboot command; the page answered $((SECONDS - t1)) s after it"
	al1=$(wB allowed)
	note "node-2's device after the reboot: $(say "$al1" | mask | tr '\t' ' ')$([ "$al1" = "$al0" ] && echo ", as before" || echo ", NOT as before: $(say "$al0" | mask | tr '\t' ' ')")"
	if [ $ans = 1 ] && [ -n "$al1" ] && [ "$al1" = "$al0" ]; then
		pass "N.10 node-2 rebooted: the page answers again with no command once its agent is back"
	else
		bad "N.10 after node-2's reboot (above)"
	fi

	step "N cleanup"
	eval "$CLEAN"
	CLEAN=""
	note "left on purpose: the cluster on A and node-2 on B, installed, with the bundle in $NWD on each. To remove: on B, cd $NWD && sudo ./nextgen/install remove; then on A, cd $NWD && sudo ./nextgen/install remove --purge"
}

[ "$MODE" = machines ] || [ "$MODE" = wired ] || laptop
WIRED_RAN=0
# wired_end: N.0 to N.10 when the mode asks for them, then the end: exit 1 if any step failed.
wired_end() {
	if [ "$MODE" = all ] || [ "$MODE" = wired ]; then wired; fi
	DONE=1
	[ "$FAILED" = 0 ] || { say ""; say "FAILED: at least one step failed (above)"; exit 1; }
}
if [ "$MODE" = wired ]; then
	wired_end
	[ "$WIRED_RAN" = 0 ] || { say ""; say "second-path: N.0 to N.10 passed"; }
	exit 0
fi

# ---- the two machines ------------------------------------------------------------------------
if [ "$MODE" = laptop ] || [ -z "${PATH_A_SSH:-}" ] || [ -z "${PATH_B_SSH:-}" ]; then
	[ "$MODE" = laptop ] || say "SKIP P.1 to P.10: PATH_A_SSH and PATH_B_SSH are not set: no machines"
	wired_end
	exit 0
fi
SSHO=(-o BatchMode=yes -o ConnectTimeout=10 -o ServerAliveInterval=15 -o ServerAliveCountMax=8 -o LogLevel=ERROR)
[ -n "${PATH_SSH_CONFIG:-}" ] && SSHO=(-F "$PATH_SSH_CONFIG" "${SSHO[@]}")
RD=/var/tmp/nextgen-path
# shellcheck disable=SC2029 # the commands are this script's, expanded here on purpose
sshA() { ssh "${SSHO[@]}" "$PATH_A_SSH" "$@"; }
# shellcheck disable=SC2029
sshB() { ssh "${SSHO[@]}" "$PATH_B_SSH" "$@"; }
# rA/rB FUNCTION ARGS...: a function of lib.sh, as root.
rA() { sshA "sudo -n bash $RD/lib.sh $(printf '%q ' "$@")"; }
rB() { sshB "sudo -n bash $RD/lib.sh $(printf '%q ' "$@")"; }
LABELS_A="i1 i4" LABELS_B="i2 i3"

step "setup: two machines, four instances, two descriptions"
for m in A B; do
	r=$("ssh$m" "mkdir -p $RD && cat >$RD/lib.sh && sudo -n bash $RD/lib.sh fresh" <"$WORK/lib.sh" 2>&1)
	case $r in "fresh "*) ;; *) die "machine $m refused: ${r:-does not answer over ssh}" ;; esac
	# shellcheck disable=SC2034 # read by the eval below
	read -r _ arch host <<<"$r"
	eval "HOST_$m=\$host ARCH_$m=\$arch"
done
[ "$ARCH_A" = "$ARCH_B" ] || die "the machines differ in architecture"
case $ARCH_A in x86_64) GOARCH=amd64 ;; aarch64) GOARCH=arm64 ;; *) die "architecture $ARCH_A" ;; esac
read -r ADDR_B _ <<<"$(rB route 192.0.2.1)"
[ -n "$ADDR_B" ] || die "B has no IPv4 default route"
read -r ADDR_A IF_A <<<"$(rA route "$ADDR_B")"
[ -n "$ADDR_A" ] && [ -n "$IF_A" ] || die "A has no route to B"
MASK="s/$ADDR_A/A-ADDRESS/g; s/$ADDR_B/B-ADDRESS/g; s/$HOST_A/A-HOST/g; s/$HOST_B/B-HOST/g; s/$PATH_A_SSH/A-HOST/g; s/$PATH_B_SSH/B-HOST/g"
CLEAN="rA clean $LABELS_A >/dev/null 2>&1; rB clean $LABELS_B >/dev/null 2>&1"
(cd "$ROOT" && GOOS=linux GOARCH=$GOARCH CGO_ENABLED=0 nice -n 19 go build -p 2 -o "$WORK/nextgen" ./cmd/nextgen) || die "go build for linux/$GOARCH"
for m in A B; do
	"ssh$m" "cat >$RD/nextgen && chmod 0755 $RD/nextgen" <"$WORK/nextgen" || die "copying the binary to $m"
	"ssh$m" "cat >$RD/pt.py" <"$WORK/pt.py" || die "copying pt.py to $m"
	note "$m: $("r$m" packages | tr '\n' ' ')"
done
"$WORK/nextgen-here" debug path addresses 2 4 >"$WORK/addr.json" 2>/dev/null ||
	(cd "$ROOT" && nice -n 19 go run ./cmd/nextgen debug path addresses 2 4) >"$WORK/addr.json" || die "debug path addresses"
addr() { python3 -I -c 'import json, sys; d = json.load(open(sys.argv[1])); print(d[sys.argv[2]] if len(sys.argv) < 4 else d[sys.argv[2]][int(sys.argv[3])])' "$WORK/addr.json" "$@"; }
PREFIX=$(addr prefix) N1=$(addr nodes 0) N2=$(addr nodes 1)
I1=$(addr instances 0) I2=$(addr instances 1) I3=$(addr instances 2) I4=$(addr instances 3)
MASK="$MASK; s/$N1/N1/g; s/$N2/N2/g; s/$I1/I1/g; s/$I2/I2/g; s/$I3/I3/g; s/$I4/I4/g; s|$PREFIX|PREFIX/48|g"
note "cluster prefix and addresses from internal/netaddr, for new identities: node-1 N1 and node-2 N2 (subnet 0), I1 to I4 (subnet 1)"
rA node "$N1" || die "nextgen0 on A"
rB node "$N2" || die "nextgen0 on B"
VE1=$(rA inst i1 "$I1" "$PREFIX" "$N1") || die "instance i1 on A: $VE1"
VE4=$(rA inst i4 "$I4" "$PREFIX" "$N1") || die "instance i4 on A: $VE4"
VE2=$(rB inst i2 "$I2" "$PREFIX" "$N2") || die "instance i2 on B: $VE2"
VE3=$(rB inst i3 "$I3" "$PREFIX" "$N2") || die "instance i3 on B: $VE3"
rA serve i1 8080 || die "server in i1"
rA serve i4 8080 || die "server in i4"
note "A (node-1): i1 and i4 serve TCP 8080; B (node-2): i2 and i3; each a namespace with a veth, its /128 and the /48 via fe80::1"
KEY_A=$(rA key) KEY_B=$(rB key)
nodepath_key_ok() { python3 -I -c 'import base64, sys; sys.exit(0 if len(base64.b64decode(sys.argv[1])) == 32 else 1)' "$1" 2>/dev/null; }
{ nodepath_key_ok "$KEY_A" && nodepath_key_ok "$KEY_B"; } || die "no public key from debug path key: A '$KEY_A' B '$KEY_B'"
MASK="$MASK; s|$KEY_A|KEY-A|g; s|$KEY_B|KEY-B|g"
note "each node made its WireGuard key: $(sshA "sudo -n stat -c '%n mode %a, owner %U' $RD/state/path.key" | sed "s|$RD/||")"
python3 -I - "$WORK/in.json" <<PY || die "the inputs"
import json, sys
json.dump({"prefix": "$PREFIX", "n1": "$N1", "n2": "$N2",
           "inst": {"i1": "$I1", "i2": "$I2", "i3": "$I3", "i4": "$I4"},
           "veth": {"i1": "$VE1", "i2": "$VE2", "i3": "$VE3", "i4": "$VE4"},
           "key_a": "$KEY_A", "key_b": "$KEY_B", "ep_a": "$ADDR_A:51820", "ep_b": "$ADDR_B:51820"}, open(sys.argv[1], "w"))
PY
python3 -I "$WORK/descs.py" "$WORK/in.json" "$WORK" || die "the descriptions"
for f in a-full a-noi3 a-noi2 a-nopeer; do sshA "cat >$RD/$f.json" <"$WORK/$f.json" || die "copying $f"; done
sshB "cat >$RD/b-full.json" <"$WORK/b-full.json" || die "copying b-full"
OUT=$(rA apply a-full.json 2>&1) || die "apply on A: $OUT"
note "A: $(say "$OUT" | wc -l | tr -d ' ') changes: $(say "$OUT" | mask | sed 's/^changed: //; s/ (.*//; s/: endpoint.*//; s/ via the device, from N1//; s|/var/tmp/nextgen-path/||' | tr '\n' ';' | sed 's/;/; /g; s/; $//')"
OUT=$(rB apply b-full.json 2>&1) || die "apply on B: $OUT"
note "B: $(say "$OUT" | wc -l | tr -d ' ') changes"
MARK="nextgen-path-marker-$(od -An -N8 -tx1 /dev/urandom | tr -d ' \n')"
rA cap p6 "$IF_A" "ip and host $ADDR_B" >/dev/null || die "the capture on A"

# ctr M NAME: a counter on machine M; rxfe M: WireGuard's refused sources on M
ctr() { "r$1" counter "$2"; }
rxfe() { "r$1" rxfe; }
# allowed_ok M WANTKEY ADDRS...: the device lists one peer, WANTKEY, allowed exactly ADDRS (/128)
allowed_ok() {
	local m=$1 key=$2 got want
	shift 2
	got=$("r$m" allowed)
	want=$(printf '%s/128\n' "$@" | sort | tr '\n' ' ')
	[ "$(say "$got" | grep -c .)" = 1 ] || { say "$m lists $(say "$got" | grep -c .) peers"; return 1; }
	[ "$(say "$got" | cut -f1)" = "$key" ] || { say "$m's peer is not the other node's key"; return 1; }
	[ "$(say "$got" | cut -f2 | tr ' ' '\n' | sort | tr '\n' ' ')" = "$want" ] || { say "$m allows $(say "$got" | cut -f2) where its description names $want"; return 1; }
}

# ---- P.1 -------------------------------------------------------------------------------------
step "P.1 the devices and their peers"
r1="" r2=""
if r1=$(allowed_ok A "$KEY_B" "$N2" "$I2" "$I3") && r2=$(allowed_ok B "$KEY_A" "$N1" "$I1" "$I4"); then
	note "A: peer KEY-B allowed N2 I2 I3; B: peer KEY-A allowed N1 I1 I4; no apply process is running: $(sshA "pgrep -fc 'nextgen debug pat[h]' || true") on A, $(sshB "pgrep -fc 'nextgen debug pat[h]' || true") on B"
	pass "P.1 each node's device lists one peer with the allowed addresses the description names and no other"
else
	note "$r1 $r2"
	bad "P.1 each node's device lists one peer with the allowed addresses the description names and no other"
fi

# ---- P.2 -------------------------------------------------------------------------------------
step "P.2 a declared call from node-2 to node-1"
ok=0
for n in $(seq 20); do
	r=$(rB in i2 hello "$I1" 8080 "$MARK-$n" 5) && ok=$((ok + 1))
done
seen=$(rA log i1 | grep -c " conn $I2 hello $MARK-")
if [ "$ok" = 20 ] && [ "$seen" = 20 ]; then
	note "20 of 20 answered: \"$(say "$r" | sed "s/$MARK/MARKER/")\"; i1 logged 20 connections from I2"
	pass "P.2 a declared call from an instance on node-2 reaches an instance on node-1, and the reply returns"
else
	note "$ok of 20 answered; i1 logged $seen from I2; last: $r"
	bad "P.2 a declared call from an instance on node-2 reaches an instance on node-1, and the reply returns"
fi

# ---- P.3 -------------------------------------------------------------------------------------
step "P.3 an instance with no declared call to it"
b0=$(ctr B drop_out) a0=$(ctr A drop_in)
r4=$(rB in i3 hello "$I4" 8080 "$MARK-i4" 5)
r3=$(rB in i3 hello "$I1" 8080 "$MARK-p3" 3)
rc=$?
b1=$(ctr B drop_out) a1=$(ctr A drop_in)
from3=$(rA log i1 | grep -c " conn $I3 ")
if [ "$rc" != 0 ] && [ "$from3" = 0 ] && [ $((b1 - b0)) -ge 1 ] && case $r4 in *"reply from i4"*) true ;; *) false ;; esac; then
	note "i3 -> i4:8080, its call: \"$(say "$r4" | sed "s/$MARK/MARKER/")\"; i3 -> i1:8080: $r3"
	note "node-2's drop_out counted $((b1 - b0)); node-1's drop_in $((a1 - a0)); i1 logged nothing from I3"
	pass "P.3 an instance on node-2 with no declared call does not reach it, on the same port"
else
	note "i3 -> i4: $r4; i3 -> i1 (rc $rc): $r3; drop_out +$((b1 - b0)); i1 logged $from3 from I3"
	bad "P.3 an instance on node-2 with no declared call does not reach it, on the same port"
fi

# ---- P.4 -------------------------------------------------------------------------------------
step "P.4 the three checks, each alone"
p4=0
# try3 TAG: i3 -> i1:8080 once, with a capture on i1's veth of what arrives there from I3. Sets r
# (what i3 got) and seen (packets from I3 at i1's interface).
try3() {
	r="" seen=-1
	rA cap "$1" "$VE1" "ip6 and src host $I3" >/dev/null || { r="no capture on i1's veth"; return; }
	r=$(rB in i3 hello "$I1" 8080 "$MARK-$1" 3) && p4=1
	sleep 0.3
	rA capstop "$1"
	seen=$(rA capread "$1" | grep -c .)
}
# part 1: node-2's rule removed by hand
note "$(rB ruledel forward drop_out)"
a0=$(ctr A drop_in) x0=$(rxfe A)
try3 p4a
a1=$(ctr A drop_in) x1=$(rxfe A)
if [ $((a1 - a0)) -ge 1 ] && [ "$x1" = "$x0" ] && [ "$seen" = 0 ]; then
	note "1. node-2's rule gone: i3 -> i1 gets \"$r\"; WireGuard took it (it reached node-1's forward chain), and node-1's drop_in counted $((a1 - a0)); rx_frame_errors $((x1 - x0)); nothing from I3 reached i1's interface"
else
	p4=1
	note "1. FAILED: i3 -> i1: $r; node-1 drop_in +$((a1 - a0)), rx_frame_errors +$((x1 - x0)); $seen packets from I3 at i1's interface"
fi
# part 2: node-1's rule removed, node-2's back
OUT=$(rB apply b-full.json 2>&1)
note "B: $(say "$OUT" | tr '\n' ' ')"
note "$(rA ruledel forward drop_in)"
b0=$(ctr B drop_out) x0=$(rxfe A)
try3 p4b
b1=$(ctr B drop_out) x1=$(rxfe A)
if [ $((b1 - b0)) -ge 1 ] && [ "$x1" = "$x0" ] && [ "$seen" = 0 ]; then
	note "2. node-1's rule gone, node-2's back: i3 -> i1 gets \"$r\"; node-2's drop_out counted $((b1 - b0)); node-1's rx_frame_errors $((x1 - x0)); nothing from I3 reached i1's interface"
else
	p4=1
	note "2. FAILED: i3 -> i1: $r; node-2 drop_out +$((b1 - b0)), node-1 rx_frame_errors +$((x1 - x0)); $seen packets from I3 at i1's interface"
fi
# part 3: both removed, and i3 out of node-1's allowed addresses
OUT=$(rA apply a-noi3.json 2>&1)
note "A, a description without i3: $(say "$OUT" | grep -c changed) changes, among them: $(say "$OUT" | grep 'peer node-2' | sed 's/^changed: //')"
note "$(rA ruledel forward drop_in)"
note "$(rB ruledel forward drop_out)"
x0=$(rxfe A)
try3 p4c
x1=$(rxfe A)
if [ $((x1 - x0)) -ge 1 ] && [ "$seen" = 0 ]; then
	note "3. both rules gone, I3 not among node-1's allowed addresses: i3 -> i1 gets \"$r\"; node-1's WireGuard rx_frame_errors counted $((x1 - x0)); nothing from I3 reached i1's interface"
else
	p4=1
	note "3. FAILED: i3 -> i1: $r; node-1 rx_frame_errors +$((x1 - x0)); $seen packets from I3 at i1's interface; node-1 allows from node-2: $(rA allowed | cut -f2)"
fi
from3=$(rA log i1 | grep -c " conn $I3 ")
[ "$from3" = 0 ] || { p4=1; note "i1 logged $from3 connections from I3"; }
{ rA apply a-full.json >/dev/null 2>&1 && rB apply b-full.json >/dev/null 2>&1; } || p4=1
r=$(rB in i3 hello "$I4" 8080 "$MARK-p4d" 5) || p4=1
note "restored on both by apply; i3 -> i4 again: \"$(say "$r" | sed "s/$MARK/MARKER/")\""
if [ "$p4" = 0 ]; then
	pass "P.4 the three checks each hold alone: with node-2's own rule removed by hand node-1 still drops P.3's packet though WireGuard accepts its source (node-1's drop_in counts it), with node-1's rule removed and node-2's back node-2 drops it (node-2's drop_out), and with both rules removed and the instance's address taken out of the allowed addresses WireGuard drops it (node-1's rx_frame_errors)"
else
	bad "P.4 the three checks each hold alone"
fi

# ---- P.5 -------------------------------------------------------------------------------------
step "P.5 node-2 itself, outside any instance"
b0=$(ctr B drop_node_out)
r=$(rB host connect "$I1" 8080 3)
rc=$?
b1=$(ctr B drop_node_out)
fromN2=$(rA log i1 | grep -c " conn $N2 ")
if [ "$rc" != 0 ] && [ $((b1 - b0)) -ge 1 ] && [ "$fromN2" = 0 ]; then
	note "node-2 -> i1:8080: $r; node-2's drop_node_out counted $((b1 - b0)); i1 logged nothing from N2"
	pass "P.5 from node-2 itself, outside any instance, a connection to an instance on node-1 is dropped"
else
	note "node-2 -> i1 (rc $rc): $r; drop_node_out +$((b1 - b0)); i1 logged $fromN2 from N2"
	bad "P.5 from node-2 itself, outside any instance, a connection to an instance on node-1 is dropped"
fi

# ---- P.6 -------------------------------------------------------------------------------------
step "P.6 what passed between the machines during P.2 to P.5"
rA capstop p6
all=$(rA capread p6 | grep -c .)
other=$(rA capread p6 "not (udp and src port 51820 and dst port 51820)" | grep -c .)
inmark=$(rA capgrep p6 "$MARK")
inlog=$(rA log i1 | grep -c "$MARK")
if [ "$all" -gt 0 ] && [ "$other" = 0 ] && [ "$inmark" = 0 ] && [ "$inlog" -ge 20 ]; then
	note "$all packets between A and B, all UDP from port 51820 to port 51820; the marker is in $inlog lines of i1's log and in none of the capture's bytes"
	pass "P.6 a capture between the machines during the calls holds the path's UDP port and nothing readable: a marker sent in the call is in none of it"
else
	note "$all packets, $other not UDP 51820 to 51820, the marker $inmark times in the capture, $inlog in i1's log"
	rA capread p6 "not (udp and src port 51820 and dst port 51820)" | head -3 | mask
	bad "P.6 a capture between the machines during the calls holds the path's UDP port and nothing readable: a marker sent in the call is in none of it"
fi

# ---- P.7 -------------------------------------------------------------------------------------
step "P.7 1 MiB each way, the segment size clamped"
rA cap p7 nextgen-wg "ip6 and tcp and ip6[53] & 2 != 0" >/dev/null || bad "P.7: the capture on A's device"
up=$(rB in i2 up "$I1" 8080 1048576)
upr=$?
down=$(rB in i2 down "$I1" 8080 1048576)
downr=$?
sleep 0.5
rA capstop p7
syns=$(rA capv p7 "ip6")
nsyn=$(say "$syns" | grep -c 'Flags \[S')
nmss=$(say "$syns" | grep -c 'mss 1360')
others=$(say "$syns" | grep -o 'mss [0-9]*' | grep -vc 'mss 1360')
mtu=$(sshA "cat /sys/class/net/nextgen-wg/mtu")
if [ "$upr" = 0 ] && [ "$downr" = 0 ] && [ "$nsyn" -ge 4 ] && [ "$nmss" = "$nsyn" ] && [ "$others" = 0 ] && [ "$mtu" = 1420 ]; then
	note "$up; $down; on A's device (mtu $mtu) $nsyn SYN and SYN-ACK segments, each with mss 1360"
	pass "P.7 a 1 MiB body crosses whole in both directions with the TCP segment size clamped for a device MTU of 1420"
else
	note "up (rc $upr): $up; down (rc $downr): $down; mtu $mtu; $nsyn SYN segments, $nmss with mss 1360, $others other"
	say "$syns" | grep 'Flags \[S' | head -4 | mask
	bad "P.7 a 1 MiB body crosses whole in both directions with the TCP segment size clamped for a device MTU of 1420"
fi

# ---- P.8 -------------------------------------------------------------------------------------
step "P.8 an address taken out of the description"
rB bg i2 "$RD/p8.out" stream "$I1" 8080 10 12 p8
sleep 2
OUT=$(rA tapply a-noi2.json 2>&1)
ar=$?
read -r _ t0 t1 <<<"$(say "$OUT" | grep '^T ')"
OUT=$(say "$OUT" | grep -v '^T ')
sleep 3
after=$(rA allowed | cut -f2)
routes=$(sshA "ip -6 route show dev nextgen-wg")
callers=$(sshA "sudo -n nft list set inet nextgen-path callers")
r=$(rB in i2 hello "$I1" 8080 "$MARK-p8" 3)
rc=$?
fig=$(rA log i1 | python3 -I -c '
import sys
t0, t1, ip = float(sys.argv[1]), float(sys.argv[2]), sys.argv[3]
ts = [float(l.split()[0]) for l in sys.stdin if l.split()[1:4] == ["line", ip, "p8"]]
before = [t for t in ts if t < t0]
late = [t for t in ts if t > t1 + 0.2]
last = max(ts) if ts else 0
print(len(before), len(late), "%.0f" % ((last - t0) * 1000), "%.0f" % ((t1 - t0) * 1000))
' "$t0" "$t1" "$I2")
read -r nbefore nlate lastms applyms <<<"$fig"
sleep 8
if [ "$ar" = 0 ] && [ "$nbefore" -gt 50 ] && [ "$nlate" = 0 ] && [ "$rc" != 0 ] &&
	! say "$after" | grep -q "$I2" && ! say "$routes" | grep -q "^$I2 " && ! say "$callers" | grep -q "$I2"; then
	note "a stream of a line every 10 ms from i2: $nbefore lines before the apply; the last line reached i1 ${lastms} ms after the apply began, and the apply took ${applyms} ms; nothing after"
	note "after it, node-1 allows from node-2: $(say "$after" | mask); no route and no caller for I2; a new call from i2: $r"
	pass "P.8 an address removed from the description is unreachable after the next apply, and a connection open before it stops (the last line ${lastms} ms after the apply began; the apply took ${applyms} ms)"
else
	note "apply rc $ar: $(say "$OUT" | tr '\n' ' '); $nbefore lines before, $nlate after; last ${lastms} ms; apply ${applyms} ms; new call (rc $rc): $r"
	note "allowed after: $after"
	bad "P.8 an address removed from the description is unreachable after the next apply, and a connection open before it stops"
fi
# A whole peer out of the description: the device stays, with no peer, route or caller.
OUT=$(rA apply a-nopeer.json 2>&1)
ar=$?
np=$(rA allowed | grep -c .)
nr=$(sshA "ip -6 route show dev nextgen-wg" | grep -c .)
cl=$(sshA "sudo -n nft list set inet nextgen-path callers" | grep -cE "$I2|$I3")
dv=$(sshA "ip -o link show nextgen-wg" | grep -c .)
r=$(rB in i2 hello "$I1" 8080 "$MARK-p8p" 3)
rc=$?
if [ "$ar" = 0 ] && [ "$np" = 0 ] && [ "$nr" = 0 ] && [ "$cl" = 0 ] && [ "$dv" = 1 ] && [ "$rc" != 0 ]; then
	note "a description with no peer: $(say "$OUT" | grep -c changed) changes ($(say "$OUT" | grep -o 'peer node-2 removed')); the device stays with no peer, no route and no caller; i2 -> i1: $r"
else
	note "no peer: apply rc $ar: $(say "$OUT" | mask | tr '\n' ' '); peers $np, routes $nr, callers from node-2 $cl, device $dv; i2 -> i1 (rc $rc): $r"
	bad "P.8 a peer removed from the description leaves the device, its routes and the rules"
fi
rA apply a-full.json >/dev/null 2>&1 || bad "P.8: apply a-full.json again"
r=$(rB in i2 hello "$I1" 8080 "$MARK-p8b" 5) || bad "P.8: i2 does not reach i1 after a-full.json is applied again: $r"

# ---- P.9 -------------------------------------------------------------------------------------
step "P.9 apply twice; remove"
p9=0
sA=$(rA snap) sB=$(rB snap)
rB bg i2 "$RD/p9.out" stream "$I1" 8080 10 4 p9
sleep 1
OA=$(rA apply a-full.json 2>&1) OB=$(rB apply b-full.json 2>&1)
sleep 4
[ "$OA" = "no change: the path is as described" ] && [ "$OB" = "no change: the path is as described" ] || { p9=1; note "a second apply: A: $OA; B: $OB"; }
[ "$sA" = "$(rA snap)" ] && [ "$sB" = "$(rB snap)" ] || { p9=1; note "a snapshot differs after the second apply"; }
gap=$(rA log i1 | python3 -I -c '
import sys
ts = [float(l.split()[0]) for l in sys.stdin if l.split()[1:4] == ["line", sys.argv[1], "p9"]]
print(len(ts), "%.0f" % (max(b - a for a, b in zip(ts, ts[1:])) * 1000) if len(ts) > 1 else "none")
' "$I2")
read -r nlines maxgap <<<"$gap"
{ [ "$nlines" -gt 200 ] && [ "$maxgap" != none ] && [ "$maxgap" -lt 100 ]; } || { p9=1; note "the stream through the second apply: $nlines lines, the longest gap $maxgap ms"; }
note "a second apply on each: \"$OA\"; the device, peers, routes, address and table listed the same before and after; a stream from i2 through it: $nlines lines, the longest gap ${maxgap} ms"
RA=$(rA remove 2>&1) RB=$(rB remove 2>&1)
lA=$(rA left) lB=$(rB left)
want="$RD/state/path.key 600"
[ "$lA" = "$want" ] && [ "$lB" = "$want" ] || { p9=1; note "left after remove: A: $lA; B: $lB"; }
for r in "$RA" "$RB"; do
	say "$r" | grep -q "^kept: $RD/state/path.key" || { p9=1; note "remove did not say the key file is kept: $r"; }
done
note "remove on A: $(say "$RA" | cut -d: -f1-2 | sed "s|$RD/||g" | tr '\n' ';' | sed "s/;/; /g; s/; $//")"
note "left on each: only state/path.key, mode 600"
{ rA apply a-full.json >/dev/null 2>&1 && rB apply b-full.json >/dev/null 2>&1; } || { p9=1; note "apply after remove failed"; }
[ "$(rA key)" = "$KEY_A" ] && [ "$(rB key)" = "$KEY_B" ] || { p9=1; note "a public key changed across remove"; }
r=$(rB in i2 hello "$I1" 8080 "$MARK-p9" 5) || { p9=1; note "after remove and apply, i2 -> i1: $r"; }
note "applied again after remove: the same public keys, and i2 -> i1 answers"
if [ "$p9" = 0 ]; then
	pass "P.9 apply twice changes nothing; remove leaves nothing"
else
	bad "P.9 apply twice changes nothing; remove leaves nothing"
fi

# ---- P.10 ------------------------------------------------------------------------------------
step "P.10 a machine that is not a peer"
rA cap p10 "$IF_A" "udp and host $ADDR_B and port 51999" >/dev/null || bad "P.10: the capture on A"
r=$(rB intruder "$KEY_A" "$ADDR_A:51820" "$I2" "$PREFIX" 2>&1) || bad "P.10: making the device: $r"
c0=$(rA log i1 | grep -c " conn ")
r1=$(rB intruderdo connect "$I1" 8080 6)
rc1=$?
r2=$(rB intruderdo hello "$I4" 8080 "$MARK-p10" 6)
rc2=$?
sleep 1
rA capstop p10
c1=$(rA log i1 | grep -c " conn ")
toA=$(rA capread p10 "src host $ADDR_B and src port 51999 and dst port 51820" | grep -c .)
fromA=$(rA capread p10 "dst host $ADDR_B and dst port 51999" | grep -c .)
hs=$(rB intruderwg | head -1 | cut -f2)
peers=$(rA allowed | grep -c .)
rB intruderoff
if [ "$rc1" != 0 ] && [ "$rc2" != 0 ] && [ "$c1" = "$c0" ] && [ "$toA" -ge 1 ] && [ "$fromA" = 0 ] && [ "$hs" = 0 ] && [ "$peers" = 1 ]; then
	note "a device on B with its own key, claiming I2, node-1's key and endpoint as its peer: to i1 \"$r1\", to i4 \"$r2\""
	note "A's port 51820 received $toA of its handshake packets and sent nothing back; its latest handshake: never; node-1 still lists one peer; i1 logged no connection"
	pass "P.10 a machine that is not a peer, with a key of its own, reaches no instance"
else
	note "to i1 (rc $rc1): $r1; to i4 (rc $rc2): $r2; i1 connections $c0 -> $c1; to A $toA, from A $fromA; handshake $hs; node-1 peers $peers"
	bad "P.10 a machine that is not a peer, with a key of its own, reaches no instance"
fi

# ---- P.7s, with PATH_RUNSC=1 ---------------------------------------------------------------------
# Last, so that every step above runs with the plain servers. i1's server moves into a runsc
# sandbox in i1's namespace, as a Sandbox-class instance runs, and P.7's two transfers run again.
# With the clamp, gVisor must keep to the segment size it is given, and node-1 then has no cause
# to send it a "packet too big". Then the clamp rules are removed by hand on both nodes, and the
# transfers run once more: whether gVisor follows the "packet too big" node-1 sends it is
# printed, not passed or failed, since the clamp is what the path relies on.
if [ "${PATH_RUNSC:-}" != 1 ]; then
	say ""
	say "SKIP P.7s P.7 with a Sandbox-class (runsc) instance: PATH_RUNSC=1 is not set"
else
	step "P.7s P.7 with i1's server in a runsc sandbox"
	p7s=0
	GVREL=$(sed -n 's/^GVISOR_REL=\([0-9.]*\)$/\1/p' "$ROOT/scripts/stage4-vm.sh")
	v=$(rA runsc "$GVREL" 2>&1) || p7s=1
	r=$(rA sandbox i1 8080 2>&1) || { p7s=1; note "the sandbox: $r"; }
	r=""
	for _ in $(seq 30); do r=$(rB in i2 hello "$I1" 8080 "$MARK-p7s" 2) && break; sleep 0.5; done
	ks=$(rA sandboxsock i1 8080)
	note "A: $v; i2 -> i1: \"$(say "$r" | sed "s/$MARK/MARKER/")\"; listening sockets on 8080 in i1's namespace's own kernel: $ks (the sandbox's netstack holds it)"
	SYNPTB="ip6 and ((tcp and ip6[53] & 2 != 0) or (icmp6 and ip6[40] == 2))"
	rA cap p7sv "$VE1" "$SYNPTB" >/dev/null || p7s=1
	rA cap p7sd nextgen-wg "ip6 and tcp and ip6[53] & 2 != 0" >/dev/null || p7s=1
	up=$(rB in i2 up "$I1" 8080 1048576)
	upr=$?
	down=$(rB in i2 down "$I1" 8080 1048576)
	downr=$?
	sleep 0.5
	rA capstop p7sv
	rA capstop p7sd
	vs=$(rA capv p7sv "ip6")
	ptb=$(say "$vs" | grep -c 'packet too big')
	own=$(say "$vs" | grep "$I1.8080 >" | grep -o 'mss [0-9]*' | sort -u | paste -sd ' ' -)
	given=$(say "$vs" | grep "> $I1.8080:" | grep -o 'mss [0-9]*' | sort -u | paste -sd ' ' -)
	dev=$(rA capv p7sd "ip6 and src host $I1" | grep -o 'mss [0-9]*' | sort -u | paste -sd ' ' -)
	if [ "$p7s" = 0 ] && [ "$upr" = 0 ] && [ "$downr" = 0 ] && [ "$ks" = 0 ] && [ "$ptb" = 0 ] && [ "$dev" = "mss 1360" ] && [ "$given" = "mss 1360" ]; then
		note "$up; $down; the sandbox offered ${own:-no mss} in its SYN-ACK, and node-1's clamp sent it on as $dev; the SYNs reached it with $given; node-1 sent it no \"packet too big\""
		pass "P.7s with i1's server in a runsc sandbox, a 1 MiB body crosses whole in both directions and gVisor keeps to the clamped segment size: node-1 sends it no \"packet too big\""
	else
		note "up (rc $upr): $up; down (rc $downr): $down; sockets in the kernel $ks; SYN-ACK on the veth: $own, on the device: $dev; SYN to it: $given; packet too big: $ptb"
		bad "P.7s with i1's server in a runsc sandbox, a 1 MiB body crosses whole in both directions and gVisor keeps to the clamped segment size"
	fi
	ca=$(rA clampdel) cb=$(rB clampdel)
	rA cap p7sb "$VE1" "$SYNPTB" >/dev/null
	down2=$(rB in i2 down "$I1" 8080 1048576)
	up2=$(rB in i2 up "$I1" 8080 1048576)
	sleep 0.5
	rA capstop p7sb
	vb=$(rA capv p7sb "ip6")
	ptb2=$(say "$vb" | grep -c 'packet too big')
	mtus=$(say "$vb" | grep -o 'mtu [0-9]*' | sort -u | paste -sd ' ' -)
	given2=$(say "$vb" | grep "> $I1.8080:" | grep -o 'mss [0-9]*' | sort -u | paste -sd ' ' -)
	note "the clamp rules removed by hand ($ca on A, $cb on B): the SYNs reached the sandbox with $given2; $down2; $up2; node-1 sent the sandbox $ptb2 \"packet too big\" (${mtus:-none})"
	case $down2 in *"sha256 matches"*) note "so gVisor followed the \"packet too big\": its segments shrank to the device's MTU and the body arrived whole" ;;
	*) note "so gVisor did not follow the \"packet too big\" in time: without the clamp a body from a Sandbox-class instance across nodes stalls" ;; esac
	{ rA apply a-full.json >/dev/null 2>&1 && rB apply b-full.json >/dev/null 2>&1; } || note "the clamp rules were not put back by apply"
	rA sandboxoff
fi

step "cleanup"
CLEAN=""
# shellcheck disable=SC2086 # the labels are words
cA=$(rA clean $LABELS_A 2>&1) cB=$(rB clean $LABELS_B 2>&1)
left="ip -o link | grep -cE 'nextgen|ngh' ; sudo -n nft list tables | grep -c nextgen; ls -d $RD 2>/dev/null | wc -l; pgrep -fc 'pt[.]py|tcpdum[p]|nextgen-path/gv/runs[c]' || true; grep -c nextgen-path /proc/self/mountinfo || true"
lA=$(sshA "$left" | tr '\n' ' ') lB=$(sshB "$left" | tr '\n' ' ')
note "A: $cA ($lA: links, tables, work folder, processes, mounts); B: $cB ($lB)"
[ "$lA" = "0 0 0 0 0 " ] && [ "$lB" = "0 0 0 0 0 " ] || bad "something of the script's is left on a machine"
wired_end
say ""
say "second-path: every step passed"
