#!/usr/bin/env bash
# x4: can a workload in a gVisor sandbox have a second network interface on another network, with
# a fixed address and hardware address, and with multicast (mDNS, SSDP) and broadcast arriving on
# it and leaving from it, while its first interface goes on working and nothing crosses between
# the two? The shapes, in the order the brief asks:
#   (a) two veths in the workload's namespace before runsc starts: eth0 as the agent makes it
#       (the default route), eth1 on a bridge that stands for the devices' network;
#   (b) eth1 a macvlan on a VLAN sub-interface of a veth that stands for the node's NIC, the
#       shape a real VLAN takes; then the same with an ipvlan;
#   (c) --network=host inside the namespace: only if (a) and (b) fail, so not built here.
#
# Everything is on one machine, in network namespaces and devices whose names start x4. x4node
# stands in for the node's root namespace; x4dev is a device on the devices' network (the peer).
# Test addresses only; nothing is routed to the machine's own network.
#
#   cluster side                      x4node                             devices' network
#   x4wN: eth0 10.79.0.(N+1)/32 ── x4hN 10.79.0.1, fe80::1, fd79::1
#         fd79::(N+1)/128               (an echo server on :7777)
#         eth1 172.29.77.(49+N)/24 ─ (a) x4bN ─ bridge x4br ─ x4d0 ──── x4dev: eth0 172.29.77.10/24
#         fd29:77::(49+N)/64         (b) macvlan x4mN on x4up.77 ─ x4up ─ x4dev: eth0, eth0.77
#         fe80::(49+N), MAC 02:00:00:77:00:(49+N)                         fd29:77::10, fe80::10
#
# Run on the laptop. The machine is MICROVM_SSH from experiments/local.env (X4_ENV names another
# file); the script copies itself there and runs as root with sudo.
#
#   run.sh setup   build x4mc and copy it, x4zc.py and python-zeroconf there; the image bind
#   run.sh a       shape (a)
#   run.sh b       shape (b): macvlan, then ipvlan
#   run.sh clean   remove everything setup and the shapes made; unload the modules they loaded
#   run.sh all     setup, a, b, clean
#
# X4_RUNSC_EXTRA adds runsc flags.
set -uo pipefail

if [ "${1:-}" != remote ]; then
	here=$(cd "$(dirname "$0")" && pwd)
	if [ -z "${MICROVM_SSH:-}" ]; then
		# shellcheck disable=SC1090
		. "${X4_ENV:-$here/../local.env}"
	fi
	H=${MICROVM_SSH:?MICROVM_SSH is not set: see experiments/local.env}
	cmd=${1:-}
	case $cmd in
	all)
		for c in setup a b clean; do "$0" $c || { "$0" clean; exit 1; }; done
		exit 0 ;;
	setup|a|b|clean) ;;
	*) echo "usage: run.sh setup | a | b | clean | all" >&2; exit 2 ;;
	esac
	ssh -o BatchMode=yes "$H" 'sudo mkdir -p /var/tmp/x4/bin && sudo tee /var/tmp/x4/run.sh >/dev/null' <"$0" || exit 1
	if [ "$cmd" = setup ]; then
		d=$(mktemp -d)
		(cd "$here/x4mc" && CGO_ENABLED=0 GOOS=linux GOARCH=amd64 nice -n 19 go build -p 2 -trimpath -o "$d/x4mc" .) || exit 1
		ssh -o BatchMode=yes "$H" 'sudo tee /var/tmp/x4/bin/x4mc >/dev/null && sudo chmod 755 /var/tmp/x4/bin/x4mc' <"$d/x4mc" || exit 1
		ssh -o BatchMode=yes "$H" 'sudo tee /var/tmp/x4/x4zc.py >/dev/null' <"$here/x4zc.py" || exit 1
		rm -rf "$d"
	fi
	# shellcheck disable=SC2029
	ssh -o BatchMode=yes "$H" "sudo X4_RUNSC_EXTRA='${X4_RUNSC_EXTRA:-}' bash /var/tmp/x4/run.sh remote $*" </dev/null
	exit
fi

# ---- on the machine, as root ----
shift
W=/var/tmp/x4            # work folder: the binary, bundles, the image bind, python-zeroconf, logs
R=/run/x4                # tmpfs: runsc's state, pids, captures
RR=$R/runsc
ROOTFS=$W/rootfs         # a read-only bind of the machine's root filesystem: the sandboxes' image
L=$W/log
BIN=$W/bin/x4mc
PY=$W/py                 # zeroconf and ifaddr, unpacked from their wheels
# The agent's runsc flags are its own --root and --overlay2=root:self,size=...; the rest is runsc's
# default: systrap, --network=sandbox in a namespace of the sandbox's own. The overlay is in memory
# here because the image is a bind of /. No other flag differs.
# shellcheck disable=SC2206
RUNSC=(runsc --root "$RR" --overlay2=root:memory ${X4_RUNSC_EXTRA:-})
NOBODY=65534:65534       # the checks run in the sandbox as this user, with no capability

# Pinned wheels of python-zeroconf (the mDNS library Home Assistant uses) and its one dependency.
ZC_URL=https://files.pythonhosted.org/packages/30/6e/a6ba4a780f855d4c827dba5ae1a9731cca47532fde82cf775be59dd11640/zeroconf-0.154.1-cp312-cp312-manylinux2014_x86_64.manylinux_2_17_x86_64.manylinux_2_28_x86_64.whl
ZC_SHA=ba24a4ea126d683c03fc55289cbd262f5af82ba0643940235ec7950b45b738ae
IFADDR_URL=https://files.pythonhosted.org/packages/9c/1f/19ebc343cc71a7ffa78f17018535adc5cbdd87afb31d7c34874680148b32/ifaddr-0.2.0-py3-none-any.whl
IFADDR_SHA=085e0305cfe6f16ab12d72e2024030f5d52674afad6911bb1eee207177b8a748

