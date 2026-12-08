#!/bin/bash
# Brings up three real nodes: forwarding on, the node's own address P::i on a dummy link, wg0, and two
# instances per node, each in its own network namespace behind a veth pair, with an IPv6 /128 from the
# cluster prefix, a node-local IPv4 /32, and only the cluster /48 routed over IPv6 (no default route).
# Peers: n1-n2 and n2-n3 only (need-to-know); n1-n3 is added on demand by the tests.
# Usage: verify/up.sh
set -e
. "$(dirname "$0")/lib.sh"
NODE_SETUP='
mkinst() { # mkinst NAME ADDR6 ADDR4
  local ns=$1 a6=$2 a4=$3 hv=v$1
  ip netns add $ns
  ip link add $hv type veth peer name eth0 netns $ns
  ip netns exec $ns sysctl -qw net.ipv6.conf.all.accept_dad=0 net.ipv6.conf.default.accept_dad=0 net.ipv6.conf.eth0.accept_dad=0
  ip link set $hv up
  ip addr add fe80::1/64 dev $hv nodad
  ip addr add 100.64.0.1/32 dev $hv
  ip netns exec $ns ip link set lo up
  ip netns exec $ns ip link set eth0 up
  ip netns exec $ns ip -6 addr add $a6/128 dev eth0 nodad
  ip netns exec $ns ip -6 route add $P::/48 via fe80::1 dev eth0
  ip netns exec $ns ip addr add $a4/32 dev eth0
  ip netns exec $ns ip route add 100.64.0.1 dev eth0 scope link
  ip netns exec $ns ip route add default via 100.64.0.1 dev eth0
  ip -6 route add $a6/128 dev $hv
  ip route add $a4/32 dev $hv
}
'
for i in 1 2 3; do
  on $i "
  for ns in \$(ip netns list | awk '{print \$1}'); do ip netns pids \$ns | xargs -r kill; ip netns del \$ns; done
  ip link del wg0 2>/dev/null; ip link del node0 2>/dev/null; nft flush ruleset; true
  pkill -x agent; pkill -x iperf3; true
  sysctl -qw net.ipv6.conf.all.forwarding=1 net.ipv4.ip_forward=1
  ip link add node0 type dummy; ip link set node0 up
  ip -6 addr add $P::$i/128 dev node0 nodad
  umask 077; [ -s /etc/wg.key ] || wg genkey > /etc/wg.key
  ip link add wg0 type wireguard
  wg set wg0 private-key /etc/wg.key listen-port 51820
  ip link set wg0 mtu 1420 up
  ip -6 route add $P::/48 dev wg0
  $NODE_SETUP
  mkinst i${i}1 $P:1::${i}1 100.64.$i.11
  mkinst i${i}2 $P:1::${i}2 100.64.$i.12
  for x in 1 2; do nohup ip netns exec i${i}\$x agent echo -addr $P:1::${i}\$x -port 9000 -name n${i}i\$x >/tmp/echo$i\$x.log 2>&1 & done
  "
  on $i "ip -4 -o addr show eth0 | awk '{print \$4}' | cut -d/ -f1" > "$STATE/ip.n$i"
  on $i "wg pubkey < /etc/wg.key" > "$STATE/pub.n$i"
done
# addpeer A B : on A, add B as a peer with B's node address and B's instances in AllowedIPs.
addpeer() { local a=$1 b=$2; on $a "wg set wg0 peer $(wgpub $b) endpoint $(uip $b):51820 allowed-ips $P::$b/128,$P:1::${b}1/128,$P:1::${b}2/128 persistent-keepalive 0"; }
for e in 1-2 2-3; do a=${e%-*}; b=${e#*-}; addpeer $a $b; addpeer $b $a; done
echo "prefix: (random ULA /48, kept in \$STATE)"
for i in 1 2 3; do echo "== n$i"; on $i "wg show wg0 | grep -cE '^peer'; ip netns list | tr '\n' ' '; echo"; done
