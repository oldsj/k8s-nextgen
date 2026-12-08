#!/bin/bash
# Part 2, point 3: the old node receives packets for an address it no longer holds, with forwarding on.
# X moves n2 -> n3; n1 is left stale for 4 s (its caller i11 keeps sending to X via n2), then updated.
# Variants for what the old node n2 does with X after release:
#   told    : n2 has been told X is on n3 (it routes to X itself)       -> n2 forwards over the mesh
#   untold  : n2 keeps no route for X                                  -> WireGuard has no peer for X
#   unreach : n2 installs "unreachable X/128" for a grace period        -> kernel ICMPv6 error
#   rst     : as told, plus an nftables rule on n2: mesh-to-mesh forwarding is rejected (TCP reset,
#             ICMPv6 admin-prohibited otherwise)
#   bounce  : n2 wrongly believes X is on n1 (the stale sender itself)  -> sent back to n1
# Measured during the stale window: n2's forwarding and ICMPv6 counters, frame errors on the next
# receiver's wg0, ICMPv6 errors received by i11, and what a TCP connect from i11 to X sees.
. "$(dirname "$0")/lib.sh"
. "$VERIFY/p3-move.sh" lib
V=$1
frame() { on $1 "ip -s -s link show wg0 | awk '/RX errors:/{getline; print \$3}'"; }
reset
on 1 "ip netns exec i11 nstat -n"; on 2 "nstat -n; nft flush ruleset"
f3=$(frame 3) f1=$(frame 1)
on 1 "nohup ip netns exec i11 agent probe -from $P:1::11 -to $X -d 9s > /tmp/probe.log 2>&1 &"
sleep 2
case $V in
  told)    release 2 >/dev/null; claim 3 >/dev/null; route 3 3 >/dev/null; route 2 3 >/dev/null ;;
  untold)  release 2 >/dev/null; claim 3 >/dev/null; route 3 3 >/dev/null; unroute 2 >/dev/null ;;
  unreach) release 2 un >/dev/null; claim 3 >/dev/null; route 3 3 >/dev/null; unroute 2 >/dev/null ;;
  rst)     on 2 "nft add table inet nofwd; nft add chain inet nofwd f '{ type filter hook forward priority 0; }'
             nft add rule inet nofwd f iifname wg0 oifname wg0 meta l4proto tcp counter reject with tcp reset
             nft add rule inet nofwd f iifname wg0 oifname wg0 counter reject with icmpv6 type addr-unreachable"
           release 2 >/dev/null; claim 3 >/dev/null; route 3 3 >/dev/null; route 2 3 >/dev/null ;;
  bounce)  release 2 >/dev/null; claim 3 >/dev/null; route 3 3 >/dev/null; route 2 1 >/dev/null ;;
esac
sleep 0.5
echo "variant $V: TCP connect from i11 to X:9000 during the stale window: $(on 1 "ip netns exec i11 python3 -c \"
import socket,time
t=time.time(); s=socket.socket(socket.AF_INET6); s.settimeout(3)
try:
    s.connect(('$X',9000)); r='connected'
except Exception as e: r=type(e).__name__+' '+str(e)
print(r, 'after', round(1000*(time.time()-t)), 'ms')\"")"
sleep 1.5
route 1 3 >/dev/null   # n1 learns the move, 4 s late
sleep 5
on 1 "grep -E 'answered|probe' /tmp/probe.log | grep -v 'seq 1,'"
on 2 "nstat | grep -E 'Ip6OutForwDatagrams|Ip6InNoRoutes|Icmp6OutDestUnreachs|Icmp6OutRateLimitHost|Icmp6OutErrors' | awk '{printf \"n2 %s %s; \", \$1, \$2}'"; echo
echo "frame errors (dropped by cryptokey routing) during the run: n3 +$(( $(frame 3) - f3 )), n1 +$(( $(frame 1) - f1 ))"
on 1 "ip netns exec i11 nstat | grep -E 'Icmp6InDestUnreachs|Icmp6InErrors' | awk '{printf \"i11 %s %s; \", \$1, \$2}'"; echo
[ $V = rst ] && on 2 "nft list table inet nofwd | grep -o 'counter packets [0-9]*' | tr '\n' ' '; nft delete table inet nofwd"; true