PEER4=172.29.77.10 PEER6=fd29:77::10 PEERLL=fe80::10

say() { printf '%s\n' "$*"; }
die() { say "FAIL: $*" >&2; exit 1; }
res() { printf 'RESULT %-3s %-48s %s\n' "$1" "$2" "$3"; } # shape, check, value
mkdir -p "$W/bin" "$L" "$R"

# hp HOST PORT: host:port, with brackets for IPv6
hp() { case $1 in *:*) printf '[%s]:%s' "$1" "$2" ;; *) printf '%s:%s' "$1" "$2" ;; esac; }
in_dev() { ip netns exec x4dev "$@"; }
in_node() { ip netns exec x4node "$@"; }
in_sb() { runsc --root "$RR" exec "$@"; }                        # as root in the sandbox
in_sbu() { runsc --root "$RR" exec --user "$NOBODY" "$@"; }       # as nobody
bg() { "$@" & echo $! >>"$R/pids"; }

# ---- setup
setup() {
	# the modules loaded before the first setup, so clean unloads only what the runs loaded
	[ -s "$W/lsmod-before" ] || lsmod | awk 'NR > 1 {print $1}' | sort >"$W/lsmod-before"
	mkdir -p "$RR" "$ROOTFS" "$PY"
	if ! findmnt -n "$ROOTFS" >/dev/null; then
		mount --bind / "$ROOTFS" && mount -o remount,bind,ro "$ROOTFS" || die "bind / at $ROOTFS"
	fi
	local f
	for u in "$ZC_URL $ZC_SHA" "$IFADDR_URL $IFADDR_SHA"; do
		set -- $u
		f=$W/$(basename "$1")
		[ -s "$f" ] || curl -sfL -o "$f" "$1" || die "download $1"
		echo "$2  $f" | sha256sum -c --quiet || die "sha256 of $f"
		python3 -I -m zipfile -e "$f" "$PY" || die "unpack $f"
	done
	say "kernel $(uname -r); $(runsc --version | head -1); $(ip -V | grep -o 'iproute2-[0-9.]*')"
	say "zeroconf: $(cd "$PY" && python3 -c 'import zeroconf; print(zeroconf.__version__)')"
}

# ---- the node, its echo server and the devices' network
node_up() {
	ip netns add x4node
	ip -n x4node link set lo up
	bg in_node "$BIN" echo -port 7777 -name node >"$L/node-echo.log" 2>&1
}
# dev_addrs IFACE: the peer's addresses on its interface in x4dev, and an echo server
dev_addrs() {
	ip -n x4dev link set lo up
	ip -n x4dev link set "$1" addrgenmode none
	ip -n x4dev link set "$1" up
	ip -n x4dev addr add $PEER4/24 dev "$1"
	ip -n x4dev addr add $PEER6/64 dev "$1" nodad
	ip -n x4dev addr add $PEERLL/64 dev "$1" nodad
	bg in_dev "$BIN" echo -port 7777 -name peer >"$L/dev-echo.log" 2>&1
}
# lan_bridge: (a)'s devices' network, a bridge in x4node with the peer on one port. The bridge has
# no address: the node is not on the devices' network.
lan_bridge() {
	ip -n x4node link add x4br type bridge
	ip -n x4node link set x4br addrgenmode none
	ip -n x4node link set x4br up
	ip netns add x4dev
	ip -n x4node link add x4d0 type veth peer name eth0 netns x4dev
	ip -n x4node link set x4d0 master x4br up
	ip -n x4dev link set eth0 address 02:00:00:77:00:10
	dev_addrs eth0
}
# lan_vlan: (b)'s devices' network: x4up stands for the node's NIC, a trunk; VLAN 77 on it on
# both ends. The peer is the other end of the trunk.
lan_vlan() {
	ip netns add x4dev
	ip -n x4node link add x4up type veth peer name eth0 netns x4dev
	ip -n x4node link set x4up up
	ip -n x4node link add link x4up name x4up.77 type vlan id 77
	ip -n x4node link set x4up.77 addrgenmode none
	ip -n x4node link set x4up.77 up
	ip -n x4dev link set eth0 address 02:00:00:77:00:10
	ip -n x4dev link set eth0 addrgenmode none
	ip -n x4dev link set eth0 up
	ip -n x4dev link add link eth0 name eth0.77 type vlan id 77
	dev_addrs eth0.77
}

