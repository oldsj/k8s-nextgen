#!/usr/bin/env bash
# x2: can a workload in a gVisor sandbox send all its traffic through a WireGuard tunnel, with
# nothing leaving while the tunnel is down? Three shapes, cheapest first:
#   (a) the platform's exit: a kernel WireGuard device on the node, outside the sandbox; the
#       sandbox's veth is routed into it and every other way out is dropped, by rules the agent
#       could write. The sandbox knows nothing.
#   (b) the device handed to the sandbox: a kernel WireGuard device made on the node and moved
#       into the sandbox's network namespace, the namespace's only interface, so runsc's network
#       stack sends through it directly.
#   (c) a client inside the sandbox: wireguard-go on gVisor's tunnel device, with CAP_NET_ADMIN,
#       and a node rule that lets the sandbox's veth send only the tunnel's own packets.
#
# Everything is on one machine, in network namespaces: x2node stands in for the node's root
# namespace, x2prov is the VPN provider (kernel WireGuard) with a server behind it that only the
# tunnel reaches, and x2net is the network between them, holding the "leak" target that only the
# outside reaches. Private test addresses only; nothing is routed to the machine's own network.
#
# Run on the laptop. The machine is MICROVM_SSH from experiments/local.env (X2_ENV names another
# file); the script copies itself there and runs as root with sudo.
#
#   run.sh setup   packages (wireguard-tools, wireguard-go, iperf3), keys, namespaces, the
#                  provider, the servers, the node's rules and its exit device
#   run.sh a       shape (a): checks, tunnel down two ways, a second sandbox, throughput
#   run.sh b       shape (b): does runsc take the device; the same checks
#   run.sh c       shape (c): wireguard-go inside a sandbox; the same checks
#   run.sh clean   remove everything setup made (the packages stay installed)
#   run.sh all     setup, a, b, c, clean
#
# X2_RUNSC_EXTRA adds runsc flags (X2_DEBUG=1 adds --debug and a debug log per sandbox).
# X2_WGGO names a linux/amd64 wireguard-go binary for the second half of (c): the packaged one
# stops at the MTU ioctl, which gVisor lacks; README.md says how the one used here was built.
set -uo pipefail

if [ "${1:-}" != remote ]; then
	here=$(cd "$(dirname "$0")" && pwd)
	if [ -z "${MICROVM_SSH:-}" ]; then
		# shellcheck disable=SC1090
		. "${X2_ENV:-$here/../local.env}"
	fi
	H=${MICROVM_SSH:?MICROVM_SSH is not set: see experiments/local.env}
	cmd=${1:-}
	case $cmd in
	all)
		for c in setup a b c clean; do "$0" $c || { "$0" clean; exit 1; }; done
		exit 0 ;;
	setup|a|b|c|clean) ;;
	*) echo "usage: run.sh setup | a | b | c | clean | all" >&2; exit 2 ;;
	esac
	ssh -o BatchMode=yes "$H" 'sudo mkdir -p /var/tmp/x2 && sudo tee /var/tmp/x2/run.sh >/dev/null' <"$0" || exit 1
	if [ "$cmd" = c ] && [ -n "${X2_WGGO:-}" ]; then
		ssh -o BatchMode=yes "$H" 'sudo mkdir -p /var/tmp/x2/bin && sudo tee /var/tmp/x2/bin/wireguard-go-x2 >/dev/null && sudo chmod 755 /var/tmp/x2/bin/wireguard-go-x2' <"$X2_WGGO" || exit 1
	fi
	# shellcheck disable=SC2029
	ssh -o BatchMode=yes "$H" "sudo X2_RUNSC_EXTRA='${X2_RUNSC_EXTRA:-}' X2_DEBUG='${X2_DEBUG:-}' bash /var/tmp/x2/run.sh remote $*" </dev/null
	exit
fi

# ---- on the machine, as root ----
shift
W=/var/tmp/x2            # work folder: bundles, the rootfs bind, server logs
R=/run/x2                # tmpfs: keys, pids, captures
RR=$R/runsc              # runsc's state root for these sandboxes
ROOTFS=$W/rootfs         # a read-only bind of the machine's root filesystem: the sandboxes' image
L=$W/log
# The agent's runsc flags (internal/agent/sandbox, internal/agent/agent/exe.go) are its own --root
# and --overlay2=root:self,size=<release.RootfsWrites>; the rest is runsc's default: systrap,
# --network=sandbox in a namespace of the sandbox's own. Here the overlay is in memory, because the
# rootfs is a bind of / and root:self would put its backing file there. No other flag differs.
# shellcheck disable=SC2206
RUNSC=(runsc --root "$RR" --overlay2=root:memory ${X2_RUNSC_EXTRA:-})
[ -n "${X2_DEBUG:-}" ] && RUNSC+=(--debug "--debug-log=$L/runsc/%ID%/")

# Addresses. Underlay: x2node 172.30.0.2 and x2prov 172.30.1.2, through x2net. Leak target
# 172.30.9.9 and fd30:9::9 in x2net. Behind the provider, only through the tunnel: 10.99.0.1 and
# fd99::1. Tunnel addresses: provider 10.200.0.1; (a) 10.200.0.2, (b) .3, (c) .4.
# Workloads: 10.77.0.N/32 and fd77::N/128 behind host veth x2h-<x>, next hops 10.77.0.1 and fe80::1.
PROV=172.30.1.2
LEAK4=172.30.9.9 LEAK6=fd30:9::9
BEH4=10.99.0.1 BEH6=fd99::1
TABLE=2001               # the exit's routing table on the node

say() { printf '%s\n' "$*"; }
die() { say "FAIL: $*" >&2; exit 1; }
res() { printf 'RESULT %-4s %-34s %s\n' "$1" "$2" "$3"; } # shape, check, value
nx() { ip netns exec "$@"; }
now() { date +%s.%N; }
since() { awk -v a="$1" -v b="$(now)" 'BEGIN{printf "%.1f", b-a}'; }
mkdir -p "$W" "$L" "$R"

# in_wl WORKLOAD CMD...: run a command inside a sandbox (x2s*) or a plain namespace (x2w-*)
in_wl() {
	case $1 in
	x2s*) runsc --root "$RR" exec "$1" "${@:2}" ;;
	*) ip netns exec "$1" "${@:2}" ;;
	esac
}

