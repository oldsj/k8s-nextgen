#!/bin/bash
# Part 1 (move) and Part 2 point 3 (stale route with forwarding on).
# X = P:1::22, an instance in its own namespace "ix" with a listener (agent echo, answers with its node).
# A move: the old node deletes the namespace (listener and address gone), the new node creates it,
# and the stand-in control plane (this script on the laptop) pushes "X is on N" to every node that
# routes to X: one `wg set` that moves X/128 into peer N's AllowedIPs.
# Callers: i11 on n1 (remote), i21 on n2, i31 on n3; each sends UDP probes to X every 1 ms.
# Usage: p3-move.sh moves | stale-told | stale-untold | stale-unreach | tcp
. "$(dirname "$0")/lib.sh"
X=$P:1::22
PHASE=${1:-moves}
# peer list on node A for node B, with or without X
aips() { local b=$1 withx=$2 l="$P::$b/128,$P:1::${b}1/128"; [ $b != 2 ] && l="$l,$P:1::${b}2/128"; [ $withx = 1 ] && l="$l,$X/128"; echo $l; }
claim() { on $1 "t=\$(date +%s.%N)
  ip netns add ix; ip link add vix type veth peer name eth0 netns ix
  ip netns exec ix sysctl -qw net.ipv6.conf.all.accept_dad=0 net.ipv6.conf.eth0.accept_dad=0
  ip link set vix up; ip addr add fe80::1/64 dev vix nodad
  ip netns exec ix ip link set lo up; ip netns exec ix ip link set eth0 up
  ip netns exec ix ip -6 addr add $X/128 dev eth0 nodad
  ip netns exec ix ip -6 route add $P::/48 via fe80::1 dev eth0
  ip -6 route del unreachable $X/128 2>/dev/null; ip -6 route add $X/128 dev vix
  nohup ip netns exec ix agent echo -addr $X -port 9000 -name n$1 >/dev/null 2>&1 &
  echo claim n$1 start \$t ready \$(date +%s.%N)"; }
release() { on $1 "t=\$(date +%s.%N); ip netns pids ix | xargs -r kill -9; ip netns del ix; ${2:+ip -6 route replace unreachable $X/128;} echo release n$1 at \$t"; }
# route NODE HOLDER [delay] : on NODE, X now lives behind peer HOLDER (if HOLDER is NODE, X is local:
# remove X from every peer). Every peer list is rewritten explicitly.
route() { local n=$1 h=$2 d=${3:-0}; local cmd="sleep $d; t=\$(date +%s.%N)"
  for b in 1 2 3; do [ $b = $n ] && continue
    if [ $b = $h ]; then cmd="$cmd; wg set wg0 peer $(wgpub $b) allowed-ips $(aips $b 1)"; else cmd="$cmd; wg set wg0 peer $(wgpub $b) allowed-ips $(aips $b 0)"; fi
  done
  on $n "$cmd; echo route n$n X-\>n$h applied \$t"; }
unroute() { local n=$1; local cmd="t=\$(date +%s.%N)"; for b in 1 2 3; do [ $b = $n ] && continue; cmd="$cmd; wg set wg0 peer $(wgpub $b) allowed-ips $(aips $b 0)"; done; on $n "$cmd; echo unroute n$n \$t"; }
reset() { # X on n2, the others route to n2
  for i in 1 2 3; do on $i "ip netns pids ix 2>/dev/null | xargs -r kill -9; ip netns del ix 2>/dev/null; ip -6 route del unreachable $X/128 2>/dev/null; pkill -f 'agent probe'; pkill -f 'agent tcpclient'; ip netns exec i22 true 2>/dev/null && { ip netns pids i22 | xargs -r kill -9; ip netns del i22; }; true"; done
  claim 2 >/dev/null; route 1 2 >/dev/null; route 3 2 >/dev/null; route 2 2 >/dev/null
}
probes() { local d=$1
  on 1 "nohup ip netns exec i11 agent probe -from $P:1::11 -to $X -d ${d}s > /tmp/probe.log 2>&1 &"
  on 2 "nohup ip netns exec i21 agent probe -from $P:1::21 -to $X -d ${d}s > /tmp/probe.log 2>&1 &"
  on 3 "nohup ip netns exec i31 agent probe -from $P:1::31 -to $X -d ${d}s > /tmp/probe.log 2>&1 &"
}
showprobes() { for i in 1 2 3; do echo "-- caller on n$i"; on $i "cat /tmp/probe.log"; done; }
move() { # move FROM TO [n1-delay] [unreach]: release, claim, push to the three nodes in parallel
  local f=$1 t=$2 d1=${3:-0} un=$4
  release $f $un; claim $t
  route 1 $t $d1 & route 2 $t & route 3 $t & wait
}
case $PHASE in
moves)
  reset; probes 40; sleep 3
  for k in 1 2 3; do move 2 3; sleep 4; move 3 2; sleep 4; done
  sleep 20; showprobes ;;