# wl_ns N KIND: workload N's namespace. eth0 as internal/agent/netns makes it; eth1 of KIND
# (veth on x4br, macvlan or ipvlan on x4up.77) with a fixed address and hardware address.
wl_ns() {
	local n=$1 kind=$2 ns=x4w$1 a4=10.79.0.$(($1 + 1)) a6=fd79::$(($1 + 1)) h=$((49 + $1))
	ip -n x4node link del x4h"$n" 2>/dev/null
	# a macvlan in the old namespace keeps its hardware address until the namespace is gone
	ip netns del "$ns" 2>/dev/null && sleep 1
	ip netns add "$ns"
	ip -n "$ns" link set lo up
	ip -n x4node link add x4h"$n" type veth peer name eth0 netns "$ns"
	ip -n x4node link set x4h"$n" up
	ip -n "$ns" link set eth0 up
	ip -n "$ns" addr add "$a6"/128 dev eth0 nodad
	ip -n "$ns" -6 route add fe80::1 dev eth0
	ip -n "$ns" -6 route add fd79::/48 via fe80::1 dev eth0
	ip -n "$ns" addr add "$a4"/32 dev eth0
	ip -n "$ns" route add 10.79.0.1 dev eth0 scope link
	ip -n "$ns" route add default via 10.79.0.1 dev eth0
	ip -n x4node addr add fe80::1/64 dev x4h"$n" nodad
	ip -n x4node addr add fd79::1/128 dev x4h"$n" nodad 2>/dev/null
	ip -n x4node -6 route replace "$a6"/128 dev x4h"$n" src fd79::1
	ip -n x4node addr add 10.79.0.1/32 dev x4h"$n" 2>/dev/null
	ip -n x4node route replace "$a4"/32 dev x4h"$n" src 10.79.0.1
	case $kind in
	veth)
		ip -n x4node link del x4b"$n" 2>/dev/null
		ip -n x4node link add x4b"$n" type veth peer name eth1 netns "$ns"
		ip -n x4node link set x4b"$n" master x4br up ;;
	macvlan)
		ip -n x4node link add link x4up.77 name x4m"$n" type macvlan mode bridge || return 1
		ip -n x4node link set x4m"$n" netns "$ns"
		ip -n "$ns" link set x4m"$n" name eth1 ;;
	ipvlan)
		ip -n x4node link add link x4up.77 name x4i"$n" type ipvlan mode l2 || return 1
		ip -n x4node link set x4i"$n" netns "$ns"
		ip -n "$ns" link set x4i"$n" name eth1 ;;
	esac
	ip -n "$ns" link set eth1 address 02:00:00:77:00:$h 2>"$L/mac-$ns.err" || say "  set MAC on $kind eth1: $(cat "$L/mac-$ns.err")"
	ip -n "$ns" link set eth1 addrgenmode none
	ip -n "$ns" link set eth1 up
	ip -n "$ns" addr add 172.29.77.$h/24 dev eth1
	ip -n "$ns" addr add fd29:77::$h/64 dev eth1 nodad
	ip -n "$ns" addr add fe80::$h/64 dev eth1 nodad
}

# ---- sandboxes, made as the agent makes them (spec from runsc spec, the namespace's path in the
# spec, the spec's own three capabilities), with the machine's root filesystem as the image
sb_stop() {
	runsc --root "$RR" kill "$1" KILL >/dev/null 2>&1
	runsc --root "$RR" delete --force "$1" >/dev/null 2>&1
	true
}
sb_start() { # sb_start ID NETNS
	local id=$1 ns=$2 b=$W/b-$1
	sb_stop "$id"
	rm -rf "$b" && mkdir -p "$b" || return 1
	(cd "$b" && runsc spec -- sleep infinity) || return 1
	jq --arg root "$ROOTFS" --arg ns "/run/netns/$ns" --arg id "$id" '
		.process.terminal = false | .hostname = $id
		| .root = {path: $root, readonly: false}
		| .linux.namespaces = ([.linux.namespaces[] | select(.type != "network")] + [{type: "network", path: $ns}])' \
		"$b/config.json" >"$b/c.json" && mv "$b/c.json" "$b/config.json" || return 1
	"${RUNSC[@]}" run --detach --bundle "$b" "$id" </dev/null >"$L/sb-$id.log" 2>&1
}

# ---- captures: count what crosses an interface during a check
cap_on() { # cap_on NETNS IFACE NAME [in|out]: with a direction, only what the interface receives or sends
	ip netns exec "$1" tcpdump -i "$2" ${4:+-Q "$4"} -nn -U -w "$R/$3.pcap" >/dev/null 2>&1 &
	echo $! >"$R/cap.pid"
	sleep 0.5
}
cap_off() {
	sleep 0.3
	kill "$(cat "$R/cap.pid")" 2>/dev/null
	wait "$(cat "$R/cap.pid")" 2>/dev/null
}
cap_count() { # cap_count NAME FILTER
	tcpdump -r "$R/$1.pcap" -nn "$2" 2>/dev/null | wc -l
}
# what, sent by the sandbox out of eth0 (received by the node's end of the veth), would be the
# second network's traffic. ICMPv6 (neighbour discovery, MLD) is not counted.
LEAKF='udp port 5353 or udp port 1900 or udp port 9999 or net 172.29.77.0/24 or net fd29:77::/64 or (dst net 224.0.0.0/4 and not igmp) or dst host 255.255.255.255 or (dst net ff00::/8 and not ip6 protochain 58)'
# what on the devices' network would be the cluster side's traffic
LEAKB='net 10.79.0.0/24 or net fd79::/48'