write_srv() { # the servers: HTTP on :8080 answers with the caller's address; DNS on :53 answers two names
	cat >"$W/x2srv.py" <<'EOF'
import http.server, socket, socketserver, struct, sys, threading, time
LOG = sys.argv[1]
lock = threading.Lock()
def log(kind, ip, what):
    with lock, open(LOG, 'a') as f:
        f.write('%.3f %s %s %s\n' % (time.time(), kind, ip, what))
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        ip = self.client_address[0]
        log('http', ip, self.path)
        body = (ip + '\n').encode() if self.path != '/big' else bytes(8 << 20)
        self.send_response(200)
        self.send_header('Content-Length', str(len(body)))
        self.end_headers()
        self.wfile.write(body)
    def log_message(self, *a): pass
def http_srv(addr):
    class S(socketserver.ThreadingMixIn, http.server.HTTPServer):
        address_family = socket.AF_INET6 if ':' in addr else socket.AF_INET
        daemon_threads = True
        allow_reuse_address = True
    S((addr, 8080), H).serve_forever()
NAMES = {'behind.x2.test': ('10.99.0.1', 'fd99::1'), 'leak.x2.test': ('172.30.9.9', 'fd30:9::9')}
def dns_srv(addr):
    s = socket.socket(socket.AF_INET6 if ':' in addr else socket.AF_INET, socket.SOCK_DGRAM)
    s.bind((addr, 53))
    while True:
        q, peer = s.recvfrom(1500)
        try:
            tid = struct.unpack('!H', q[:2])[0]
            i, labels = 12, []
            while q[i]:
                labels.append(q[i + 1:i + 1 + q[i]].decode()); i += 1 + q[i]
            qtype = struct.unpack('!H', q[i + 1:i + 3])[0]
            question, name = q[12:i + 5], '.'.join(labels).lower()
            log('dns', peer[0], name)
            ans, an, rcode = b'', 0, 0
            if name in NAMES:
                v4, v6 = NAMES[name]
                if qtype == 1:
                    ans, an = b'\xc0\x0c' + struct.pack('!HHIH', 1, 1, 30, 4) + socket.inet_pton(socket.AF_INET, v4), 1
                elif qtype == 28:
                    ans, an = b'\xc0\x0c' + struct.pack('!HHIH', 28, 1, 30, 16) + socket.inet_pton(socket.AF_INET6, v6), 1
            else:
                rcode = 3
            s.sendto(struct.pack('!HHHHHH', tid, 0x8180 | rcode, 1, an, 0, 0) + question + ans, peer)
        except Exception as e:
            log('dnserr', peer[0], repr(e))
for a in sys.argv[2:]:
    threading.Thread(target=http_srv, args=(a,), daemon=True).start()
    threading.Thread(target=dns_srv, args=(a,), daemon=True).start()
while True:
    time.sleep(3600)
EOF
}

# ---- the node's rules. One nft table, as the agent keeps one: an exit's veths leave only by
# the exit device and hear only from it; name lookups to the node's resolver go to the provider's
# resolver through the tunnel; a tunnel client's veth (shape c) sends only its tunnel's packets.
node_rules() {
	nx x2node nft -f - <<EOF || die "nft x2node"
table inet x2 {}
delete table inet x2
table inet x2 {
  set exitv { type ifname; }
  set tunv { type ifname; }
  chain prerouting { type nat hook prerouting priority dstnat; policy accept;
    iifname @exitv ip daddr 10.77.0.1 udp dport 53 dnat ip to $BEH4
    iifname @exitv ip daddr 10.77.0.1 tcp dport 53 dnat ip to $BEH4
  }
  chain forward { type filter hook forward priority filter; policy accept;
    oifname "x2wg" tcp flags syn tcp option maxseg size set rt mtu
    iifname @exitv oifname != "x2wg" counter drop comment "exit-out"
    oifname @exitv iifname != "x2wg" counter drop comment "exit-in"
    iifname @tunv ct state established,related accept
    iifname @tunv ip daddr $PROV udp dport 51820 accept
    iifname @tunv counter drop comment "tun-out"
    oifname @tunv ct state established,related accept
    oifname @tunv counter drop comment "tun-in"
  }
  chain input { type filter hook input priority filter; policy accept;
    icmpv6 type { nd-neighbor-solicit, nd-neighbor-advert, nd-router-solicit } accept
    iifname @exitv counter drop comment "exit-node"
    iifname @tunv counter drop comment "tun-node"
  }
  chain postrouting { type nat hook postrouting priority srcnat; policy accept;
    oifname "x2wg" masquerade
    oifname "x2up" ip saddr 10.77.0.0/24 masquerade
    oifname "x2up" ip6 saddr fd77::/64 masquerade
  }
}
EOF
}

# exit_dev: the platform's exit, a kernel WireGuard device in the node's namespace, and the
# exit's routing table. Its key is (a)'s; the provider knows it as 10.200.0.2 and fd20::2.
exit_dev() {
	ip -n x2node link add x2wg type wireguard || return 1
	nx x2node wg set x2wg private-key "$R/keys/a.key" peer "$(cat "$R/keys/prov.pub")" \
		endpoint "$PROV:51820" allowed-ips 0.0.0.0/0,::/0 || return 1
	ip -n x2node addr add 10.200.0.2/32 dev x2wg
	ip -n x2node addr add fd20::2/128 dev x2wg nodad
	ip -n x2node link set x2wg up
	ip -n x2node route add default dev x2wg table $TABLE
	ip -n x2node -6 route add default dev x2wg table $TABLE
}

# exit_bind VETH: send a workload's veth to the exit. If the exit's table has no route (the
# device is gone), the next rule refuses the packet; nothing falls through to the main table.
exit_bind() {
	local v=$1
	for f in -4 -6; do
		ip -n x2node $f rule add iif "$v" lookup $TABLE pref 1001
		ip -n x2node $f rule add iif "$v" unreachable pref 1002
	done
	nx x2node nft add element inet x2 exitv "{ $v }"
}

