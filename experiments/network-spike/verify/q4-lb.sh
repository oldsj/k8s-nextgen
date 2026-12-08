#!/bin/bash
# Part 2, point 4: load balancing by translating a per-dependency address at the caller's interface.
# On n1, traffic from i11 to the dependency address D = P:2::1 port 9000 is DNATed (nftables, at the
# caller's veth) to one of two instances of the target: L1 = i21 on n2, L2 = i31 on n3.
# Runs: (a) remove L2 abruptly (its namespace deleted), update the map 3 s later;
#       (b) drain first: update the map, then remove L2.
. "$(dirname "$0")/lib.sh"
D=$P:2::1 L1=$P:1::21 L2=$P:1::31
for i in 1 2 3; do limactl copy "$VERIFY/lbclient.py" "${VMS[$((i-1))]}:/tmp/lbclient.py"; done
lb() { on 1 "nft delete table ip6 lb 2>/dev/null; nft -f - <<'EOF'
table ip6 lb {
  map be { type mark : ipv6_addr; }
  chain pre {
    type nat hook prerouting priority dstnat; policy accept;
    iifname \"vi11\" ip6 daddr $D tcp dport 9000 dnat to numgen inc mod $1 map { $2 }
  }
}
EOF"; }
restore_l2() { on 3 "ip netns pids i31 2>/dev/null | xargs -r kill -9; ip netns del i31 2>/dev/null
  ip netns add i31; ip link add vi31 type veth peer name eth0 netns i31
  ip netns exec i31 sysctl -qw net.ipv6.conf.all.accept_dad=0 net.ipv6.conf.eth0.accept_dad=0
  ip link set vi31 up; ip addr add fe80::1/64 dev vi31 nodad; ip addr add 100.64.0.1/32 dev vi31
  ip netns exec i31 ip link set lo up; ip netns exec i31 ip link set eth0 up
  ip netns exec i31 ip -6 addr add $L2/128 dev eth0 nodad; ip netns exec i31 ip -6 route add $P::/48 via fe80::1 dev eth0
  ip netns exec i31 ip addr add 100.64.3.11/32 dev eth0; ip netns exec i31 ip route add 100.64.0.1 dev eth0 scope link; ip netns exec i31 ip route add default via 100.64.0.1 dev eth0
  ip -6 route add $L2/128 dev vi31; ip route add 100.64.3.11/32 dev vi31
  nohup ip netns exec i31 agent echo -addr $L2 -port 9000 -name n3i1 >/dev/null 2>&1 &"; sleep 0.5; }
summ() { on 1 "awk '{split(\$1,t,\".\"); w=(\$1<$1)?\"before\":(\$1<$2?\"window\":\"after\"); k=w\" \"\$2; c[k]++} END{for(k in c) print k, c[k]}' /tmp/lb.log | sort"; }
restore_l2
lb 2 "0 : $L1, 1 : $L2"
echo "== split over 100 connections"
on 1 "ip netns exec i11 python3 /tmp/lbclient.py $D 9000 2 0.02 | awk '{print \$2}' | sort | uniq -c"
echo "== (a) abrupt: L2 removed at 3 s, map updated at 6 s; new connection every 20 ms; two held connections"
on 1 "nohup ip netns exec i11 python3 /tmp/lbclient.py $D 9000 10 0.02 > /tmp/lb.log 2>&1 &
  for k in 1 2; do nohup ip netns exec i11 agent tcpclient -from $P:1::11 -to $D -i 50ms -d 10s > /tmp/held\$k.log 2>&1 & sleep 0.05; done"
sleep 3; on 3 "ip netns pids i31 | xargs -r kill -9; ip netns del i31"; t1=3
sleep 3; lb 1 "0 : $L1"; t2=6
sleep 5
summ $t1 $t2
on 1 "grep ERR /tmp/lb.log | head -3; grep ERR /tmp/lb.log | awk '{print \$3}' | sort -n | awk '{a[NR]=\$1} END{print \"error latency min/median/max:\", a[1], a[int((NR+1)/2)], a[NR]}'"
on 1 "for k in 1 2; do echo held \$k: \$(cat /tmp/held\$k.log); done"
on 1 "conntrack -L -d $D 2>/dev/null | head -3; true"
echo "== (b) drain: map updated to L1 only at 3 s, L2 removed at 5 s"
restore_l2; lb 2 "0 : $L1, 1 : $L2"
on 1 "nohup ip netns exec i11 python3 /tmp/lbclient.py $D 9000 8 0.02 > /tmp/lb.log 2>&1 &"
sleep 3; lb 1 "0 : $L1"; sleep 2; on 3 "ip netns pids i31 | xargs -r kill -9; ip netns del i31"; sleep 4
summ 3 5
restore_l2
on 1 "nft delete table ip6 lb"