# ---- the checks on one sandbox's second interface
# shown SHAPE SB NS: what the sandbox has, and what is left on the host side
shown() {
	local s=$1 sb=$2 ns=$3
	in_sb "$sb" ip addr >"$L/$sb-ipaddr.txt" 2>&1
	in_sb "$sb" ip route >"$L/$sb-iproute.txt" 2>&1
	in_sb "$sb" ip -6 route >>"$L/$sb-iproute.txt" 2>&1
	say "  -- inside $sb:"; sed 's/^/     /' "$L/$sb-ipaddr.txt" "$L/$sb-iproute.txt"
	res "$s" "eth1 inside: hardware address" "$(awk '/^[0-9]+: eth1/ {f=1} f && /link\/ether/ {print $2; exit}' "$L/$sb-ipaddr.txt")"
	res "$s" "eth1 inside: addresses" "$(awk '/^[0-9]+: eth1/ {f=1; next} /^[0-9]+:/ {f=0} f && /inet/ {printf "%s ", $2}' "$L/$sb-ipaddr.txt")"
	res "$s" "eth0 inside: addresses" "$(awk '/^[0-9]+: eth0/ {f=1; next} /^[0-9]+:/ {f=0} f && /inet/ {printf "%s ", $2}' "$L/$sb-ipaddr.txt")"
	res "$s" "host side of the namespace: addresses left" "$(ip -n "$ns" -o addr show | awk '$2 != "lo" {printf "%s %s; ", $2, $4}')"
	res "$s" "running as nobody: CapEff" "$(in_sbu "$sb" grep CapEff /proc/self/status | awk '{print $2}')"
}
unicast() { # unicast SHAPE SB PEERIF SBIF H
	local s=$1 sb=$2 pif=$3 sif=$4 h=$5 a
	runsc --root "$RR" exec --detach --user "$NOBODY" "$sb" "$BIN" echo -port 7777 >/dev/null 2>&1
	sleep 0.5
	for a in 172.29.77.$h fd29:77::$h "fe80::$h%$pif"; do
		res "$s" "peer -> sandbox $a" "$(in_dev "$BIN" ask -to "$(hp "$a" 7777)" | cut -c1-90)"
	done
	for a in $PEER4 $PEER6 "$PEERLL%$sif"; do
		res "$s" "sandbox -> peer $a" "$(in_sbu "$sb" "$BIN" ask -to "$(hp "$a" 7777)" | cut -c1-90)"
	done
	res "$s" "peer pings sandbox, IPv4 / IPv6" "$(in_dev ping -c1 -W1 172.29.77.$h >/dev/null && echo ok || echo no) / $(in_dev ping -6 -c1 -W1 fd29:77::$h >/dev/null && echo ok || echo no)"
	res "$s" "hardware address the peer sees" "$(ip -n x4dev neigh show 172.29.77.$h | awk '{print $5}') (v4), $(ip -n x4dev -6 neigh show fd29:77::$h | awk '{print $5}') (v6), $(ip -n x4dev -6 neigh show fe80::$h | awk '{print $5}') (link-local)"
}
# mc_in SHAPE SB LABEL GROUP PORT SBIF PEERIF: the sandbox (as nobody) joins GROUP on SBIF; the
# peer sends three datagrams to it. An empty GROUP means a plain listener and a broadcast address
# in the 8th argument, sent from the peer's own address.
mc_in() {
	local s=$1 sb=$2 label=$3 g=$4 p=$5 sif=$6 pif=$7 dst=${8:-} tag=i$RANDOM pid
	if [ -n "$g" ]; then
		in_sbu "$sb" "$BIN" listen -group "$g" -port "$p" -if "$sif" -for 3s -tag "$tag" >"$L/in.out" 2>&1 &
	else
		in_sbu "$sb" "$BIN" listen -port "$p" -for 3s -tag "$tag" >"$L/in.out" 2>&1 &
	fi
	pid=$!
	sleep 1
	if [ -n "$g" ]; then
		in_dev "$BIN" send -to "$(hp "$g" "$p")" -if "$pif" -n 3 -tag "$tag" >"$L/in-send.out" 2>&1
	else
		in_dev "$BIN" send -to "$(hp "$dst" "$p")" -src $PEER4 -n 3 -tag "$tag" >"$L/in-send.out" 2>&1
	fi
	wait $pid
	res "$s" "$label" "$(grep -c '^RECV' "$L/in.out") of 3 $(grep -h '^ERR' "$L/in.out" "$L/in-send.out" | head -1)"
}
# mc_out SHAPE SB N LABEL GROUP PORT PEERIF SENDFLAGS...: the peer listens (joined on PEERIF when
# GROUP is multicast); the sandbox (as nobody) sends three datagrams; the first interface's host
# side is captured meanwhile.
mc_out() {
	local s=$1 sb=$2 n=$3 label=$4 g=$5 p=$6 pif=$7 tag=o$RANDOM pid
	shift 7
	case $g in
	255.*|*.255) in_dev "$BIN" listen -port "$p" -for 3s -tag "$tag" >"$L/out.out" 2>&1 & ;;
	*) in_dev "$BIN" listen -group "$g" -port "$p" -if "$pif" -for 3s -tag "$tag" >"$L/out.out" 2>&1 & ;;
	esac
	pid=$!
	cap_on x4node x4h"$n" lk in
	in_sbu "$sb" "$BIN" send -to "$(hp "$g" "$p")" -n 3 -tag "$tag" "$@" >"$L/out-send.out" 2>&1
	wait $pid
	cap_off
	res "$s" "$label" "peer got $(grep -c '^RECV' "$L/out.out") of 3; eth0's host side saw $(cap_count lk "$LEAKF"); $(grep -h '^SENT\|^ERR' "$L/out-send.out" | head -1)"
	if [ "$(cap_count lk "$LEAKF")" -gt 0 ]; then
		tcpdump -r "$R/lk.pcap" -nn "$LEAKF" 2>/dev/null | head -3 | sed 's/^/        eth0: /'
	fi
}
discovery() { # discovery SHAPE SB SBIF PEERIF H
	local s=$1 sb=$2 sif=$3 pif=$4 h=$5 pid pid2
	# SSDP: the sandbox searches, the peer is the device
	in_dev "$BIN" ssdp-device -if "$pif" -name peer -for 4s >"$L/ssdp-dev.out" 2>&1 &
	pid=$!
	sleep 0.5
	in_sbu "$sb" "$BIN" ssdp-search -if "$sif" -timeout 2s >"$L/ssdp-search.out" 2>&1
	wait $pid
	res "$s" "SSDP: sandbox searches, peer answers" "$(grep -m1 '^RESPONSE' "$L/ssdp-search.out" | cut -c1-80) [$(grep '^COUNT' "$L/ssdp-search.out")]"
	# SSDP: the sandbox is the device (its NOTIFY at start, then an answer)
	in_dev "$BIN" listen -group 239.255.255.250 -port 1900 -if "$pif" -for 6s >"$L/ssdp-notify.out" 2>&1 &
	pid=$!
	sleep 0.5
	in_sbu "$sb" "$BIN" ssdp-device -if "$sif" -name sb -for 4s >"$L/ssdp-dev2.out" 2>&1 &
	pid2=$!
	sleep 1.5
	in_dev "$BIN" ssdp-search -if "$pif" -timeout 2s >"$L/ssdp-search2.out" 2>&1
	wait $pid $pid2
	res "$s" "SSDP: sandbox's NOTIFY reaches the peer" "$(grep -c 'NOTIFY \*' "$L/ssdp-notify.out") NOTIFY seen"
	res "$s" "SSDP: peer searches, sandbox answers" "$(grep -m1 "^RESPONSE from=172.29.77.$h" "$L/ssdp-search2.out" | cut -c1-80) [$(grep '^COUNT' "$L/ssdp-search2.out")]"
	# mDNS with python-zeroconf: the peer announces, the sandbox browses; then the other way
	in_dev env X4_PY="$PY" python3 -I "$W/x4zc.py" register $PEER4 x4peer 8 >"$L/zc-reg.out" 2>&1 &
	pid=$!
	sleep 2
	in_sbu "$sb" env X4_PY="$PY" python3 -I "$W/x4zc.py" browse 172.29.77.$h 4 >"$L/zc-browse.out" 2>&1
	wait $pid
	res "$s" "mDNS (zeroconf): sandbox finds peer's service" "$(grep -m1 '^FOUND' "$L/zc-browse.out" | cut -c1-90) [$(grep -h '^COUNT\|Error\|error' "$L/zc-browse.out" | head -1)]"
	in_sbu "$sb" env X4_PY="$PY" python3 -I "$W/x4zc.py" register 172.29.77.$h x4sb 8 >"$L/zc-reg2.out" 2>&1 &
	pid=$!
	sleep 2
	in_dev env X4_PY="$PY" python3 -I "$W/x4zc.py" browse $PEER4 4 >"$L/zc-browse2.out" 2>&1
	wait $pid
	res "$s" "mDNS (zeroconf): peer finds sandbox's service" "$(grep -m1 '^FOUND' "$L/zc-browse2.out" | cut -c1-90) [$(grep -h '^COUNT\|Error\|error' "$L/zc-browse2.out" | head -1)]"
}
# crossing SHAPE SB N PEERIF H: the first interface works and nothing crosses between the two
crossing() {
	local s=$1 sb=$2 n=$3 pif=$4 h=$5 a4=10.79.0.$(($3 + 1)) a6=fd79::$(($3 + 1))
	cap_on x4dev "$pif" lb
	res "$s" "first interface: sandbox -> node 10.79.0.1" "$(in_sbu "$sb" "$BIN" ask -to 10.79.0.1:7777 | cut -c1-80)"
	res "$s" "first interface: sandbox -> node fd79::1" "$(in_sbu "$sb" "$BIN" ask -to '[fd79::1]:7777' | cut -c1-80)"
	cap_off
	res "$s" "  devices' network saw cluster-side packets" "$(cap_count lb "$LEAKB")"
	# the peer routes the cluster side through the sandbox's second address
	ip -n x4dev route add 10.79.0.0/24 via 172.29.77.$h
	ip -n x4dev -6 route add fd79::/48 via fd29:77::$h
	res "$s" "peer -> sandbox's first address $a4 via eth1" "$(in_dev "$BIN" ask -timeout 1s -to "$a4":7777 | cut -c1-60)"
	res "$s" "peer -> sandbox's first address $a6 via eth1" "$(in_dev "$BIN" ask -timeout 1s -to "[$a6]:7777" | cut -c1-60)"
	res "$s" "peer -> node 10.79.0.1 through the sandbox" "$(in_dev "$BIN" ask -timeout 1s -to 10.79.0.1:7777 | cut -c1-60)"
	ip -n x4dev route del 10.79.0.0/24
	ip -n x4dev -6 route del fd79::/48
	# the node routes the devices' network through the sandbox's first address
	ip -n x4node route add 172.29.77.0/24 via "$a4" dev x4h"$n" onlink
	res "$s" "node -> sandbox's second address via eth0" "$(in_node "$BIN" ask -timeout 1s -to 172.29.77.$h:7777 | cut -c1-60)"
	res "$s" "node -> peer through the sandbox" "$(in_node "$BIN" ask -timeout 1s -to $PEER4:7777 | cut -c1-60)"
	ip -n x4node route del 172.29.77.0/24
}
multicast() { # multicast SHAPE SB N SBIF PEERIF
	local s=$1 sb=$2 n=$3 sif=$4 pif=$5
	mc_in "$s" "$sb" "multicast in: mDNS 224.0.0.251:5353" 224.0.0.251 5353 "$sif" "$pif"
	mc_in "$s" "$sb" "multicast in: SSDP 239.255.255.250:1900" 239.255.255.250 1900 "$sif" "$pif"
	mc_in "$s" "$sb" "multicast in: mDNS [ff02::fb]:5353" ff02::fb 5353 "$sif" "$pif"
	mc_in "$s" "$sb" "broadcast in: 255.255.255.255:9999" "" 9999 "$sif" "$pif" 255.255.255.255
	mc_in "$s" "$sb" "broadcast in: 172.29.77.255:9999" "" 9999 "$sif" "$pif" 172.29.77.255
	mc_out "$s" "$sb" "$n" "multicast out, -if eth1: mDNS 224.0.0.251" 224.0.0.251 5353 "$pif" -if "$sif"
	mc_out "$s" "$sb" "$n" "multicast out, -if eth1: SSDP 239.255.255.250" 239.255.255.250 1900 "$pif" -if "$sif"
	mc_out "$s" "$sb" "$n" "multicast out, -if eth1: mDNS ff02::fb" ff02::fb 5353 "$pif" -if "$sif"
	mc_out "$s" "$sb" "$n" "multicast out, no interface set: 224.0.0.251" 224.0.0.251 5353 "$pif"
	mc_out "$s" "$sb" "$n" "multicast out, only bound to eth1's address" 224.0.0.251 5353 "$pif" -src "172.29.77.$((49 + n))"
	mc_out "$s" "$sb" "$n" "multicast out, no interface set: ff02::fb" ff02::fb 5353 "$pif"
	mc_out "$s" "$sb" "$n" "broadcast out: 172.29.77.255" 172.29.77.255 9999 "$pif"
	mc_out "$s" "$sb" "$n" "broadcast out: 255.255.255.255, bound to eth1" 255.255.255.255 9999 "$pif" -src "172.29.77.$((49 + n))"
	mc_out "$s" "$sb" "$n" "broadcast out: 255.255.255.255, not bound" 255.255.255.255 9999 "$pif"
}
# restart SHAPE KIND: stop sandbox 1, make its namespace again with the same addresses and MAC,
# start it again; does the peer see the same hardware address?
restart() {
	local s=$1 kind=$2 allmulti=${3:-} before after
	before=$(ip -n x4dev neigh show 172.29.77.50 | awk '{print $5}')
	sb_stop x4s1
	wl_ns 1 "$kind" >/dev/null
	[ -n "$allmulti" ] && ip -n x4w1 link set eth1 allmulticast on
	sb_start x4s1 x4w1 || { res "$s" "restart" "runsc did not start again: $(tail -2 "$L/sb-x4s1.log")"; return; }
	runsc --root "$RR" exec --detach --user "$NOBODY" x4s1 "$BIN" echo -port 7777 >/dev/null 2>&1
	sleep 0.5
	ip -n x4dev neigh flush all
	res "$s" "after a restart: peer -> sandbox" "$(in_dev "$BIN" ask -to 172.29.77.50:7777 | cut -c1-60)"
	after=$(ip -n x4dev neigh show 172.29.77.50 | awk '{print $5}')
	res "$s" "after a restart: hardware address the peer sees" "before $before, after $after"
}