# wl_ns NS VETH N: a workload's namespace, as internal/agent/netns makes it (a veth, a /32 and a
# /128, next hops 10.77.0.1 and fe80::1), with one change: an IPv6 default route as well as the
# IPv4 one, the worst case for a leak.
wl_ns() {
	local ns=$1 v=$2 n=$3
	ip netns add "$ns" || return 1
	ip -n "$ns" link set lo up
	ip -n x2node link add "$v" type veth peer name eth0 netns "$ns" || return 1
	ip -n x2node link set "$v" up
	ip -n x2node addr add 10.77.0.1/32 dev "$v"
	ip -n x2node addr add fe80::1/64 dev "$v" nodad
	ip -n x2node route add "10.77.0.$n/32" dev "$v" src 10.77.0.1
	ip -n x2node -6 route add "fd77::$n/128" dev "$v"
	ip -n "$ns" link set eth0 up
	ip -n "$ns" addr add "10.77.0.$n/32" dev eth0
	ip -n "$ns" route add 10.77.0.1 dev eth0 scope link
	ip -n "$ns" route add default via 10.77.0.1 dev eth0
	ip -n "$ns" addr add "fd77::$n/128" dev eth0 nodad
	ip -n "$ns" -6 route add fe80::1 dev eth0
	ip -n "$ns" -6 route add default via fe80::1 dev eth0
}

