#!/bin/bash
# Q7: load balancing across two instances by translating a per-dependency address on the caller's node.
. "$(dirname "$0")/lib.sh"
A=$P:1::11 D=$P:2::1 L1=$P:1::21 L2=$P:1::31
bgrun n2 ledger agent echo -addr $L1 -port 5432 -name L1-on-n2
bgrun n3 ledger agent echo -addr $L2 -port 5432 -name L2-on-n3
lb() { ex n1 "nft delete table ip6 lb 2>/dev/null; nft add table ip6 lb; nft add chain ip6 lb out '{ type nat hook output priority -100; }'; nft add rule ip6 lb out ip6 daddr $D tcp dport 5432 dnat to numgen inc mod $1 map '{ $2 }'"; }
lb 2 "0 : $L1, 1 : $L2"
ex n1 "nft list chain ip6 lb out | grep dnat"
sleep 1
echo "100 connections to the dependency address $D:"
ex n1 "for i in \$(seq 100); do echo x | socat -t0.1 - TCP6:[$D]:5432,bind=[$A]; done 2>/dev/null | awk '{print \$2}' | sort | uniq -c"
echo "caller address seen by the targets: $(ex n2 "grep -c . /dev/null; ss -tn state time-wait '( sport = :5432 )' | tail -n +2 | awk '{print \$4}' | sort -u | head -2 | tr '\n' ' '")"
echo "hold one connection (it lands on L1 or L2), then remove L2 from the map"
bgrun n1 held "agent tcpclient -from $A -to $D -port 5432 -d 15s -i 100ms"
bgrun n1 held2 "agent tcpclient -from $A -to $D -port 5432 -d 15s -i 100ms"
sleep 2
ex n1 "conntrack -L 2>/dev/null | head -0; true"
lb 1 "0 : $L1"
echo "after removal, 50 new connections:"
ex n1 "for i in \$(seq 50); do echo x | socat -t0.1 - TCP6:[$D]:5432,bind=[$A]; done 2>/dev/null | awk '{print \$2}' | sort | uniq -c"
sleep 14
echo "held connections: $(ex n1 'cat /tmp/held.log /tmp/held2.log')"
ex n1 "nft delete table ip6 lb"