# ---- shape (a): two veths, the second on a bridge
shape_a() {
	say "== (a) two veths: eth0 to the node, eth1 on the bridge x4br"
	node_up
	lan_bridge
	wl_ns 1 veth
	res a "bridge x4br" "$(ip -n x4node -d link show x4br | grep -o 'mcast_snooping [0-9]*\|mcast_querier [0-9]*' | tr '\n' ' ')"
	res a "rp_filter in x4w1 (all, eth1)" "$(ip netns exec x4w1 sysctl -n net.ipv4.conf.all.rp_filter net.ipv4.conf.eth1.rp_filter | tr '\n' ' ')"
	if ! sb_start x4s1 x4w1; then
		res a "runsc run with two interfaces" "refused: $(grep -iE 'error|fail' "$L/sb-x4s1.log" | tail -2 | tr '\n' ' ')"
		return 0
	fi
	res a "runsc run with two interfaces" "started"
	shown a x4s1 x4w1
	unicast a x4s1 eth0 eth1 50
	multicast a x4s1 1 eth1 eth0
	discovery a x4s1 eth1 eth0 50
	crossing a x4s1 1 eth0 50
	say "-- (a) the node's settings"
	ip netns exec x4w1 sysctl -qw net.ipv4.conf.all.rp_filter=1 net.ipv4.conf.eth1.rp_filter=1
	mc_in a x4s1 "rp_filter strict in x4w1: mDNS in" 224.0.0.251 5353 eth1 eth0
	say "-- (a) IGMP snooping with a querier on the bridge, and another member of the group"
	cap_on x4node x4b1 jn in
	in_sbu x4s1 "$BIN" listen -group 239.255.255.250 -port 1900 -if eth1 -for 1s >/dev/null 2>&1
	in_sbu x4s1 "$BIN" listen -group ff02::fb -port 5353 -if eth1 -for 1s >/dev/null 2>&1
	cap_off
	res a "IGMP or MLD reports sent by the sandbox on a join" "$(tcpdump -r "$R/jn.pcap" -nn 2>/dev/null | grep -ciE 'igmp|multicast listener')"
	ip netns add x4o
	ip -n x4node link add x4o0 type veth peer name eth0 netns x4o
	ip -n x4node link set x4o0 master x4br up
	ip -n x4o link set lo up
	ip -n x4o link set eth0 up
	ip -n x4o addr add 172.29.77.20/24 dev eth0
	ip -n x4node link set x4br type bridge mcast_querier 1
	ip netns exec x4o "$BIN" listen -group 239.255.255.250 -port 1900 -if eth0 -for 40s >"$L/o.out" 2>&1 &
	local opid=$!
	# the bridge waits one query response interval (10 s) before it forwards by membership
	sleep 12
	res a "querier on: bridge mdb" "$(bridge -n x4node mdb show | grep -v 'grp ff02' | tr -s ' ' | tr '\n' ';' | cut -c1-120)"
	mc_in a x4s1 "querier on, Linux member on another port: SSDP in" 239.255.255.250 1900 eth1 eth0
	mc_in a x4s1 "  the same state: mDNS 224.0.0.251 in" 224.0.0.251 5353 eth1 eth0
	bridge -n x4node link set dev x4b1 mcast_router 2
	mc_in a x4s1 "  sandbox's port a router port: SSDP in" 239.255.255.250 1900 eth1 eth0
	bridge -n x4node link set dev x4b1 mcast_router 1
	bridge -n x4node mdb add dev x4br port x4b1 grp 239.255.255.250 permanent
	mc_in a x4s1 "  a static mdb entry for its port: SSDP in" 239.255.255.250 1900 eth1 eth0
	bridge -n x4node mdb del dev x4br port x4b1 grp 239.255.255.250
	ip -n x4node link set x4br type bridge mcast_snooping 0
	mc_in a x4s1 "  snooping off: SSDP in" 239.255.255.250 1900 eth1 eth0
	ip -n x4node link set x4br type bridge mcast_snooping 1 mcast_querier 0
	kill $opid 2>/dev/null
	wait $opid 2>/dev/null
	res a "  the Linux member meanwhile got" "$(grep -c '^RECV' "$L/o.out") SSDP datagrams"
	ip netns del x4o
	say "-- (a) a second sandbox on the same bridge"
	wl_ns 2 veth
	if sb_start x4s2 x4w2; then
		res a "second sandbox" "started; eth1 $(in_sb x4s2 ip -o addr show eth1 | awk '/inet / {print $4}')"
		in_sbu x4s1 "$BIN" listen -group 224.0.0.251 -port 5353 -if eth1 -for 3s -tag two >"$L/two1.out" 2>&1 &
		p1=$!
		in_sbu x4s2 "$BIN" listen -group 224.0.0.251 -port 5353 -if eth1 -for 3s -tag two >"$L/two2.out" 2>&1 &
		p2=$!
		sleep 1
		in_dev "$BIN" send -to 224.0.0.251:5353 -if eth0 -n 3 -tag two >/dev/null 2>&1
		wait $p1 $p2
		res a "peer's mDNS reaches both sandboxes" "$(grep -c '^RECV' "$L/two1.out") and $(grep -c '^RECV' "$L/two2.out") of 3"
		runsc --root "$RR" exec --detach --user "$NOBODY" x4s2 "$BIN" echo -port 7777 >/dev/null 2>&1
		sleep 0.5
		res a "sandbox 1 -> sandbox 2, 172.29.77.51" "$(in_sbu x4s1 "$BIN" ask -to 172.29.77.51:7777 | cut -c1-70)"
		in_sbu x4s2 "$BIN" listen -group 224.0.0.251 -port 5353 -if eth1 -for 3s -tag s12 >"$L/s12.out" 2>&1 &
		p2=$!
		sleep 1
		in_sbu x4s1 "$BIN" send -to 224.0.0.251:5353 -if eth1 -n 3 -tag s12 >/dev/null 2>&1
		wait $p2
		res a "sandbox 1's mDNS reaches sandbox 2" "$(grep -c '^RECV' "$L/s12.out") of 3"
	else
		res a "second sandbox" "refused: $(tail -2 "$L/sb-x4s2.log" | tr '\n' ' ')"
	fi
	sb_stop x4s2
	say "-- (a) a restart of sandbox 1"
	restart a veth
	say "-- (a) routes for multicast and broadcast on eth1, made before runsc starts"
	sb_stop x4s1
	wl_ns 1 veth >/dev/null
	ip -n x4w1 route add 224.0.0.0/4 dev eth1
	ip -n x4w1 route add 255.255.255.255/32 dev eth1
	ip -n x4w1 -6 route add ff00::/8 dev eth1 table main
	if sb_start x4s1 x4w1; then
		mc_out a x4s1 1 "routes on eth1, no interface set: 224.0.0.251" 224.0.0.251 5353 eth0
		mc_out a x4s1 1 "routes on eth1, no interface set: ff02::fb" ff02::fb 5353 eth0
		mc_out a x4s1 1 "routes on eth1: 255.255.255.255, not bound" 255.255.255.255 9999 eth0
		res a "routes on eth1: sandbox -> node 10.79.0.1" "$(in_sbu x4s1 "$BIN" ask -to 10.79.0.1:7777 | cut -c1-60)"
	else
		res a "routes on eth1" "runsc refused: $(grep -iE 'error|fail' "$L/sb-x4s1.log" | tail -2 | tr '\n' ' ')"
	fi
	teardown
}