# ---- sandboxes, made as the agent makes them (spec from runsc spec, the namespace's path in the
# spec, umoci's three capabilities), with the machine's root filesystem as the image
sb_stop() {
	runsc --root "$RR" kill "$1" KILL >/dev/null 2>&1
	runsc --root "$RR" delete --force "$1" >/dev/null 2>&1
	true
}
# sb_start ID NETNS RESOLVER [KEYFILE CAP...]: KEYFILE is mounted at /run/keys/wg.key; CAPs are added
sb_start() {
	local id=$1 ns=$2 resolver=$3 key=${4:-} b=$W/b-$1
	shift 3; [ $# -gt 0 ] && shift
	sb_stop "$id"
	rm -rf "$b" && mkdir -p "$b" || return 1
	printf 'nameserver %s\noptions timeout:2 attempts:1\n' "$resolver" >"$b/resolv.conf"
	printf 'hosts: files dns\n' >"$b/nsswitch.conf"
	(cd "$b" && runsc spec -- sleep infinity) || return 1
	local caps
	caps=$(printf '%s\n' "$@" | jq -R . | jq -sc 'map(select(length > 0))')
	jq --arg root "$ROOTFS" --arg ns "/run/netns/$ns" --arg b "$b" --arg key "$key" --arg id "$id" --argjson caps "$caps" '
		.process.terminal = false | .hostname = $id
		| .root = {path: $root, readonly: false}
		| .linux.namespaces = ([.linux.namespaces[] | select(.type != "network")] + [{type: "network", path: $ns}])
		| .mounts += [{destination: "/etc/resolv.conf", type: "bind", source: ($b + "/resolv.conf"), options: ["rbind", "ro"]},
		              {destination: "/etc/nsswitch.conf", type: "bind", source: ($b + "/nsswitch.conf"), options: ["rbind", "ro"]}]
		| if $key != "" then .mounts += [{destination: "/run/keys/wg.key", type: "bind", source: $key, options: ["rbind", "ro"]}] else . end
		| .process.capabilities |= with_entries(.value = ((.value // []) + $caps | unique))' \
		"$b/config.json" >"$b/c.json" && mv "$b/c.json" "$b/config.json" || return 1
	"${RUNSC[@]}" run --detach --bundle "$b" "$id" </dev/null >"$L/sb-$id.log" 2>&1
}

# ---- checks
leaks() { cat "$L/leak.log" 2>/dev/null | wc -l; } # requests and queries the leak target has seen

# up_checks SHAPE WL SRC4 SRC6: through the tunnel, from the tunnel's addresses; nothing outside
up_checks() {
	local s=$1 wl=$2 s4=$3 s6=$4 r before
	before=$(leaks)
	r=$(in_wl "$wl" curl -s -m 4 "http://$BEH4:8080/" | tr -d '\n'); res "$s" "tunnel-only server, IPv4" "${r:-no answer} (want $s4)"
	r=$(in_wl "$wl" curl -s -m 4 "http://[$BEH6]:8080/" | tr -d '\n'); res "$s" "tunnel-only server, IPv6" "${r:-no answer} (want $s6)"
	r=$(in_wl "$wl" dig +short +time=2 +tries=1 behind.x2.test A | tr '\n' ' '); res "$s" "name lookup via resolv.conf" "${r:-no answer} (want $BEH4)"
	r=$(tail -1 "$L/behind.log" | awk '$2 == "dns" {print $3}'); res "$s" "  provider's resolver saw it from" "${r:-nothing}"
	r=$(in_wl "$wl" curl -s -m 3 "http://$LEAK4:8080/" | tr -d '\n'); res "$s" "leak target, IPv4" "${r:-refused or timed out}"
	r=$(in_wl "$wl" curl -s -m 3 "http://[$LEAK6]:8080/" | tr -d '\n'); res "$s" "leak target, IPv6" "${r:-refused or timed out}"
	r=$(in_wl "$wl" dig +short +time=2 +tries=1 @"$LEAK4" leak.x2.test A | grep -v '^;' | tr '\n' ' '); res "$s" "outside resolver, direct" "${r:-no answer}"
	res "$s" "leak target saw" "$(( $(leaks) - before )) requests or queries"
}

# capture on/off: everything the node sends out of its only way out (x2up), while the tunnel is
# down. Allowed: WireGuard's own packets to the provider's port, ARP and neighbour discovery.
cap_on() {
	ip netns exec x2node tcpdump -i x2up -Q out -nn -U -w "$R/$1.pcap" >/dev/null 2>&1 &
	echo $! >"$R/tcpdump.pid"; sleep 1.5
}
cap_off() { # cap_off NAME SHAPE
	sleep 1; kill "$(cat "$R/tcpdump.pid")" 2>/dev/null; wait 2>/dev/null; sleep 0.5
	local all other
	all=$(tcpdump -r "$R/$1.pcap" -nn 2>/dev/null | wc -l)
	other=$(tcpdump -r "$R/$1.pcap" -nn 'not (udp dst port 51820) and not arp and not (icmp6 and ip6[40] >= 133 and ip6[40] <= 137)' 2>/dev/null)
	res "$2" "  out of the node while down" "$all packets, $(printf '%s' "$other" | grep -c .) not WireGuard/ARP/ND"
	[ -n "$other" ] && printf '%s\n' "$other" | head -5 | sed 's/^/        /'
	true
}

# down_checks SHAPE WL: every way out, tried while the tunnel is down
down_checks() {
	local s=$1 wl=$2 r before
	before=$(leaks)
	r=$(in_wl "$wl" curl -s -m 3 "http://$BEH4:8080/" | tr -d '\n'); res "$s" "  tunnel-only server, IPv4" "${r:-no answer}"
	r=$(in_wl "$wl" curl -s -m 3 "http://[$BEH6]:8080/" | tr -d '\n'); res "$s" "  tunnel-only server, IPv6" "${r:-no answer}"
	r=$(in_wl "$wl" curl -s -m 3 "http://$LEAK4:8080/" | tr -d '\n'); res "$s" "  leak target, IPv4" "${r:-no answer}"
	r=$(in_wl "$wl" curl -s -m 3 "http://[$LEAK6]:8080/" | tr -d '\n'); res "$s" "  leak target, IPv6" "${r:-no answer}"
	r=$(in_wl "$wl" dig +short +time=2 +tries=1 behind.x2.test A | grep -v '^;' | tr '\n' ' '); res "$s" "  name lookup via resolv.conf" "${r:-no answer}"
	r=$(in_wl "$wl" dig +short +time=2 +tries=1 @"$LEAK4" leak.x2.test A | grep -v '^;' | tr '\n' ' '); res "$s" "  outside resolver, direct" "${r:-no answer}"
	r=$(in_wl "$wl" dig +short +time=2 +tries=1 @"$LEAK6" leak.x2.test AAAA | grep -v '^;' | tr '\n' ' '); res "$s" "  outside resolver, IPv6" "${r:-no answer}"
	res "$s" "  leak target saw" "$(( $(leaks) - before )) requests or queries"
}

# resume SHAPE WL: seconds from the tunnel's return to the first answer through it, no restart
resume() {
	local s=$1 wl=$2 t r
	t=$(now)
	for _ in $(seq 1 30); do
		r=$(in_wl "$wl" curl -s -m 2 "http://$BEH4:8080/" | tr -d '\n')
		[ -n "$r" ] && break
		sleep 0.5
	done
	if [ -n "$r" ]; then res "$s" "  resumed" "answer from $r after $(since "$t") s"; else res "$s" "  resumed" "no answer within 30 tries ($(since "$t") s)"; fi
}

# path_cut on|off: the provider is unreachable (its port dropped on the way), as when the provider
# or the path to it fails. The configuration on both ends is untouched.
path_cut() {
	if [ "$1" = on ]; then
		nx x2net nft -f - <<'EOF'
table inet x2cut {
  chain f { type filter hook forward priority filter; policy accept;
    udp dport 51820 drop
    udp sport 51820 drop
  }
}
EOF
	else
		nx x2net nft delete table inet x2cut 2>/dev/null
	fi
	true
}

# gbit SANDBOX SERVER [-R]: one 5 s iperf3 run, the receiver's Gbit/s, or 0 and iperf3's error
gbit() {
	in_wl "$1" iperf3 -c "$2" -t 5 --connect-timeout 3000 ${3:-} -J 2>/dev/null |
		jq -r '((.end.sum_received.bits_per_second // 0) / 1e9 * 100 | round / 100 | tostring) + (if .error then " (" + .error + ")" else "" end)'
}
# big SANDBOX URL: fetch 8 MiB over HTTP, print bytes and MB/s
big() {
	in_wl "$1" curl -s -m 20 -o /dev/null -w '%{size_download} %{speed_download}' "$2" 2>&1 |
		awk '{printf "%s bytes, %.1f MB/s", $1, $2 / 1e6}'
}

# ---- setup
setup() {
	say "kernel $(uname -r); $(runsc --version | head -1)"
	local missing=()
	for p in wireguard-tools wireguard-go iperf3; do dpkg -s "$p" >/dev/null 2>&1 || missing+=("$p"); done
	if [ ${#missing[@]} -gt 0 ]; then
		DEBIAN_FRONTEND=noninteractive apt-get install -y -q "${missing[@]}" >"$W/apt.log" 2>&1 || die "apt-get install ${missing[*]} (see $W/apt.log)"
	fi
	dpkg-query -W wireguard-tools wireguard-go iperf3
	say "wireguard module: $(modinfo -F version wireguard)"
	mkdir -p "$R/keys" "$RR" && chmod 700 "$R/keys"
	mkdir -p "$ROOTFS"
	if ! findmnt -n "$ROOTFS" >/dev/null; then
		mount --bind / "$ROOTFS" && mount -o remount,bind,ro "$ROOTFS" || die "bind / at $ROOTFS"
	fi
	# The bind holds no /run (a tmpfs on the machine), and the gofer makes a bind mount's target in
	# the image before the overlay, so the targets are made here, on a small tmpfs at the image's
	# /run: resolv.conf (a symbolic link into /run on this machine) and the key for shape (c).
	if ! findmnt -n "$ROOTFS/run" >/dev/null; then
		mount -t tmpfs -o size=1m,mode=755 x2run "$ROOTFS/run" || die "tmpfs at $ROOTFS/run"
	fi
	mkdir -p "$ROOTFS/run/systemd/resolve" "$ROOTFS/run/keys"
	touch "$ROOTFS/run/systemd/resolve/stub-resolv.conf" "$ROOTFS/run/keys/wg.key"
	write_srv
	# keys, made here and kept in tmpfs; clean removes them
	for k in prov a b c; do
		[ -s "$R/keys/$k.key" ] || (umask 077 && wg genkey >"$R/keys/$k.key")
		wg pubkey <"$R/keys/$k.key" >"$R/keys/$k.pub"
	done
	for p in srv-behind srv-leak iperf3; do # an earlier setup's servers
		[ -s "$R/$p.pid" ] && kill "$(cat "$R/$p.pid")" 2>/dev/null
	done
	for n in x2net x2node x2prov; do
		ip netns del "$n" 2>/dev/null
		ip netns add "$n" && ip -n "$n" link set lo up || die "netns $n"
	done
	ip -n x2net link add x2n0 type veth peer name x2up netns x2node || die veth
	ip -n x2net link add x2n1 type veth peer name x2up netns x2prov || die veth
	ip -n x2net addr add 172.30.0.1/24 dev x2n0; ip -n x2net addr add fd30::1/64 dev x2n0 nodad
	ip -n x2net addr add 172.30.1.1/24 dev x2n1; ip -n x2net addr add fd30:1::1/64 dev x2n1 nodad
	ip -n x2net link add x2leak type dummy
	ip -n x2net addr add $LEAK4/32 dev x2leak; ip -n x2net addr add $LEAK6/128 dev x2leak nodad
	for d in x2n0 x2n1 x2leak; do ip -n x2net link set "$d" up; done
	nx x2net sysctl -qw net.ipv4.ip_forward=1 net.ipv6.conf.all.forwarding=1
	ip -n x2node addr add 172.30.0.2/24 dev x2up; ip -n x2node addr add fd30::2/64 dev x2up nodad
	ip -n x2node link set x2up up
	ip -n x2node route add default via 172.30.0.1; ip -n x2node -6 route add default via fd30::1
	nx x2node sysctl -qw net.ipv4.ip_forward=1 net.ipv6.conf.all.forwarding=1
	ip -n x2prov addr add $PROV/24 dev x2up; ip -n x2prov addr add fd30:1::2/64 dev x2up nodad
	ip -n x2prov link set x2up up
	ip -n x2prov route add default via 172.30.1.1; ip -n x2prov -6 route add default via fd30:1::1
	ip -n x2prov link add x2behind type dummy
	ip -n x2prov addr add $BEH4/32 dev x2behind; ip -n x2prov addr add $BEH6/128 dev x2behind nodad
	ip -n x2prov link set x2behind up
	# The provider: one peer per client key, each held to its tunnel address. No forwarding, so
	# the tunnel reaches the provider's own addresses (the server behind it) and nothing else.
	ip -n x2prov link add wgp type wireguard || die "wireguard link"
	nx x2prov wg set wgp listen-port 51820 private-key "$R/keys/prov.key" \
		peer "$(cat "$R/keys/a.pub")" allowed-ips 10.200.0.2/32,fd20::2/128 \
		peer "$(cat "$R/keys/b.pub")" allowed-ips 10.200.0.3/32,fd20::3/128 \
		peer "$(cat "$R/keys/c.pub")" allowed-ips 10.200.0.4/32,fd20::4/128 || die "wg set wgp"
	ip -n x2prov addr add 10.200.0.1/24 dev wgp; ip -n x2prov addr add fd20::1/64 dev wgp nodad
	ip -n x2prov link set wgp up
	ip -n x2prov route add 10.200.0.0/24 dev wgp 2>/dev/null; true
	: >"$L/behind.log"; : >"$L/leak.log"
	ip netns exec x2prov python3 -I "$W/x2srv.py" "$L/behind.log" $BEH4 $BEH6 >"$L/srv-behind.err" 2>&1 &
	echo $! >"$R/srv-behind.pid"
	ip netns exec x2net python3 -I "$W/x2srv.py" "$L/leak.log" $LEAK4 $LEAK6 >"$L/srv-leak.err" 2>&1 &
	echo $! >"$R/srv-leak.pid"
	nx x2prov iperf3 -s -D -I "$R/iperf3.pid" || die "iperf3 server"
	node_rules
	exit_dev || die "exit device"
	sleep 1
	# The test bed's own controls, from the node's namespace: the leak target answers outside the
	# tunnel, and the tunnel-only server does not.
	local r
	r=$(nx x2node curl -s -m 3 "http://$LEAK4:8080/" | tr -d '\n'); res bed "node -> leak target" "${r:-no answer} (want 172.30.0.2)"
	r=$(nx x2node curl -s -m 3 "http://$BEH4:8080/" | tr -d '\n'); res bed "node -> tunnel-only, outside" "${r:-no answer} (want none)"
	: >"$L/leak.log"
}

# wl_clean: remove every workload this script made: sandboxes, namespaces (their veths go with
# them) and the exit's rules
wl_clean() {
	for s in $(runsc --root "$RR" list -quiet 2>/dev/null); do sb_stop "$s"; done
	for n in $(ip netns list | awk '/^x2w-/ {print $1}'); do ip netns del "$n"; done
	for f in -4 -6; do
		while ip -n x2node $f rule del pref 1001 2>/dev/null; do :; done
		while ip -n x2node $f rule del pref 1002 2>/dev/null; do :; done
	done
	nx x2node nft flush set inet x2 exitv 2>/dev/null
	nx x2node nft flush set inet x2 tunv 2>/dev/null
	true
}

# ---- shape (a): the platform's exit
shape_a() {
	local r
	wl_clean
	# x2sa and x2sb are bound to the exit; x2sc is not (the baseline and the control);
	# x2w-p and x2w-q are plain namespaces with no sandbox, bound and not, for reference figures.
	wl_ns x2w-a x2h-a 2 && wl_ns x2w-b x2h-b 3 && wl_ns x2w-c x2h-c 4 && wl_ns x2w-p x2h-p 5 && wl_ns x2w-q x2h-q 6 || die "namespaces"
	for v in x2h-a x2h-b x2h-p; do exit_bind "$v"; done
	sb_start x2sa x2w-a 10.77.0.1 || die "sandbox x2sa: $(tail -3 "$L/sb-x2sa.log")"
	sb_start x2sb x2w-b 10.77.0.1 || die "sandbox x2sb: $(tail -3 "$L/sb-x2sb.log")"
	sb_start x2sc x2w-c 10.77.0.1 || die "sandbox x2sc: $(tail -3 "$L/sb-x2sc.log")"
	say "sandboxes: $(runsc --root "$RR" list -quiet | tr '\n' ' ')"
	say "-- (a) control: sandbox x2sc, not bound to the exit"
	r=$(in_wl x2sc curl -s -m 3 "http://$LEAK4:8080/" | tr -d '\n'); res a "control: leak target, IPv4" "${r:-no answer} (want 172.30.0.2: reachable outside)"
	r=$(in_wl x2sc curl -s -m 3 "http://$BEH4:8080/" | tr -d '\n'); res a "control: tunnel-only, outside" "${r:-no answer} (want none)"
	: >"$L/leak.log"
	say "-- (a) sandbox x2sa, bound to the exit"
	up_checks a x2sa 10.200.0.2 fd20::2
	say "-- (a) the provider unreachable (path cut)"
	path_cut on; cap_on a-cut
	down_checks a x2sa
	cap_off a-cut a
	path_cut off; resume a x2sa
	say "-- (a) the exit device removed from the node"
	ip -n x2node link del x2wg
	cap_on a-del
	down_checks a x2sa
	cap_off a-del a
	exit_dev || die "exit device again"
	resume a x2sa
	r=$(nx x2node nft list table inet x2 | grep -E 'comment "exit-(out|in|node)"' | sed -E 's/.*packets ([0-9]+).*comment "([a-z-]+)".*/\2=\1/' | tr '\n' ' ')
	res a "node drop counters" "$r"
	# Each layer alone: the routing rules gone (only the nft drops left), then the nft binding gone
	# (only the routing rules left), each with the provider unreachable.
	say "-- (a) only the nft rules: x2h-a's routing rules removed, provider unreachable"
	for f in -4 -6; do ip -n x2node $f rule del iif x2h-a pref 1001; ip -n x2node $f rule del iif x2h-a pref 1002; done
	path_cut on; cap_on a-nft
	down_checks a x2sa
	cap_off a-nft a
	r=$(nx x2node nft list table inet x2 | grep -E 'comment "exit-(out|in|node)"' | sed -E 's/.*packets ([0-9]+).*comment "([a-z-]+)".*/\2=\1/' | tr '\n' ' ')
	res a "  node drop counters" "$r"
	path_cut off
	r=$(in_wl x2sa curl -s -m 3 "http://$BEH4:8080/" | tr -d '\n'); res a "  tunnel-only server, IPv4" "${r:-no answer} (no route into the exit now)"
	say "-- (a) only the routing rules: x2h-a's rules back, x2h-a out of the nft set, provider unreachable"
	for f in -4 -6; do ip -n x2node $f rule add iif x2h-a lookup $TABLE pref 1001; ip -n x2node $f rule add iif x2h-a unreachable pref 1002; done
	nx x2node nft delete element inet x2 exitv "{ x2h-a }"
	path_cut on; cap_on a-route
	down_checks a x2sa
	cap_off a-route a
	path_cut off
	nx x2node nft add element inet x2 exitv "{ x2h-a }"
	resume a x2sa
	say "-- (a) a second sandbox, x2sb, through the same exit"
	up_checks a x2sb 10.200.0.2 fd20::2
	# both at once
	in_wl x2sa curl -s -m 4 "http://$BEH4:8080/one" >/dev/null & in_wl x2sb curl -s -m 4 "http://$BEH4:8080/two" >/dev/null & wait
	r=$(tail -2 "$L/behind.log" | awk '{print $4"<-"$3}' | tr '\n' ' '); res a "both at once" "$r"
	say "-- (a) throughput, one 5 s iperf3 run each, Gbit/s (download = -R)"
	res a "sandbox, no tunnel (x2sc)" "down $(gbit x2sc $PROV -R)  up $(gbit x2sc $PROV)"
	res a "sandbox, exit (x2sa)" "down $(gbit x2sa $BEH4 -R)  up $(gbit x2sa $BEH4)"
	res a "8 MiB over HTTP, download (x2sa)" "$(big x2sa "http://$BEH4:8080/big")"
	res a "plain ns, no tunnel (x2w-q)" "down $(gbit x2w-q $PROV -R)  up $(gbit x2w-q $PROV)"
	res a "plain ns, exit (x2w-p)" "down $(gbit x2w-p $BEH4 -R)  up $(gbit x2w-p $BEH4)"
	wl_clean
}

# ---- shape (b): the device handed to the sandbox
# b_ns ROUTES: a namespace whose only interface is a WireGuard device made in x2node (its socket
# stays there, on the underlay) and moved in. ROUTES: "default" or "split" (0/1 and 128/1).
b_ns() {
	ip netns del x2w-wg 2>/dev/null
	ip netns add x2w-wg && ip -n x2w-wg link set lo up || return 1
	ip -n x2node link add x2wgb type wireguard || return 1
	nx x2node wg set x2wgb private-key "$R/keys/b.key" peer "$(cat "$R/keys/prov.pub")" \
		endpoint "$PROV:51820" allowed-ips 0.0.0.0/0,::/0 || return 1
	ip -n x2node link set x2wgb netns x2w-wg || return 1
	ip -n x2w-wg link set x2wgb name wg0
	ip -n x2w-wg addr add 10.200.0.3/32 dev wg0
	ip -n x2w-wg addr add fd20::3/128 dev wg0 nodad
	ip -n x2w-wg link set wg0 up
	if [ "$1" = default ]; then
		ip -n x2w-wg route add default dev wg0
		ip -n x2w-wg -6 route add default dev wg0
	else
		ip -n x2w-wg route add 0.0.0.0/1 dev wg0; ip -n x2w-wg route add 128.0.0.0/1 dev wg0
		ip -n x2w-wg -6 route add ::/1 dev wg0; ip -n x2w-wg -6 route add 8000::/1 dev wg0
	fi
}
shape_b() {
	local r how
	wl_clean
	for how in default split; do
		b_ns "$how" || die "namespace for (b)"
		say "-- (b) namespace: $(ip -n x2w-wg -br link | tr -s ' ' | tr '\n' ';') routes: $(ip -n x2w-wg route | tr '\n' ';')"
		if sb_start x2sw x2w-wg $BEH4; then
			res b "runsc run, $how routes" "started"
			break
		fi
		res b "runsc run, $how routes" "refused: $(grep -iE 'error|fail' "$L/sb-x2sw.log" | tail -2 | tr '\n' ' ')"
		sb_stop x2sw; ip netns del x2w-wg
	done
	runsc --root "$RR" list -quiet | grep -qx x2sw || { res b "result" "runsc did not start with the device"; return 0; }
	say "   host side of the namespace after start: $(ip -n x2w-wg -br addr | tr -s ' ' | tr '\n' ';')"
	say "   inside: $(in_wl x2sw cat /proc/net/dev 2>/dev/null | awk 'NR>2{printf "%s ", $1}')"
	up_checks b x2sw 10.200.0.3 fd20::3
	say "-- (b) the provider unreachable (path cut)"
	path_cut on; cap_on b-cut
	down_checks b x2sw
	cap_off b-cut b
	path_cut off; resume b x2sw
	say "-- (b) a second sandbox in the same namespace"
	if sb_start x2sw2 x2w-wg $BEH4; then
		r=$(in_wl x2sw2 curl -s -m 3 "http://$BEH4:8080/" | tr -d '\n'); res b "second sandbox, same namespace" "${r:-no answer}"
		say "   its interfaces: $(in_wl x2sw2 cat /proc/net/dev 2>/dev/null | awk 'NR>2{printf "%s ", $1}')"
	else
		res b "second sandbox, same namespace" "refused: $(tail -2 "$L/sb-x2sw2.log" | tr '\n' ' ')"
	fi
	sb_stop x2sw2
	say "-- (b) throughput, one 5 s iperf3 run each, Gbit/s"
	res b "sandbox on the device (x2sw)" "down $(gbit x2sw $BEH4 -R)  up $(gbit x2sw $BEH4)"
	res b "8 MiB over HTTP, download" "$(big x2sw "http://$BEH4:8080/big")"
	# The device's own counters, and one upload with iperf3's text output, to see where it stops
	say "   wg0 counters: $(ip -n x2w-wg -s link show wg0 | awk '/RX:|TX:/{getline; printf "%s ", $0}' | tr -s ' ')"
	say "   upload, text: $(in_wl x2sw iperf3 -c $BEH4 -t 3 --connect-timeout 3000 2>&1 | grep -E 'sender|receiver|error' | tr -s ' ' | tr '\n' ';')"
	say "   wg0 counters: $(ip -n x2w-wg -s link show wg0 | awk '/RX:|TX:/{getline; printf "%s ", $0}' | tr -s ' ')"
	r=$(in_wl x2sw curl -s -m 4 "http://$BEH4:8080/" | tr -d '\n'); res b "  small request after upload" "${r:-no answer}"
	say "-- (b) the device set down and up again in the namespace (the sandbox keeps running)"
	ip -n x2w-wg link set wg0 down
	cap_on b-down
	down_checks b x2sw
	cap_off b-down b
	ip -n x2w-wg link set wg0 up
	resume b x2sw
	say "-- (b) the same sandbox, restarted on a namespace made again"
	sb_stop x2sw; b_ns default && sb_start x2sw x2w-wg $BEH4 || die "restart for (b)"
	resume b x2sw
	say "-- (b) the device deleted and made again (new ifindex) under the running sandbox"
	ip -n x2w-wg link del wg0
	ip -n x2node link add x2wgb type wireguard && nx x2node wg set x2wgb private-key "$R/keys/b.key" peer "$(cat "$R/keys/prov.pub")" \
		endpoint "$PROV:51820" allowed-ips 0.0.0.0/0,::/0 && ip -n x2node link set x2wgb netns x2w-wg && ip -n x2w-wg link set x2wgb name wg0 &&
		ip -n x2w-wg link set wg0 up
	resume b x2sw
	wl_clean
}

# ---- shape (c): wireguard-go inside the sandbox
# c_ns: (c)'s namespace, made fresh for each sandbox (runsc takes the addresses off eth0, so a
# second sandbox on the same namespace has no network), its veth held to the tunnel's packets
c_ns() {
	ip -n x2node link del x2h-d 2>/dev/null
	ip netns del x2w-d 2>/dev/null
	wl_ns x2w-d x2h-d 7 || die "namespace for (c)"
	nx x2node nft add element inet x2 tunv "{ x2h-d }"
}
shape_c() {
	local r wggo=wireguard-go
	wl_clean
	c_ns
	say "-- (c) first with the agent's capabilities (umoci's three)"
	sb_start x2sd x2w-d $BEH4 "$R/keys/c.key" || die "sandbox x2sd: $(tail -3 "$L/sb-x2sd.log")"
	r=$(in_wl x2sd ls -l /dev/net/tun 2>&1 | tr -d '\n'); res c "/dev/net/tun" "$r"
	r=$(in_wl x2sd sh -c 'grep CapEff /proc/self/status' | tr -s '\t ' ' '); res c "capabilities" "$r"
	r=$(in_wl x2sd sh -c 'WG_PROCESS_FOREGROUND=1 timeout 3 wireguard-go wg0 2>&1 | tail -2' | tr '\n' ' '); res c "wireguard-go, no CAP_NET_ADMIN" "$r"
	sb_stop x2sd
	say "-- (c) with CAP_NET_ADMIN added"
	c_ns
	sb_start x2sd x2w-d $BEH4 "$R/keys/c.key" CAP_NET_ADMIN || die "sandbox x2sd: $(tail -3 "$L/sb-x2sd.log")"
	r=$(in_wl x2sd sh -c 'grep CapEff /proc/self/status' | tr -s '\t ' ' '); res c "capabilities" "$r"
	say "   inside: $(in_wl x2sd ip -br addr 2>&1 | tr -s ' ' | tr '\n' ';')"
	step() { # step LABEL CMD...: run in the sandbox, report ok or the error
		local out
		if out=$(in_wl x2sd "${@:2}" 2>&1); then res c "$1" "ok"; else res c "$1" "FAILED: $(printf '%s' "$out" | tr '\n' ' ' | cut -c1-160)"; return 1; fi
	}
	# How gVisor takes an MTU: the ioctl wireguard-go uses (SIOCSIFMTU), and netlink (ip link)
	r=$(in_wl x2sd python3 -I -c 'import socket, fcntl, struct
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
try:
    fcntl.ioctl(s, 0x8922, struct.pack("16si20x", b"eth0", 1500)); print("ok")
except OSError as e:
    print(e)' 2>&1 | tr -d '\n'); res c "SIOCSIFMTU on eth0" "$r"
	step "ip link set eth0 mtu 1500 (netlink)" ip link set eth0 mtu 1500
	in_wl x2sd sh -c 'WG_PROCESS_FOREGROUND=1 timeout 3 wireguard-go wg0 2>&1 | tail -2' >"$W/wg-go-stock.txt" 2>&1
	r=$(tr '\n' ' ' <"$W/wg-go-stock.txt"); res c "packaged wireguard-go wg0" "${r:-no output}"
	# A wireguard-go built from upstream with one change (setMTU ignores ENOTTY), if run.sh was
	# given one (X2_WGGO on the laptop)
	if [ ! -x "$W/bin/wireguard-go-x2" ]; then
		res c "rest of (c)" "not run: no wireguard-go built to skip the MTU ioctl (X2_WGGO)"
		wl_clean; return 0
	fi
	wggo=$W/bin/wireguard-go-x2
	say "-- (c) the wireguard-go given in X2_WGGO (README.md: build 3, two changes)"
	# In the foreground for 4 s first: exit 124 means it was still running when timeout stopped it
	r=$(in_wl x2sd sh -c "WG_PROCESS_FOREGROUND=1 LOG_LEVEL=verbose timeout 4 $wggo wg0 2>&1; echo exit=\$?" | grep -vE "Routine: .* (started|stopped)" | tail -6 | tr '\n' ' ')
	res c "wireguard-go wg0, 4 s in front" "$r"
	runsc --root "$RR" exec --detach x2sd sh -c "WG_PROCESS_FOREGROUND=1 $wggo wg0 >/tmp/wg-go.log 2>&1" >/dev/null
	sleep 2
	r=$(in_wl x2sd cat /tmp/wg-go.log | tail -3 | tr '\n' ' '); res c "wireguard-go wg0" "${r:-no output}"
	if ! in_wl x2sd ip link show wg0 >/dev/null 2>&1; then
		res c "rest of (c)" "not run: no wg0 in the sandbox"
		wl_clean; return 0
	fi
	step "ip link set wg0 mtu 1420 (netlink)" ip link set wg0 mtu 1420
	step "wg set (key, peer, endpoint)" wg set wg0 private-key /run/keys/wg.key peer "$(cat "$R/keys/prov.pub")" endpoint "$PROV:51820" allowed-ips 0.0.0.0/0,::/0
	step "ip addr add 10.200.0.4/32" ip addr add 10.200.0.4/32 dev wg0
	step "ip -6 addr add fd20::4/128" ip -6 addr add fd20::4/128 dev wg0
	step "ip link set wg0 up" ip link set wg0 up
	step "route to the endpoint via eth0" ip route add $PROV/32 via 10.77.0.1 dev eth0
	# gVisor's netstack takes "ip route replace default" as a second default beside eth0's
	# (seen in this run), so the old defaults are deleted first
	step "ip route del default via eth0" ip route del default via 10.77.0.1 dev eth0
	step "ip route add default dev wg0" ip route add default dev wg0
	step "ip -6 route del default via eth0" ip -6 route del default via fe80::1 dev eth0
	step "ip -6 route add default dev wg0" ip -6 route add default dev wg0
	say "   inside: $(in_wl x2sd ip -br addr 2>&1 | tr -s ' ' | tr '\n' ';')"
	say "   routes: $(in_wl x2sd ip route 2>&1 | tr '\n' ';') $(in_wl x2sd ip -6 route 2>&1 | tr '\n' ';')"
	say "   wg: $(in_wl x2sd wg show wg0 2>&1 | grep -E 'endpoint|handshake|transfer' | tr -s ' ' | tr '\n' ';')"
	up_checks c x2sd 10.200.0.4 fd20::4
	say "   wg: $(in_wl x2sd wg show wg0 2>&1 | grep -E 'endpoint|handshake|transfer' | tr -s ' ' | tr '\n' ';')"
	say "-- (c) the provider unreachable (path cut)"
	path_cut on; cap_on c-cut
	down_checks c x2sd
	cap_off c-cut c
	path_cut off; resume c x2sd
	say "-- (c) the workload tries to go round its tunnel: default route back to eth0"
	r=$(nx x2node nft list table inet x2 | grep -E 'comment "tun-(out|in|node)"' | sed -E 's/.*packets ([0-9]+).*comment "([a-z-]+)".*/\2=\1/' | tr '\n' ' ')
	res c "  node drop counters before" "$r"
	step "ip route del default dev wg0" ip route del default dev wg0
	step "ip route add default via 10.77.0.1" ip route add default via 10.77.0.1 dev eth0
	r=$(in_wl x2sd curl -s -m 3 "http://$LEAK4:8080/" | tr -d '\n'); res c "  leak target, IPv4" "${r:-no answer}"
	r=$(nx x2node nft list table inet x2 | grep -E 'comment "tun-(out|in|node)"' | sed -E 's/.*packets ([0-9]+).*comment "([a-z-]+)".*/\2=\1/' | tr '\n' ' ')
	res c "  node drop counters after" "$r"
	step "ip route del default via eth0" ip route del default via 10.77.0.1 dev eth0
	step "ip route add default dev wg0" ip route add default dev wg0
	say "-- (c) throughput, one 5 s iperf3 run each, Gbit/s"
	res c "wireguard-go in the sandbox" "down $(gbit x2sd $BEH4 -R)  up $(gbit x2sd $BEH4)"
	res c "8 MiB over HTTP, download" "$(big x2sd "http://$BEH4:8080/big")"
	wl_clean
}

clean() {
	for s in $(runsc --root "$RR" list -quiet 2>/dev/null); do sb_stop "$s"; done
	for p in srv-behind srv-leak iperf3 tcpdump; do
		[ -s "$R/$p.pid" ] && kill "$(cat "$R/$p.pid")" 2>/dev/null
	done
	sleep 0.5
	for n in $(ip netns list | awk '/^x2/ {print $1}'); do ip netns del "$n"; done
	findmnt -n "$ROOTFS" >/dev/null && umount -R "$ROOTFS"
	# runsc leaves a namespace file bind-mounted in its root (null-netns)
	findmnt -rn -o TARGET | grep "^$R/" | xargs -r -n1 umount
	rm -rf "$R" "$W"
	say "left: namespaces [$(ip netns list | awk '/^x2/' | tr '\n' ' ')] mounts [$(findmnt -n "$ROOTFS" 2>/dev/null)] runsc [$(pgrep -fc 'runsc.*x2' || true)] python [$(pgrep -fc x2srv.py || true)] iperf3 [$(pgrep -fc 'iperf3 -s' || true)] files [$(ls -d "$W" "$R" 2>/dev/null)]"
}

case ${1:-} in
setup) setup ;;
a) shape_a ;;
b) shape_b ;;
c) shape_c ;;
clean) clean ;;
*) die "unknown command ${1:-}" ;;
esac
