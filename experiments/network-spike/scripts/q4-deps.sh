#!/bin/bash
# Q4: declared dependencies as the only reachability. On n1, instance A = P:1::11 declares
# "calls ledger" (L = P:1::21 on n2, TCP 5432); instance B = P:1::12 declares nothing.
. "$(dirname "$0")/lib.sh"
A=$P:1::11 B=$P:1::12 L=$P:1::21
rules() { # rules <node>: egress (output) and ingress (input) allow lists keyed (caller, target, port)
  cat <<NFT
table inet mesh
delete table inet mesh
table inet mesh {
  set allow { type ipv6_addr . ipv6_addr . inet_service; }
  chain egress {
    type filter hook output priority 0; policy accept;
    ip6 saddr $P:1::/64 ip6 daddr $P::/64 udp dport 53 accept
    ct state established,related accept
    ip6 saddr $P:1::/64 ip6 daddr $P::/48 ip6 saddr . ip6 daddr . tcp dport @allow accept
    ip6 saddr $P:1::/64 ip6 daddr $P::/48 counter reject with icmpv6 admin-prohibited
  }
  chain ingress {
    type filter hook input priority 0; policy accept;
    ct state established,related accept
    ip6 saddr $P:1::/64 ip6 daddr $P:1::/64 ip6 saddr . ip6 daddr . tcp dport @allow accept
    ip6 saddr $P:1::/64 ip6 daddr $P:1::/64 counter reject with tcp reset
  }
}
NFT
}
try() { # try <node> <src> -> ok/error
  ex $1 "agent tcpclient -from $2 -to $L -port 5432 -d 200ms -i 50ms 2>&1 | tail -1 | sed 's/.*tcp ok.*/ALLOWED/; s/.*\(connection refused\|reset\|permission denied\|timeout\|unreachable\|prohibited\).*/BLOCKED (\1)/'"
}
for n in n1 n2; do rules | exi $n "cat > /tmp/mesh.nft && nft -f /tmp/mesh.nft"; done
# Declared: A calls ledger. The control plane pushes the same element to both ends.
ex n1 "nft add element inet mesh allow '{ $A . $L . 5432 }'"
ex n2 "nft add element inet mesh allow '{ $A . $L . 5432 }'"
bgrun n2 ledger agent echo -addr $L -port 5432 -name ledger
sleep 1
echo "| Caller | Both ends enforcing | n1 egress flushed (ingress on n2 only) |"
echo "|---|---|---|"
ra=$(try n1 $A); rb=$(try n1 $B)
ex n1 "nft flush chain inet mesh egress"
ra2=$(try n1 $A); rb2=$(try n1 $B)
echo "| A (declares ledger) | $ra | $ra2 |"
echo "| B (declares nothing) | $rb | $rb2 |"
echo "n2 ingress reject counter: $(ex n2 "nft list chain inet mesh ingress | grep -o 'packets [0-9]*' | tail -1")"
rules | exi n1 "cat > /tmp/mesh.nft && nft -f /tmp/mesh.nft && nft add element inet mesh allow '{ $A . $L . 5432 }'"
echo "where B is blocked with both ends on: n1 egress counter $(ex n1 "agent tcpclient -from $B -to $L -port 5432 -d 100ms >/dev/null 2>&1; nft list chain inet mesh egress | grep -o 'packets [0-9]*' | tail -1")"
echo
echo "allow-list change: add B . L . 5432 on both ends, then connect at once"
t=$(ex n2 "nft add element inet mesh allow '{ $B . $L . 5432 }'" ; ex n1 "s=\$(cat /proc/uptime | cut -d' ' -f1); nft add element inet mesh allow '{ $B . $L . 5432 }'; agent tcpclient -from $B -to $L -port 5432 -d 50ms -i 10ms 2>&1 | tail -1; e=\$(cat /proc/uptime | cut -d' ' -f1); echo elapsed \$s \$e")
echo "$t"
ex n1 "nft delete element inet mesh allow '{ $B . $L . 5432 }'"; ex n2 "nft delete element inet mesh allow '{ $B . $L . 5432 }'"
echo "after removing B again: $(try n1 $B)"
echo
echo "resolver on n1 at the node address $P::1 and 100.64.1.1"
ex n1 "ip addr add 100.64.1.1/32 dev inst0 2>/dev/null; cat > /tmp/deps.json <<J
{\"callers\": {\"$A\": [\"ledger\"], \"100.64.1.11\": [\"ledger\"]},
 \"names\": {\"ledger\": {\"aaaa\": \"$L\", \"a\": \"100.64.255.1\"}}}
J"
bgrun n1 resolver agent resolver -listen $P::1,100.64.1.1
sleep 1
for q in "$A AAAA $P::1" "$B AAAA $P::1" "100.64.1.11 A 100.64.1.1" "100.64.1.12 A 100.64.1.1"; do
  set -- $q
  echo "dig -b $1 @$3 ledger $2: $(ex n1 "dig +tries=1 +time=1 -b $1 @$3 ledger $2 | grep -E 'status:|^ledger' | sed 's/.*status: \([A-Z]*\).*/\1/' | tr '\n' ' ' | tr -s '\t ' ' '")"
done
echo "declare ledger for B, then query at once:"
ex n1 "sed -i 's|\"100.64.1.11\"|\"$B\": [\"ledger\"], \"100.64.1.11\"|' /tmp/deps.json; dig +tries=1 +time=1 -b $B @$P::1 ledger AAAA | grep -E 'status:' | sed 's/.*status: \([A-Z]*\).*/\1/'"
ex n1 "sed -i 's|\"$B\": \[\"ledger\"\], ||' /tmp/deps.json"
ex n1 "nft delete table inet mesh"; ex n2 "nft delete table inet mesh"; bgstop n2 ledger; bgstop n1 resolver