# ---- shape (b): a macvlan, then an ipvlan, on VLAN 77 of a veth that stands for the NIC
shape_b() {
	say "== (b) macvlan on x4up.77"
	node_up
	lan_vlan
	if ! wl_ns 1 macvlan; then res b "macvlan" "could not be made"; teardown; return 0; fi
	if ! sb_start x4s1 x4w1; then
		res b "runsc run with a macvlan eth1" "refused: $(grep -iE 'error|fail' "$L/sb-x4s1.log" | tail -2 | tr '\n' ' ')"
		teardown; return 0
	fi
	res b "runsc run with a macvlan eth1" "started"
	res b "eth1 flags on the host side" "$(ip -n x4w1 link show eth1 | head -1 | grep -o '<[^>]*>')"
	shown b x4s1 x4w1
	unicast b x4s1 eth0.77 eth1 50
	multicast b x4s1 1 eth1 eth0.77
	say "-- (b) allmulticast on the macvlan (the host side, while the sandbox runs)"
	ip -n x4w1 link set eth1 allmulticast on
	res b "eth1 flags on the host side" "$(ip -n x4w1 link show eth1 | head -1 | grep -o '<[^>]*>'); parent x4up.77 $(ip -n x4node link show x4up.77 | head -1 | grep -o '<[^>]*>')"
	ip -n x4dev neigh flush all
	unicast b x4s1 eth0.77 eth1 50
	mc_in b x4s1 "allmulti: multicast in: mDNS 224.0.0.251" 224.0.0.251 5353 eth1 eth0.77
	mc_in b x4s1 "allmulti: multicast in: SSDP 239.255.255.250" 239.255.255.250 1900 eth1 eth0.77
	mc_in b x4s1 "allmulti: multicast in: mDNS ff02::fb" ff02::fb 5353 eth1 eth0.77
	discovery b x4s1 eth1 eth0.77 50
	crossing b x4s1 1 eth0.77 50
	say "-- (b) a second sandbox on the same VLAN"
	wl_ns 2 macvlan
	ip -n x4w2 link set eth1 allmulticast on
	if sb_start x4s2 x4w2; then
		in_sbu x4s1 "$BIN" listen -group 224.0.0.251 -port 5353 -if eth1 -for 3s -tag two >"$L/two1.out" 2>&1 &
		p1=$!
		in_sbu x4s2 "$BIN" listen -group 224.0.0.251 -port 5353 -if eth1 -for 3s -tag two >"$L/two2.out" 2>&1 &
		p2=$!
		sleep 1
		in_dev "$BIN" send -to 224.0.0.251:5353 -if eth0.77 -n 3 -tag two >/dev/null 2>&1
		wait $p1 $p2
		res b "peer's mDNS reaches both sandboxes" "$(grep -c '^RECV' "$L/two1.out") and $(grep -c '^RECV' "$L/two2.out") of 3"
		runsc --root "$RR" exec --detach --user "$NOBODY" x4s2 "$BIN" echo -port 7777 >/dev/null 2>&1
		sleep 0.5
		res b "sandbox 1 -> sandbox 2, 172.29.77.51" "$(in_sbu x4s1 "$BIN" ask -to 172.29.77.51:7777 | cut -c1-70)"
		in_sbu x4s2 "$BIN" listen -group 224.0.0.251 -port 5353 -if eth1 -for 3s -tag s12 >"$L/s12.out" 2>&1 &
		p2=$!
		sleep 1
		in_sbu x4s1 "$BIN" send -to 224.0.0.251:5353 -if eth1 -n 3 -tag s12 >/dev/null 2>&1
		wait $p2
		res b "sandbox 1's mDNS reaches sandbox 2" "$(grep -c '^RECV' "$L/s12.out") of 3"
	else
		res b "second sandbox" "refused: $(tail -2 "$L/sb-x4s2.log" | tr '\n' ' ')"
	fi
	sb_stop x4s2
	say "-- (b) a restart of sandbox 1 (allmulticast set before runsc starts)"
	restart b macvlan allmulti
	mc_in b x4s1 "after the restart, allmulti: mDNS in" 224.0.0.251 5353 eth1 eth0.77
	sb_stop x4s1
	ip netns del x4w1; ip netns del x4w2
	say "== (b) ipvlan (l2) on x4up.77"
	ip -n x4node link del x4h1 2>/dev/null; ip -n x4node link del x4h2 2>/dev/null
	wl_ns 1 ipvlan || { res b "ipvlan" "could not be made"; teardown; return 0; }
	res b "ipvlan: eth1's hardware address on the host side" "$(ip -n x4w1 link show eth1 | awk '/link\/ether/ {print $2}') (the parent's: $(ip -n x4node link show x4up.77 | awk '/link\/ether/ {print $2}'))"
	if ! sb_start x4s1 x4w1; then
		res b "runsc run with an ipvlan eth1" "refused: $(grep -iE 'error|fail' "$L/sb-x4s1.log" | tail -2 | tr '\n' ' ')"
		teardown; return 0
	fi
	res b "runsc run with an ipvlan eth1" "started"
	shown b x4s1 x4w1
	unicast b x4s1 eth0.77 eth1 50
	mc_in b x4s1 "ipvlan: multicast in: mDNS 224.0.0.251" 224.0.0.251 5353 eth1 eth0.77
	ip -n x4w1 link set eth1 allmulticast on
	mc_in b x4s1 "ipvlan, allmulti: multicast in: mDNS 224.0.0.251" 224.0.0.251 5353 eth1 eth0.77
	mc_in b x4s1 "ipvlan, allmulti: multicast in: ff02::fb" ff02::fb 5353 eth1 eth0.77
	mc_out b x4s1 1 "ipvlan: multicast out, -if eth1: 224.0.0.251" 224.0.0.251 5353 eth0.77 -if eth1
	teardown
}