stale-told)   # n1's push is 3 s late; n2 (old holder) has been told X is on n3
  reset; on 3 "ip -s link show wg0 | sed -n 4p" | sed 's/^/n3 wg0 RX before: /'
  on 2 "nstat -n"; probes 12; sleep 2
  move 2 3 3
  sleep 10; showprobes
  on 3 "ip -s -s link show wg0 | awk '/RX errors/{getline; print \"n3 wg0 RX errors/frame now:\", \$1, \$2, \$NF}'"
  on 2 "nstat | grep -E 'Ip6OutForw|Ip6InNoRoutes|Icmp6OutDestUnreachs|Icmp6OutRedirects|Ip6InAddrErrors'"
  on 1 "ip netns exec i11 nstat -a 2>/dev/null | grep -E 'Icmp6InDestUnreachs|Icmp6InRedirects'" ;;
stale-untold)   # n1's push is 3 s late; n2 is not a caller of X and keeps no route to it
  reset; on 2 "nstat -n"; on 1 "ip netns exec i11 nstat -n"; probes 12; sleep 2
  release 2; claim 3; route 3 3 & unroute 2 & route 1 3 3 & wait
  sleep 10; showprobes
  on 2 "nstat | grep -E 'Ip6OutForw|Ip6InNoRoutes|Icmp6OutDestUnreachs|Icmp6OutRedirects|Ip6InAddrErrors|Icmp6OutErrors'"
  on 1 "ip netns exec i11 nstat | grep -E 'Icmp6InDestUnreachs|Icmp6InErrors'" ;;
stale-unreach)   # as stale-told, but the old node installs "unreachable X/128" when it releases
  reset; on 2 "nstat -n"; on 1 "ip netns exec i11 nstat -n"; probes 12; sleep 2
  move 2 3 3 unreach
  sleep 10; showprobes
  on 2 "nstat | grep -E 'Ip6OutForw|Ip6InNoRoutes|Icmp6OutDestUnreachs|Ip6InAddrErrors|Icmp6OutErrors|Icmp6OutRateLimit'"
  on 1 "ip netns exec i11 nstat | grep -E 'Icmp6InDestUnreachs|Icmp6InErrors'" ;;
tcp)   # a held TCP connection from i11 and from i31 across one move n2 -> n3
  reset
  on 1 "nohup ip netns exec i11 agent tcpclient -from $P:1::11 -to $X -i 10ms -d 15s > /tmp/tcp.log 2>&1 &"
  on 3 "nohup ip netns exec i31 agent tcpclient -from $P:1::31 -to $X -i 10ms -d 15s > /tmp/tcp.log 2>&1 &"
  sleep 3; move 2 3; sleep 14
  for i in 1 3; do echo "-- tcp client on n$i"; on $i "cat /tmp/tcp.log"; done ;;
lib) ;;
esac