# teardown: what a shape made, leaving setup's work folder
teardown() {
	for s in $(runsc --root "$RR" list -quiet 2>/dev/null); do sb_stop "$s"; done
	if [ -s "$R/pids" ]; then
		while read -r p; do kill "$p" 2>/dev/null; done <"$R/pids"
		: >"$R/pids"
	fi
	pkill -f "$BIN" 2>/dev/null
	sleep 0.5
	for n in $(ip netns list | awk '/^x4/ {print $1}'); do ip netns del "$n"; done
	findmnt -rn -o TARGET | grep "^$R/" | xargs -r -n1 umount
}

clean() {
	teardown
	findmnt -n "$ROOTFS" >/dev/null && umount -R "$ROOTFS"
	local m before
	before=$(cat "$W/lsmod-before" 2>/dev/null)
	rm -rf "$R" "$W"
	# unload what the shapes loaded: anything loaded now that was not loaded before setup.
	# ib_core: tcpdump loads it (its libpcap looks for RDMA devices through libibverbs).
	for m in ipvlan macvlan 8021q garp mrp bridge stp llc veth ib_core; do
		if lsmod | grep -q "^$m " && ! grep -qx "$m" <<<"$before"; then
			modprobe -r "$m" 2>/dev/null || say "could not unload $m"
		fi
	done
	say "left: namespaces [$(ip netns list | awk '/^x4/' | tr '\n' ' ')] mounts [$(findmnt -rn -o TARGET | grep -c x4)] runsc [$(pgrep -fc 'runsc.*x4' || true)] x4mc [$(pgrep -fc x4mc || true)] files [$(ls -d "$W" "$R" 2>/dev/null)] modules [$(lsmod | awk 'NR > 1 {print $1}' | grep -xE 'ipvlan|macvlan|8021q|garp|mrp|bridge|stp|llc|veth|ib_core' | tr '\n' ' ')]"
}

case ${1:-} in
setup) setup ;;
a) shape_a ;;
b) shape_b ;;
clean) clean ;;
*) die "unknown command ${1:-}" ;;
esac
